#!/usr/bin/env python3
"""Checks the explicitly selected index helper before it enters a release bundle."""

from __future__ import annotations

import argparse
import json
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys


class HelperValidationError(RuntimeError):
    """Reports a missing or incompatible release component."""


def run_tool(arguments: list[str]) -> str:
    """Reads bounded metadata from an installed build tool.

    Args:
        arguments: Executable and literal arguments, without shell interpretation.

    Returns:
        Successful standard output from the requested build tool.

    Raises:
        HelperValidationError: The tool is missing, fails, or exceeds its deadline.
    """
    try:
        result = subprocess.run(arguments, capture_output=True, text=True, timeout=30, check=True)
    except (OSError, subprocess.SubprocessError) as error:
        raise HelperValidationError(f"Cannot inspect the index helper with {arguments[0]}") from error
    return result.stdout


def version_components(value: str) -> tuple[int, int, int]:
    """Normalizes a numeric macOS deployment version.

    Args:
        value: One to three dot-separated numeric version components.

    Returns:
        Major, minor, and patch components suitable for ordered comparison.

    Raises:
        HelperValidationError: The deployment version is malformed.
    """
    if re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value) is None:
        raise HelperValidationError(f"Invalid macOS deployment version: {value}")
    parts = [int(part) for part in value.split(".")]
    return tuple((parts + [0, 0])[:3])


def validate_helper(binary: Path, architecture: str, deployment_target: str,
                    require_workbuddy_account_scope: bool = False) -> dict:
    """Checks every required slice and its direct runtime dependencies.

    Args:
        binary: Explicitly selected helper; no unrelated PATH executable is used.
        architecture: Universal release or Apple Silicon local build.
        deployment_target: Oldest macOS release supported by the containing app.
        require_workbuddy_account_scope: Whether MyType requires the fail-closed managed-source capability.

    Returns:
        Architecture, deployment target, and system-library evidence for packaging.

    Raises:
        HelperValidationError: A required architecture or compatible dependency is absent.
    """
    try:
        binary = binary.resolve(strict=True)
    except OSError as error:
        raise HelperValidationError("The selected index helper does not exist") from error
    if not binary.is_file() or binary.stat().st_mode & 0o111 == 0:
        raise HelperValidationError("The selected index helper is not an executable file")
    target = version_components(deployment_target)
    architectures = set(run_tool(["lipo", "-archs", str(binary)]).split())
    required = {"arm64", "x86_64"} if architecture == "universal" else {"arm64"}
    if not required <= architectures or architectures - {"arm64", "x86_64"}:
        raise HelperValidationError(f"The index helper lacks the required {architecture} architectures")
    minimums = {}
    dependencies = {}
    for item in sorted(required):
        headers = [line.split() for line in run_tool(["otool", "-arch", item, "-hv", str(binary)]).splitlines()]
        filetypes = []
        for position, header in enumerate(headers):
            if header and header[0] == "magic" and "filetype" in header:
                column = header.index("filetype")
                if position + 1 < len(headers) and column < len(headers[position + 1]):
                    filetypes.append(headers[position + 1][column])
        if filetypes != ["EXECUTE"]:
            raise HelperValidationError(f"The {item} index helper is not a Mach-O executable")
        build = run_tool(["xcrun", "vtool", "-arch", item, "-show-build", str(binary)])
        versions = re.findall(r"^\s*minos\s+(\S+)\s*$", build, flags=re.MULTILINE)
        platforms = re.findall(r"^\s*platform\s+(\S+)\s*$", build, flags=re.MULTILINE)
        if platforms != ["MACOS"] or len(versions) != 1:
            raise HelperValidationError(f"Cannot verify the {item} macOS deployment target")
        minimums[item] = versions[0]
        if version_components(versions[0]) > target:
            raise HelperValidationError(
                f"The {item} index helper requires macOS {versions[0]}, "
                f"but the app supports macOS {deployment_target}; rebuild the helper for that target"
            )
        libraries = run_tool(["otool", "-arch", item, "-L", str(binary)]).splitlines()[1:]
        dependencies[item] = [line.strip().split(" (", 1)[0] for line in libraries if line.strip()]
        for dependency in dependencies[item]:
            path = PurePosixPath(dependency)
            if (not path.is_absolute() or ".." in path.parts
                    or not path.as_posix().startswith(("/usr/lib/", "/System/Library/Frameworks/"))):
                raise HelperValidationError(f"The {item} index helper requires an unbundled library: {dependency}")
    if require_workbuddy_account_scope:
        help_text = run_tool([str(binary), "serve", "--help"])
        if re.search(r"^\s*--require-workbuddy-account-scope(?:\s|$)", help_text, flags=re.MULTILINE) is None:
            raise HelperValidationError(
                "The index helper lacks managed WorkBuddy account-scoped search; use the updated release component"
            )
    return {"binary": str(binary), "architectures": sorted(architectures),
            "minimum_macos": minimums, "app_deployment_target": deployment_target,
            "workbuddy_account_scope_required": require_workbuddy_account_scope,
            "system_dependencies": dependencies}


def main() -> int:
    """Parses release parameters and reports readiness without starting an index service.

    Returns:
        Zero for a compatible component, or one with a concise failure explanation.
    """
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--arch", choices=("universal", "arm64"), default="universal")
    parser.add_argument("--deployment-target", default="14.0")
    parser.add_argument("--require-workbuddy-account-scope", action="store_true")
    parser.add_argument("--require-compact-dialogue", action="store_true")
    args = parser.parse_args()
    try:
        result = validate_helper(args.binary, args.arch, args.deployment_target,
                                 require_workbuddy_account_scope=args.require_workbuddy_account_scope)
        if args.require_compact_dialogue:
            version = run_tool([result["binary"], "version"])
            if not version.split(" (", 1)[0].endswith("-compact-v2"):
                raise HelperValidationError(
                    "Rebuild the compact dialogue helper with scripts/agent-index/build.sh"
                )
            result["compact_dialogue"] = True
    except HelperValidationError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
