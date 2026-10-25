#!/usr/bin/env python3
"""Build and deploy the gateway to one explicitly selected Ubuntu host."""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tarfile
import tempfile


def parse_args() -> argparse.Namespace:
    """Parse the selected server and local identity without loading credentials.

    Returns:
        Validated deployment arguments.
    """
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True)
    parser.add_argument("--domain", required=True)
    parser.add_argument("--identity", required=True, type=Path)
    parser.add_argument("--user", default="azureuser")
    parser.add_argument("--port", type=int, default=22)
    parser.add_argument("--known-hosts", type=Path, default=Path.home() / ".ssh" / "known_hosts")
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()
    for label, value in (("host", args.host), ("domain", args.domain)):
        if len(value) > 253 or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*", value):
            parser.error(f"Invalid {label}")
    if not re.fullmatch(r"[a-z_][a-z0-9_-]*", args.user):
        parser.error("Invalid SSH username")
    if not 1 <= args.port <= 65535:
        parser.error("Invalid SSH port")
    args.identity = args.identity.expanduser().resolve(strict=True)
    if args.identity.stat().st_mode & 0o077:
        parser.error("SSH identity must be readable only by its owner (chmod 600)")
    return args


def deploy(args: argparse.Namespace) -> None:
    """Upload a credential-free release and run its conservative installer.

    Args:
        args: Explicit SSH and HTTPS destination settings.

    Raises:
        subprocess.CalledProcessError: A build, upload, or install failed.
        RuntimeError: The remote temporary directory is not the expected path.
    """
    server_dir = Path(__file__).resolve().parents[1]
    release_dir = server_dir / "dist" / "linux-amd64"
    if not args.skip_build:
        subprocess.run(["bash", str(server_dir / "scripts" / "build-release.sh")], check=True)
    args.known_hosts = args.known_hosts.expanduser().resolve()
    args.known_hosts.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    common = [
        "-i", str(args.identity), "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
        "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={args.known_hosts}",
    ]
    destination = f"{args.user}@{args.host}"
    ssh = ["ssh", *common, "-p", str(args.port), destination]

    def remote(command: list[str], capture: bool = False) -> subprocess.CompletedProcess[str]:
        """Run one shell-quoted command on the selected server.

        Args:
            command: Arguments to quote as a single remote command.
            capture: Whether the result is needed locally.

        Returns:
            A successful subprocess result.
        """
        return subprocess.run([*ssh, shlex.join(command)], check=True, text=True, capture_output=capture)

    stage = remote(["mktemp", "-d", "/tmp/mytype-gateway.XXXXXXXX"], capture=True).stdout.strip()
    if not re.fullmatch(r"/tmp/mytype-gateway\.[A-Za-z0-9]{8}", stage):
        raise RuntimeError("Unexpected remote staging directory; refusing to continue")
    try:
        with tempfile.TemporaryDirectory(prefix="mytype-release-") as temporary:
            archive_path = Path(temporary) / "release.tar.gz"
            with tarfile.open(archive_path, "w:gz") as archive:
                for name in ("mytype-gateway", "gateway.example.json", "install-ubuntu.sh", "deploy"):
                    archive.add(release_dir / name, arcname=name)
            subprocess.run([
                "scp", *common, "-P", str(args.port), str(archive_path),
                f"{destination}:{stage}/release.tar.gz",
            ], check=True)
            remote(["tar", "-xzf", f"{stage}/release.tar.gz", "-C", stage])
            remote(["sudo", "bash", f"{stage}/install-ubuntu.sh", "--release-dir", stage, "--domain", args.domain])
    finally:
        primary_failure = sys.exc_info()[0] is not None
        try:
            remote(["sudo", "rm", "-rf", "--", stage])
        except subprocess.CalledProcessError:
            if not primary_failure:
                raise
            print(f"Could not remove deployment staging directory: {stage}", file=sys.stderr)


if __name__ == "__main__":
    deploy(parse_args())
