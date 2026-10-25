#!/usr/bin/env bash
# Build a small Linux release without modifying the desktop app.
# Args:
#   --out: Directory for the release files; defaults to server/dist/linux-amd64.
set -euo pipefail
server_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
release_dir="$server_dir/dist/linux-amd64"
while (($#)); do
  case "$1" in
    --out) release_dir="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
mkdir -p "$release_dir/deploy"
cd "$server_dir"
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o "$release_dir/mytype-gateway" .
install -m 0644 gateway.example.json "$release_dir/gateway.example.json"
install -m 0644 deploy/mytype-gateway.service "$release_dir/deploy/mytype-gateway.service"
install -m 0644 deploy/Caddyfile "$release_dir/deploy/Caddyfile"
install -m 0755 scripts/install-ubuntu.sh "$release_dir/install-ubuntu.sh"
printf 'Linux release: %s\n' "$release_dir"
