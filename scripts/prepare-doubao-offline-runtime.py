#!/usr/bin/env python3
"""Prepare a version-pinned local Doubao runtime from user-supplied files.

This script neither downloads nor redistributes the proprietary client or model.
It preserves the source app and installs into a separate directory outside Git.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path, PurePosixPath
import platform
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import uuid


# Identity configuration for the only client whose private ABI is supported.
CLIENT_ID = "com.bytedance.inputmethod.doubaoime"
CLIENT_VERSION = "1.0.2"
CLIENT_BUILD = "1000207"
MAIN_UUID = "8F8CE856-27EB-3934-8635-6183EAAF14B6"
HELPER_UUID = "A497937B-4638-3874-9C24-AC4308C1868D"
MAIN_SHA256 = "266f49f6bcb62e43c5170620d4b86e2e4c4ef873bcce624ef1a90b9c46244983"
HELPER_SHA256 = "b393603aecd553a019669451581e55be73015a0cf64f346c5ec81d76cf113e78"
MAIN_INITIALIZERS = (0x100216844, 0x1002287F0, 0x100228924)
MAIN_INITIALIZER_COUNT = 43
HELPER_INITIALIZERS = (0xAD8,)
FRAMEWORK_NAMES = frozenset({
    "OimeCommon.framework", "OimeEngine.framework", "Parfait.framework",
    "SwifterSwift.framework", "WCDBSwift.framework", "sqlcipher.framework",
    "libDoubaoImeDylib.dylib", "libMetaSecML.dylib", "libTTNetDownloaderCrossPlatform.dylib",
    "libapplogrs.dylib", "libime_net_sdk.dylib", "libonnxruntime.1.16.2.dylib",
    "libsscronet.dylib", "libswift_Concurrency.dylib",
})
MODEL_MEMBERS = frozenset({
    "/asr/feature_extractor/cmvn.txt", "/asr/feature_extractor/fbank.conf",
    "/asr/models/encoder.opt.stream.pthlite", "/asr/models/llm_decoder.pthlite",
    "/asr/models/llm_decoder_embeding_logit.pthlite", "/asr/models/llm_decoder_embeding_wpe.pthlite",
    "/asr/models/non_s_draft.pthlite", "/asr/models/non_s_encoder.opt.stream.pthlite",
    "/asr/models/non_s_llm_decoder.pthlite", "/asr/models/non_s_llm_embedding_logit.pthlite",
    "/asr/token/add_special_tokens.txt", "/asr/token/merges.txt", "/asr/token/vocab.txt",
    "/config.yaml", "/vad/encoder/vad_v4.pth.pthlite",
})

# Mach-O constants describe the on-disk format, not configurable ABI offsets.
MH_MAGIC_64, CPU_TYPE_ARM64 = 0xFEEDFACF, 0x0100000C
MH_EXECUTE, MH_BUNDLE, MH_PIE = 2, 8, 0x200000
LC_SEGMENT_64, LC_UUID = 0x19, 0x1B
LC_LOAD_DYLINKER, LC_MAIN, LC_CODE_SIGNATURE = 0xE, 0x80000028, 0x1D
MAX_HEADER_BYTES = 1024 * 1024
COPY_CHUNK_BYTES = 4 * 1024 * 1024
COMMAND_TIMEOUT_SECONDS = 60


def require(condition: bool, message: str) -> None:
    """Raise a descriptive validation error when a precondition is false.

    Args:
        condition: Required invariant.
        message: Context to report when the invariant is violated.
    """
    if not condition:
        raise ValueError(message)


def regular_file(path: Path) -> Path:
    """Require a real regular file without following a leaf symlink.

    Args:
        path: User-supplied or inspected source path.

    Returns:
        Its canonical absolute path.
    """
    require(not path.is_symlink() and path.is_file(), f"Expected a regular non-symlink file: {path}")
    return path.resolve(strict=True)


def arm64_image(path: Path) -> bytes:
    """Read the ARM64 slice from a thin or universal Mach-O file.

    Args:
        path: Original client binary, retained unchanged.

    Returns:
        Validated thin ARM64 image bytes.
    """
    data = regular_file(path).read_bytes()
    if data[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        require(len(data) >= 8, f"Truncated universal header: {path}")
        count = struct.unpack_from(">I", data, 4)[0]
        wide = data[:4] == b"\xca\xfe\xba\xbf"
        entry_size = 32 if wide else 20
        require(0 < count <= 16 and 8 + count * entry_size <= len(data), f"Invalid universal table: {path}")
        slices = []
        for index in range(count):
            fields = struct.unpack_from(">IIQQII" if wide else ">IIIII", data, 8 + index * entry_size)
            cpu, _, offset, length = fields[:4]
            require(offset >= 8 + count * entry_size and offset + length <= len(data), f"Out-of-range Mach-O slice: {path}")
            if cpu == CPU_TYPE_ARM64:
                slices.append(data[offset:offset + length])
        require(len(slices) == 1, f"Expected exactly one ARM64 slice: {path}")
        data = slices[0]
    require(len(data) >= 32, f"Truncated Mach-O header: {path}")
    header = struct.unpack_from("<8I", data)
    require(header[0] == MH_MAGIC_64 and header[1] == CPU_TYPE_ARM64, f"Unsupported Mach-O architecture: {path}")
    load_commands(data)
    return data


def load_commands(data: bytes | bytearray) -> list[tuple[int, int, int]]:
    """Validate and enumerate the bounded Mach-O load-command table.

    Args:
        data: Thin Mach-O bytes.

    Returns:
        Tuples of file offset, command kind, and command size.
    """
    count, total = struct.unpack_from("<II", data, 16)
    require(total <= MAX_HEADER_BYTES and 32 + total <= len(data), "Invalid load-command size")
    cursor = 32
    result = []
    for _ in range(count):
        require(cursor + 8 <= 32 + total, "Truncated load command")
        kind, length = struct.unpack_from("<II", data, cursor)
        require(length >= 8 and length % 8 == 0 and cursor + length <= 32 + total, "Malformed load command")
        result.append((cursor, kind, length))
        cursor += length
    require(cursor == 32 + total, "Load-command table was not fully consumed")
    return result


def sections(data: bytes | bytearray) -> list[dict]:
    """Enumerate validated section headers without reading zero-fill payloads.

    Args:
        data: Thin Mach-O image.

    Returns:
        Section-header positions, names, ranges, and flags.
    """
    result = []
    for cursor, kind, length in load_commands(data):
        if kind != LC_SEGMENT_64:
            continue
        require(length >= 72, "Truncated segment command")
        count = struct.unpack_from("<I", data, cursor + 64)[0]
        require(72 + count * 80 <= length, "Truncated section table")
        for index in range(count):
            position = cursor + 72 + index * 80
            name = bytes(data[position:position + 16]).split(b"\0")[0].decode("ascii")
            address, size, offset = struct.unpack_from("<QQI", data, position + 32)
            flags = struct.unpack_from("<I", data, position + 64)[0]
            result.append({"position": position, "name": name, "address": address,
                           "size": size, "offset": offset, "flags": flags})
    return result


def image_identity(data: bytes) -> str:
    """Read the single UUID from a validated Mach-O image.

    Args:
        data: Thin image bytes.

    Returns:
        Uppercase UUID used to bind the private ABI.
    """
    identities = [str(uuid.UUID(bytes=data[pos + 8:pos + 24])).upper()
                  for pos, kind, length in load_commands(data) if kind == LC_UUID and length == 24]
    require(len(identities) == 1, "Expected exactly one Mach-O UUID")
    return identities[0]


def initializer_table(data: bytes | bytearray, expected: tuple[int, ...], total: int) -> dict:
    """Validate the exact initializer table for the supported client build.

    Args:
        data: Thin image bytes.
        expected: Initializers excluded from the isolated worker's bootstrap.
        total: Required original initializer count.

    Returns:
        The uniquely matching section header.
    """
    tables = [section for section in sections(data) if section["name"] == "__mod_init_func"]
    require(len(tables) == 1, "Expected exactly one initializer table")
    table = tables[0]
    require(table["flags"] & 0xFF == 9 and table["size"] == total * 8, "Initializer table type/count differs from supported build")
    require(table["offset"] + table["size"] <= len(data), "Initializer payload exceeds image")
    actual = struct.unpack_from("<" + "Q" * len(expected), data, table["offset"])
    require(actual == expected, "Initializer prefix differs from supported build")
    return table


def prepare_image(original: bytes, main: bool) -> tuple[bytes, dict]:
    """Change only packaging and bootstrap metadata in an in-memory copy.

    Args:
        original: Validated original ARM64 image.
        main: Whether to convert the application executable to a bundle.

    Returns:
        Prepared bytes and a precise transformation ledger.
    """
    data = bytearray(original)
    expected = MAIN_INITIALIZERS if main else HELPER_INITIALIZERS
    table = initializer_table(data, expected, MAIN_INITIALIZER_COUNT if main else 1)
    position = table["position"]
    if main:
        skipped = len(expected) * 8
        struct.pack_into("<QQI", data, position + 32, table["address"] + skipped,
                         table["size"] - skipped, table["offset"] + skipped)
    else:
        data[position:position + 16] = b"__mytype_init".ljust(16, b"\0")
        struct.pack_into("<I", data, position + 64, table["flags"] & ~0xFF)
    ledger = {"excludedInitializers": [hex(value) for value in expected],
              "retainedInitializerCount": table["size"] // 8 - len(expected),
              "instructionBytesModified": False}
    if main:
        header = list(struct.unpack_from("<8I", data))
        require(header[3] == MH_EXECUTE, "Expected an original MH_EXECUTE main binary")
        commands, removed, pagezero = [], [], 0
        for offset, kind, length in load_commands(data):
            command = bytearray(data[offset:offset + length])
            if kind in (LC_LOAD_DYLINKER, LC_MAIN, LC_CODE_SIGNATURE):
                removed.append(hex(kind))
                continue
            if kind == LC_SEGMENT_64 and command[8:24].rstrip(b"\0") == b"__PAGEZERO":
                struct.pack_into("<QQ", command, 24, 0x100000000, 0)
                pagezero += 1
            commands.append(command)
        require(pagezero == 1 and len(removed) == 3, "Unexpected executable packaging metadata")
        old_size = header[5]
        header[3:6] = [MH_BUNDLE, len(commands), sum(map(len, commands))]
        header[6] &= ~MH_PIE
        struct.pack_into("<8I", data, 0, *header)
        data[32:32 + old_size] = b"".join(commands).ljust(old_size, b"\0")
        ledger.update({"fileType": "MH_BUNDLE", "pageZeroOrdinalPreserved": True,
                       "removedCommands": removed, "pieCleared": True})
    for section in sections(original):
        if section["flags"] & 0x80000400:  # S_ATTR_PURE_INSTRUCTIONS / SOME_INSTRUCTIONS.
            start, size = section["offset"], section["size"]
            require(start + size <= len(data) and original[start:start + size] == data[start:start + size],
                    f"Instruction section changed: {section['name']}")
    require(image_identity(bytes(data)) == image_identity(original), "Image identity changed during preparation")
    return bytes(data), ledger


def inspect_model(path: Path) -> dict:
    """Validate the complete plaintext FLUTE v1 resource table without loading weights.

    Args:
        path: User-supplied complete model pack.

    Returns:
        Format identity, payload size, and validated members.
    """
    path = regular_file(path)
    total = path.stat().st_size
    with path.open("rb") as stream:
        fixed = stream.read(21)
        require(len(fixed) == 21 and fixed[:5] == b"FLUTE", "Model pack is not FLUTE")
        version, header_size, count = struct.unpack_from("<IQI", fixed, 5)
        require(version == 1, "Expected a prepared plaintext FLUTE v1 model pack")
        require(21 <= header_size <= min(total, MAX_HEADER_BYTES) and count == len(MODEL_MEMBERS),
                "Model table size/count does not match the complete supported resource set")
        header = fixed + stream.read(header_size - len(fixed))
        require(len(header) == header_size, "Truncated FLUTE resource table")
        cursor, members, names = 21, [], set()
        for _ in range(count):
            end = header.find(b"\0", cursor)
            require(end >= cursor and end + 25 <= len(header), "Malformed FLUTE member entry")
            name = header[cursor:end].decode("utf-8")
            require(name.startswith("/") and ".." not in PurePosixPath(name).parts and name not in names,
                    f"Invalid or duplicate resource name: {name}")
            offset, size, timestamp = struct.unpack_from("<QQQ", header, end + 1)
            require(size > 0 and timestamp > 0 and offset >= header_size and offset + size <= total,
                    f"Resource range is invalid: {name}")
            members.append({"name": name, "offset": offset, "bytes": size})
            names.add(name)
            cursor = end + 25
        require(cursor == len(header) and names == MODEL_MEMBERS, "Complete model member set/table mismatch")
        end = header_size
        for member in sorted(members, key=lambda item: item["offset"]):
            require(member["offset"] == end, "Model payloads overlap or leave an unaccounted gap")
            end += member["bytes"]
        require(end == total, "Model has unaccounted trailing bytes")
        cmvn = next(item for item in members if item["name"] == "/asr/feature_extractor/cmvn.txt")
        require(cmvn["bytes"] <= MAX_HEADER_BYTES, "Unexpected CMVN resource size")
        stream.seek(cmvn["offset"])
        contents = stream.read(cmvn["bytes"])
        require(b"\r\n" in contents and b"\n" not in contents.replace(b"\r\n", b""),
                "CMVN must preserve the CRLF format required by this native parser")
    return {"format": "FLUTE", "version": version, "bytes": total,
            "headerBytes": header_size, "memberCount": count, "members": members}


def inspect_frameworks(root: Path) -> dict:
    """Restrict framework copying to known package contents and internal links.

    Args:
        root: Original app's Frameworks directory.

    Returns:
        Inventory totals used for the plan and disk-space check.
    """
    require(root.is_dir() and not root.is_symlink(), f"Expected real Frameworks directory: {root}")
    require({path.name for path in root.iterdir()} == FRAMEWORK_NAMES, "Framework inventory differs from supported client build")
    root = root.resolve(strict=True)
    total, count = 0, 0
    for path in root.rglob("*"):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            link = path.readlink()
            require(not link.is_absolute() and path.resolve(strict=True).is_relative_to(root),
                    f"Framework symlink escapes the package: {path.relative_to(root)}")
        elif stat.S_ISREG(mode):
            total += path.stat().st_size
            count += 1
        else:
            require(stat.S_ISDIR(mode), f"Unsupported framework filesystem object: {path.relative_to(root)}")
    return {"fileCount": count, "bytes": total, "topLevelNames": sorted(FRAMEWORK_NAMES)}


def copy_regular(source: str | Path, destination: str | Path) -> str:
    """Copy file bytes and permissions, without copying source extended attributes.

    Args:
        source: Validated source file.
        destination: File in the newly created staging directory.

    Returns:
        Destination path for shutil.copytree compatibility.
    """
    shutil.copyfile(source, destination)
    shutil.copymode(source, destination)
    return str(destination)


def normalize_framework_links(root: Path) -> list[str]:
    """Restore only standard links flattened by ZIP extraction, inside the copy.

    Args:
        root: Newly copied Frameworks directory.

    Returns:
        Relative paths of repaired link placeholders.
    """
    repaired = []
    for framework in sorted(root.glob("*.framework")):
        stem = framework.stem
        links = [(framework / "Versions/Current", "A"),
                 (framework / stem, f"Versions/Current/{stem}"),
                 (framework / "Resources", "Versions/Current/Resources")]
        for path, target in links:
            if path.is_symlink():
                require(path.readlink().as_posix() == target, f"Unexpected framework link: {path}")
                continue
            require(path.is_file() and path.stat().st_size == len(target)
                    and path.read_bytes() == target.encode(), f"Unsupported framework link layout: {path}")
            resolved = (path.parent / target).resolve(strict=True)
            require(resolved.is_relative_to(framework), f"Framework link target escaped its directory: {path}")
            path.unlink()
            path.symlink_to(target)
            repaired.append(path.relative_to(root).as_posix())
    return repaired


def run_step(command: list[str], timeout: int) -> dict:
    """Run a bounded local build command without a shell.

    Args:
        command: Executable and literal arguments.
        timeout: Maximum number of seconds for this step.

    Returns:
        A compact diagnostic record after successful execution.
    """
    result = subprocess.run(command, capture_output=True, text=True, timeout=timeout, check=False)
    if result.returncode:
        raise RuntimeError(f"{Path(command[0]).name} failed ({result.returncode}):\n{result.stderr}\n{result.stdout}")
    return {"tool": Path(command[0]).name, "returncode": result.returncode,
            "diagnostics": (result.stderr + result.stdout).strip()}


def file_digest(path: Path) -> str:
    """Hash a binary artifact incrementally to verify copy integrity.

    Args:
        path: Source or installed artifact.

    Returns:
        SHA-256 digest without retaining the file in memory.
    """
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(COPY_CHUNK_BYTES), b""):
            digest.update(chunk)
    return digest.hexdigest()


def compile_worker(source: Path, destination: Path, timeout: int) -> tuple[dict, dict]:
    """Compile a worker while rejecting source changes during the build.

    Args:
        source: Worker Objective-C++ entry point.
        destination: New candidate executable path.
        timeout: Maximum compiler runtime in seconds.

    Returns:
        Compiler diagnostics and the exact local source/header fingerprints.
    """
    inputs = [source] + [source.parent / name for name in ("flute_abi.h", "worker_config.h")
                         if (source.parent / name).is_file()]
    fingerprints = {path.name: file_digest(regular_file(path)) for path in inputs}
    step = run_step(["/usr/bin/clang++", "-std=c++17", "-O2", "-arch", "arm64",
                     "-fobjc-arc", "-framework", "Foundation", str(source),
                     "-Wl,-rpath,@executable_path/../Frameworks", "-o", str(destination)], timeout)
    require(fingerprints == {path.name: file_digest(path) for path in inputs},
            "Worker source/header changed during compilation; rerun preparation")
    return step, fingerprints


def validate_output(path: Path, inputs: list[Path], replace: bool) -> Path:
    """Reject destructive destinations, repository installs, and input overlap.

    Args:
        path: Requested runtime directory.
        inputs: Source trees/files that must remain untouched.
        replace: Whether to preserve an existing runtime as a sibling backup.

    Returns:
        Canonical intended output path.
    """
    path = path.expanduser().absolute()
    require(not path.is_symlink(), "The output directory cannot be a symlink")
    output = path.resolve()
    require(output not in (Path("/"), Path.home().resolve()), "Refusing an unsafe runtime root")
    require(not any((ancestor / ".git").exists() for ancestor in (output, *output.parents)),
            "Runtime binaries and weights must be installed outside Git repositories")
    for source in inputs:
        source = source.resolve()
        require(not (output == source or output.is_relative_to(source) or source.is_relative_to(output)),
                f"Output overlaps an input: {source}")
    require(not output.exists() or (replace and output.is_dir()),
            "Output already exists; select a new directory or use --replace to retain a backup")
    if output.exists():
        manifest = output / "runtime.json"
        require(manifest.is_file() and not manifest.is_symlink(), "Only an existing prepared runtime can be replaced")
        existing = json.loads(manifest.read_text())
        require(existing.get("schemaVersion") == 1 and existing.get("worker") == "bin/MyTypeDoubaoWorker",
                "Existing directory is not a recognized runtime; refusing replacement")
    return output


def install(args: argparse.Namespace) -> dict:
    """Validate, build, verify, and atomically publish one isolated runtime.

    Args:
        args: Parsed CLI configuration.

    Returns:
        Dry-run plan or the installed runtime and preserved backup paths.
    """
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "This runtime requires Apple Silicon macOS")
    app = args.client_app.expanduser().absolute()
    require(app.is_dir() and not app.is_symlink(), "--client-app must be a local non-symlink .app directory")
    app = app.resolve(strict=True)
    for directory in (app / "Contents", app / "Contents/MacOS", app / "Contents/Frameworks"):
        require(directory.is_dir() and not directory.is_symlink()
                and directory.resolve(strict=True).is_relative_to(app),
                f"Client directory escapes its app bundle: {directory}")
    info = plistlib.loads(regular_file(app / "Contents/Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == CLIENT_ID
            and info.get("CFBundleShortVersionString") == CLIENT_VERSION
            and str(info.get("Wave Build Version Number")) == CLIENT_BUILD,
            f"Only DoubaoIme {CLIENT_VERSION} build {CLIENT_BUILD} is supported")
    require(info.get("CFBundleExecutable") == "DoubaoIme", "Unexpected client executable name")
    frameworks = app / "Contents/Frameworks"
    inventory = inspect_frameworks(frameworks)
    main = arm64_image(app / "Contents/MacOS/DoubaoIme")
    helper = arm64_image(frameworks / "libDoubaoImeDylib.dylib")
    for name, data, expected_uuid, expected_hash in (
        ("main", main, MAIN_UUID, MAIN_SHA256), ("helper", helper, HELPER_UUID, HELPER_SHA256),
    ):
        require(image_identity(data) == expected_uuid and hashlib.sha256(data).hexdigest() == expected_hash,
                f"The {name} ARM64 binary differs from the verified client build")
    prepared_main, main_ledger = prepare_image(main, True)
    prepared_helper, helper_ledger = prepare_image(helper, False)
    model = regular_file(args.model_pack.expanduser())
    model_info = inspect_model(model)
    source = regular_file(args.worker_source.expanduser())
    output = validate_output(args.output, [app, model, source], args.replace)
    manifest = {
        "schemaVersion": 1, "protocolVersion": 1, "clientVersion": CLIENT_VERSION,
        "clientBuild": CLIENT_BUILD, "architecture": "arm64", "imageUUID": MAIN_UUID,
        "clientBundleID": CLIENT_ID, "abiVersion": f"doubao-macos-{CLIENT_VERSION}-{CLIENT_BUILD}-arm64",
        "engine": "DoubaoEngine.bundle", "model": "full.model", "executor": "universal_asr_executor",
        "sampleRate": 16000, "channels": 1, "sampleFormat": "s16le", "worker": "bin/MyTypeDoubaoWorker",
        "preparation": {"sourceFilesModified": False, "main": main_ledger, "helper": helper_ledger,
                        "sourceMainSHA256": MAIN_SHA256, "sourceHelperSHA256": HELPER_SHA256,
                        "model": model_info, "frameworks": inventory},
    }
    if args.dry_run:
        return {"dryRun": True, "output": str(output), "writesPerformed": False, "runtime": manifest}
    require(args.command_timeout > 0, "Command timeout must be positive")
    output.parent.mkdir(parents=True, exist_ok=True)
    require(shutil.disk_usage(output.parent).free > model_info["bytes"] + inventory["bytes"] + len(main) + 128 * 1024 * 1024,
            "Insufficient free space for a staged runtime and build overhead")
    lock = output.parent / f".{output.name}.prepare.lock"
    lock.mkdir(mode=0o700, exist_ok=False)
    staging = None
    backup = None
    try:
        validate_output(output, [app, model, source], args.replace)
        staging = Path(tempfile.mkdtemp(prefix=f".{output.name}.staging-", dir=output.parent))
        target_frameworks = staging / "Frameworks"
        shutil.copytree(frameworks, target_frameworks, symlinks=True, copy_function=copy_regular)
        manifest["preparation"]["restoredFrameworkLinks"] = normalize_framework_links(target_frameworks)
        inspect_frameworks(target_frameworks)
        bundle = staging / manifest["engine"]
        copied_helper = target_frameworks / "libDoubaoImeDylib.dylib"
        bundle.write_bytes(prepared_main)
        copied_helper.write_bytes(prepared_helper)
        bundle.chmod(0o700)
        copied_helper.chmod(0o700)
        worker = staging / manifest["worker"]
        worker.parent.mkdir(mode=0o700)
        compile_step, source_fingerprints = compile_worker(source, worker, args.command_timeout)
        worker.chmod(0o700)
        steps = [compile_step]
        for image in (copied_helper, bundle, worker):
            steps.append(run_step(["/usr/bin/codesign", "--force", "--sign", "-", str(image)], args.command_timeout))
            steps.append(run_step(["/usr/bin/codesign", "--verify", "--strict", str(image)], args.command_timeout))
        target_model = staging / manifest["model"]
        copy_regular(model, target_model)
        target_model.chmod(0o600)
        source_digest = file_digest(model)
        require(file_digest(target_model) == source_digest and inspect_model(target_model) == model_info,
                "Model pack changed during copying")
        manifest["preparation"].update({"modelSHA256": source_digest,
                                        "buildSteps": steps, "workerSourceSHA256": source_fingerprints[source.name],
                                        "workerSourcesSHA256": source_fingerprints})
        (staging / "runtime.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
        (staging / "runtime.json").chmod(0o600)
        if output.exists():
            require(args.replace and not output.is_symlink(), "Output appeared while preparing runtime")
            suffix = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8]
            backup = output.with_name(f"{output.name}.backup-{suffix}")
            output.rename(backup)
        try:
            staging.rename(output)
        except OSError:
            if backup is not None and not output.exists():
                backup.rename(output)
            raise
        staging = None
        return {"dryRun": False, "output": str(output), "worker": str(output / manifest["worker"]),
                "manifest": str(output / "runtime.json"), "backup": str(backup) if backup else None,
                "modelBytes": model_info["bytes"], "sourceFilesModified": False}
    finally:
        if staging is not None and staging.parent == output.parent and not staging.is_symlink():
            shutil.rmtree(staging)
        lock.rmdir()


def main() -> int:
    """Parse the reproducible installation contract and report success or failure.

    Returns:
        Process exit status; nonzero failures leave an existing runtime intact.
    """
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client-app", type=Path, required=True, help="Original local DoubaoIme.app, version 1.0.2 build 1000207")
    parser.add_argument("--model-pack", type=Path, required=True, help="Complete, prepared FLUTE v1 model file")
    parser.add_argument("--output", type=Path, default=Path.home() / "Library/Application Support/Type4Me/doubao-offline")
    parser.add_argument("--worker-source", type=Path, default=root / "Native/DoubaoOfflineWorker/main.mm")
    parser.add_argument("--command-timeout", type=int, default=COMMAND_TIMEOUT_SECONDS)
    parser.add_argument("--dry-run", action="store_true", help="Validate inputs and print the plan without writing or compiling")
    parser.add_argument("--replace", action="store_true", help="Retain the current recognized runtime as a sibling backup before publishing")
    args = parser.parse_args()
    try:
        print(json.dumps(install(args), ensure_ascii=False, indent=2))
        return 0
    except (OSError, ValueError, RuntimeError, struct.error, subprocess.SubprocessError) as error:
        print(f"Runtime preparation failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
