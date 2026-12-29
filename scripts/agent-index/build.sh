#!/bin/bash
# Apply the desktop policy only to an exported source tree. Do not modify the
# caller's AgentsView checkout, configuration, or live archive.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
source_tree="${1:?Pass a local AgentsView checkout}"
output="${2:?Pass a new build directory}"
revision=2e0de4ada44f0742c7fd7efc04104396423e558c
test "$(git -C "$source_tree" rev-parse --verify "$revision^{commit}")" = "$revision"
mkdir "$output"
output="$(cd "$output" && pwd -P)"
mkdir "$output/src"
git -C "$source_tree" archive "$revision" | tar -x -C "$output/src"
# The helper's embedded upstream pricing snapshot is a generated build input.
snapshot=internal/pricing/snapshot/litellm_snapshot.json.gz
cp "$source_tree/$snapshot" "$output/src/$snapshot"
cd "$output/src"
echo "a9b59c9780c31c299a7049d5cc15d6dec6b4418cf6f5363f85c35e85c965d3ac  $snapshot" | shasum -a 256 -c -
# Use patch outside any Git checkout, including when output lives in .build.
patch -p1 -f -F 0 < "$here/helper.patch"
cp "$here"/vector/*.go internal/vector/
cp "$here"/db/*.go internal/db/
mkdir cmd/compactprobe
cp "$here/probe/main.go" cmd/compactprobe/
export CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 MACOSX_DEPLOYMENT_TARGET=14.0
export GOMAXPROCS="${GOMAXPROCS:-4}"
flags=(-mod=readonly -trimpath -buildvcs=false -tags fts5,kit_posthog_disabled)
go run "${flags[@]}" ./cmd/compactprobe
go build "${flags[@]}" -ldflags="-s -w -X main.version=2e0de4ad-compact-v3 -X main.commit=$revision" \
    -o "$output/agentsview" ./cmd/agentsview
cp LICENSE "$output/AGENTSVIEW_LICENSE"
"$output/agentsview" version
