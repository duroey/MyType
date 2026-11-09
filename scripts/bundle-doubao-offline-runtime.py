#!/usr/bin/env python3
"""Bundle an existing offline runtime without its local evidence or settings."""

from __future__ import annotations

import argparse
import importlib.util
import json
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
from types import ModuleType


DEFAULT_DEPLOYMENT_TARGET = "14.0"
DEFAULT_COMMAND_TIMEOUT = 60
MAXIMUM_MANIFEST_BYTES = 64 * 1024
FREE_SPACE_HEADROOM_BYTES = 128 * 1024 * 1024
MACHO_MAGICS = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}
DYLIB_COMMANDS = {0xC, 0x80000018, 0x8000001F, 0x80000023}
LC_RPATH = 0x8000001C
LC_BUILD_VERSION = 0x32
LC_VERSION_MIN_MACOSX = 0x24
EXPECTED_MANIFEST = {
    "schemaVersion": 1, "protocolVersion": 1,
    "clientVersion": "1.0.2", "clientBuild": "1000207",
    "architecture": "arm64", "imageUUID": "8F8CE856-27EB-3934-8635-6183EAAF14B6",
    "engine": "DoubaoEngine.bundle", "model": "full.model",
    "executor": "universal_asr_executor", "sampleRate": 16000,
    "channels": 1, "sampleFormat": "s16le", "worker": "bin/MyTypeDoubaoWorker",
}


def require(condition: bool, message: str) -> None:
    """Reject a packaging condition that would produce an incomplete runtime.

    Args:
        condition: Invariant required before continuing.
        message: Context displayed when the invariant is false.
    """
    if not condition:
        raise ValueError(message)


def preparation_module() -> ModuleType:
    """Load the existing validators without creating Python cache files.

    Returns:
        The adjacent runtime preparation module, without running its CLI.
    """
    sys.dont_write_bytecode = True
    source = Path(__file__).with_name("prepare-doubao-offline-runtime.py")
    spec = importlib.util.spec_from_file_location("doubao_runtime_preparation", source)
    require(spec is not None and spec.loader is not None, "Cannot load runtime preparation validators")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def version_tuple(value: str) -> tuple[int, int, int]:
    """Normalize a macOS deployment version for compatibility comparisons.

    Args:
        value: Numeric major/minor version with an optional patch component.

    Returns:
        A three-component numeric version.
    """
    require(re.fullmatch(r"\d+\.\d+(?:\.\d+)?", value) is not None,
            f"Invalid macOS deployment target: {value}")
    parts = tuple(int(part) for part in value.split("."))
    require(parts[0] <= 65535 and all(part <= 255 for part in parts[1:]),
            f"Invalid macOS deployment target: {value}")
    return (parts + (0,))[:3]


def packed_version(value: int) -> tuple[int, int, int]:
    """Decode a Mach-O deployment version.

    Args:
        value: Packed major, minor and patch fields from a load command.

    Returns:
        A comparable three-component version.
    """
    return value >> 16, (value >> 8) & 255, value & 255


def command_string(data: bytes, offset: int, length: int) -> str:
    """Read a bounded NUL-terminated string from one Mach-O load command.

    Args:
        data: Complete ARM64 image bytes.
        offset: Start of the load command.
        length: Validated load-command length.

    Returns:
        The command's UTF-8 path value.
    """
    start = struct.unpack_from("<I", data, offset + 8)[0]
    require(12 <= start < length, "Invalid Mach-O command string offset")
    end = data.find(b"\0", offset + start, offset + length)
    require(end >= offset + start, "Unterminated Mach-O command string")
    return data[offset + start:end].decode("utf-8")


def image_info(path: Path, prepare: ModuleType, target: tuple[int, int, int]) -> dict:
    """Inspect ARM64 deployment metadata and dynamic dependencies.

    Args:
        path: A regular Mach-O image in the runtime.
        prepare: Shared validators from the preparation script.
        target: Maximum permitted macOS deployment version.

    Returns:
        Dynamic imports, search paths, and the image's minimum macOS version.
    """
    data = prepare.arm64_image(path)
    versions, dependencies, rpaths = [], [], []
    for offset, kind, length in prepare.load_commands(data):
        if kind == LC_BUILD_VERSION:
            require(length >= 24, f"Truncated build-version command: {path}")
            if struct.unpack_from("<I", data, offset + 8)[0] == 1:
                versions.append(packed_version(struct.unpack_from("<I", data, offset + 12)[0]))
        elif kind == LC_VERSION_MIN_MACOSX:
            require(length >= 16, f"Truncated minimum-version command: {path}")
            versions.append(packed_version(struct.unpack_from("<I", data, offset + 8)[0]))
        elif kind in DYLIB_COMMANDS:
            require(length >= 24, f"Truncated dylib command: {path}")
            dependencies.append(command_string(data, offset, length))
        elif kind == LC_RPATH:
            rpaths.append(command_string(data, offset, length))
    require(len(versions) == 1, f"Expected one macOS deployment version: {path}")
    require(versions[0] <= target,
            f"{path.name} requires macOS {'.'.join(map(str, versions[0]))}; target is {'.'.join(map(str, target))}")
    return {"path": path, "minimum": versions[0], "dependencies": dependencies,
            "rpaths": rpaths, "filetype": struct.unpack_from("<I", data, 12)[0]}


def system_path(path: Path) -> bool:
    """Recognize system libraries that may live only in the dyld shared cache.

    Args:
        path: Absolute library path before following macOS cryptex links.

    Returns:
        Whether macOS supplies the path independently of this application.
    """
    return ".." not in path.parts and (
        path.is_relative_to("/System/Library") or path.is_relative_to("/usr/lib"))


def expand_loader_path(value: str, image: Path, root: Path) -> Path | None:
    """Expand supported dyld tokens relative to the bundled worker and image.

    Args:
        value: An absolute path or a path using dyld loader/executable tokens.
        image: Image whose load command supplies the value.
        root: Runtime containing bin/MyTypeDoubaoWorker.

    Returns:
        An absolute candidate path, or None for an unsupported token.
    """
    for token, base in (("@loader_path", image.parent), ("@executable_path", root / "bin")):
        if value == token or value.startswith(token + "/"):
            return (base / value[len(token):].lstrip("/")).resolve()
    if value.startswith("/"):
        path = Path(value)
        return path if system_path(path) else path.resolve()
    return None


def validate_dependencies(infos: list[dict], root: Path) -> None:
    """Require every non-system dylib import to resolve inside the copied runtime.

    Args:
        infos: Inspected images, with the engine first.
        root: Canonical runtime root.
    """
    known_images = {info["path"].resolve() for info in infos}
    engine_rpaths = infos[0]["rpaths"]
    for info in infos:
        for dependency in info["dependencies"]:
            if dependency.startswith("/") and system_path(Path(dependency)):
                continue
            candidates = []
            system_swift = False
            if dependency.startswith("@rpath/"):
                # The worker supplies Frameworks, and its engine supplies system Swift paths.
                searches = [(search, info["path"]) for search in info["rpaths"]]
                searches += [(search, infos[0]["path"]) for search in engine_rpaths]
                searches.append(("@executable_path/../Frameworks", root / "bin/MyTypeDoubaoWorker"))
                for search, loader in searches:
                    directory = expand_loader_path(search, loader, root)
                    if directory is not None:
                        # The supplied Swift concurrency shim imports the OS Swift core runtime.
                        # Other @rpath imports still require a real bundled image.
                        if directory == Path("/usr/lib/swift") and dependency == "@rpath/libswiftCore.dylib":
                            system_swift = True
                        candidates.append((directory / dependency[len("@rpath/"):]).resolve())
            else:
                candidate = expand_loader_path(dependency, info["path"], root)
                if candidate is not None:
                    candidates.append(candidate)
            require(system_swift or any(candidate.is_relative_to(root) and candidate in known_images
                                        for candidate in candidates),
                    f"Unresolved or external dynamic library: {info['path'].relative_to(root)} -> {dependency}")


def inspect_runtime(root: Path, prepare: ModuleType, target: tuple[int, int, int], *, include_worker: bool) -> dict:
    """Validate the pinned runtime without reading local evidence or model weights.

    Args:
        root: Prepared runtime directory.
        prepare: Shared file, model and framework validators.
        target: Maximum permitted deployment version.
        include_worker: Whether to check the worker that will actually be delivered.

    Returns:
        Safe manifest, model/framework sizes, and inspected image metadata.
    """
    require(root.is_dir() and not root.is_symlink(), f"Expected a real runtime directory: {root}")
    root = root.resolve(strict=True)
    require((root / "bin").is_dir() and not (root / "bin").is_symlink(),
            "Runtime bin directory must remain inside its installation")
    manifest_path = prepare.regular_file(root / "runtime.json")
    require(0 < manifest_path.stat().st_size <= MAXIMUM_MANIFEST_BYTES, "Invalid runtime manifest size")
    manifest = json.loads(manifest_path.read_text())
    require(isinstance(manifest, dict) and all(manifest.get(key) == value for key, value in EXPECTED_MANIFEST.items()),
            "Runtime manifest does not match the supported offline engine")
    engine = prepare.regular_file(root / EXPECTED_MANIFEST["engine"])
    require(prepare.image_identity(prepare.arm64_image(engine)) == EXPECTED_MANIFEST["imageUUID"],
            "Offline engine UUID differs from the supported private ABI")
    worker = prepare.regular_file(root / EXPECTED_MANIFEST["worker"])
    require(worker.stat().st_mode & stat.S_IXUSR != 0, "Prepared runtime worker is not executable")
    model = prepare.inspect_model(root / EXPECTED_MANIFEST["model"])
    frameworks = prepare.inspect_frameworks(root / "Frameworks")
    images = [engine]
    for path in sorted((root / "Frameworks").rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as stream:
                if stream.read(4) in MACHO_MAGICS:
                    images.append(path)
    if include_worker:
        images.append(worker)
    infos = [image_info(path, prepare, target) for path in images]
    require(infos[0]["filetype"] == 8, "Offline engine is not a prepared Mach-O bundle")
    validate_dependencies(infos, root)
    return {"manifest": dict(EXPECTED_MANIFEST), "modelBytes": model["bytes"],
            "frameworkBytes": frameworks["bytes"], "images": infos}


def bundle(args: argparse.Namespace, prepare: ModuleType) -> dict:
    """Copy a validated runtime whitelist and build its portable worker atomically.

    Args:
        args: CLI arguments selecting the source, output and deployment target.
        prepare: Shared source validators and copy helpers.

    Returns:
        Packaging or read-only verification metadata.
    """
    require(args.command_timeout > 0, "Command timeout must be positive")
    root = args.runtime_directory.expanduser().absolute()
    target = version_tuple(args.deployment_target)
    inspected = inspect_runtime(root, prepare, target, include_worker=args.verify_only)
    result = {"runtimeDirectory": str(root), "deploymentTarget": args.deployment_target,
              "modelBytes": inspected["modelBytes"], "frameworkBytes": inspected["frameworkBytes"],
              "imageCount": len(inspected["images"]), "writesPerformed": False}
    if args.validate_only or args.verify_only:
        return result
    require(args.output is not None, "--output is required unless only validating")
    output = args.output.expanduser().absolute()
    require(not output.exists() and not output.is_symlink(), f"Use a fresh runtime output directory: {output}")
    output = output.resolve()
    root = root.resolve(strict=True)
    require(not output.is_relative_to(root) and not root.is_relative_to(output),
            "Runtime output overlaps its source")
    source = prepare.regular_file(args.worker_source.expanduser())
    parent = output.parent
    while not parent.exists():
        parent = parent.parent
    required = inspected["modelBytes"] + inspected["frameworkBytes"] + (root / "DoubaoEngine.bundle").stat().st_size
    require(shutil.disk_usage(parent).free > required + FREE_SPACE_HEADROOM_BYTES,
            "Insufficient space for a new bundled offline runtime")
    output.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=f".{output.name}.staging-", dir=output.parent))
    staging.chmod(0o755)
    try:
        for name in ("DoubaoEngine.bundle", "full.model"):
            prepare.copy_regular(root / name, staging / name)
        shutil.copytree(root / "Frameworks", staging / "Frameworks", symlinks=True, copy_function=prepare.copy_regular)
        prepare.normalize_framework_links(staging / "Frameworks")
        (staging / "bin").mkdir()
        worker = staging / EXPECTED_MANIFEST["worker"]
        command = ["/usr/bin/clang++", "-std=c++17", "-O2", "-arch", "arm64",
                   f"-mmacosx-version-min={args.deployment_target}", "-fobjc-arc", "-framework", "Foundation",
                   str(source), "-Wl,-rpath,@executable_path/../Frameworks", "-o", str(worker)]
        compiled = subprocess.run(command, capture_output=True, text=True, timeout=args.command_timeout, check=False)
        require(compiled.returncode == 0, f"Offline worker compilation failed:\n{compiled.stderr}\n{compiled.stdout}")
        (staging / "runtime.json").write_text(json.dumps(inspected["manifest"], indent=2) + "\n")
        for path in staging.rglob("*"):
            if not path.is_symlink():
                if path.is_dir() or path == worker or path == staging / "DoubaoEngine.bundle":
                    path.chmod(0o755)
                elif path.is_file():
                    path.chmod(0o644)
        delivered = inspect_runtime(staging, prepare, target, include_worker=True)
        require(not output.exists(), "Runtime output appeared while preparing its staged copy")
        staging.rename(output)
        result.update({"output": str(output), "imageCount": len(delivered["images"]), "writesPerformed": True,
                       "workerCompilerDiagnostics": compiled.stderr.strip()})
        return result
    finally:
        if staging.exists():
            shutil.rmtree(staging)


def main() -> int:
    """Parse packaging configuration and return a descriptive process status.

    Returns:
        Zero after validation/bundling, otherwise one without replacing the source.
    """
    project = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime-directory", type=Path, required=True)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--deployment-target", default=DEFAULT_DEPLOYMENT_TARGET)
    parser.add_argument("--command-timeout", type=int, default=DEFAULT_COMMAND_TIMEOUT)
    parser.add_argument("--worker-source", type=Path, default=project / "Native/DoubaoOfflineWorker/main.mm")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--validate-only", action="store_true", help="Validate source resources without writes or compilation")
    mode.add_argument("--verify-only", action="store_true", help="Validate a delivered runtime, including its rebuilt worker")
    try:
        print(json.dumps(bundle(parser.parse_args(), preparation_module()), indent=2))
        return 0
    except (OSError, ValueError, RuntimeError, struct.error, subprocess.SubprocessError) as error:
        print(f"Offline runtime bundling failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
