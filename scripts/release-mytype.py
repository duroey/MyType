#!/usr/bin/env python3
"""Build MyType from main and prepare signed, versioned GitHub Release assets."""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
REPO = "duroey/MyType"
URL = f"https://github.com/{REPO}/releases"
ACCOUNT = "com.mytype.app.sparkle"
KEY = (ROOT / "scripts/sparkle-public-key.txt").read_text().strip()
NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
APP_ID = "com.mytype.app"
HISTORY = 3


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def out(*command):
    return subprocess.check_output(command, text=True, cwd=ROOT).strip()


def run(*command, env=None):
    subprocess.run(command, check=True, cwd=ROOT, env=env)


def verify_source(commit, remote):
    require(out("git", "branch", "--show-current") == "main" and out("git", "rev-parse", "HEAD") == commit,
            "The integrated main checkout is required.")
    require(not out("git", "status", "--porcelain"), "Review uncommitted changes before releasing.")
    if remote:
        require(out("gh", "api", f"repos/{REPO}/commits/main", "--jq", ".sha") == commit,
                "GitHub main differs from this release source.")


def item_from_feed(tools, feed):
    run(tools / "sign_update", "--account", ACCOUNT, "--verify", feed)
    channel = ET.parse(feed).find("channel")
    require(channel is not None and channel.findtext(NS + "bundleIdentifier") == APP_ID,
            f"Unexpected bundle identifier in {feed}")
    items = channel.findall("item")
    require(len(items) == 1, f"Expected a single release in {feed}")
    return items[0]


def verify_file(tools, file, enclosure):
    require(file.stat().st_size == int(enclosure.attrib["length"]), f"Wrong length for {file}")
    run(tools / "sign_update", "--account", ACCOUNT, "--verify", file, enclosure.attrib[NS + "edSignature"])


@contextlib.contextmanager
def mounted_app(image):
    with tempfile.TemporaryDirectory() as directory:
        run("hdiutil", "attach", image, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", directory)
        try:
            yield Path(directory) / "MyType.app"
        finally:
            run("hdiutil", "detach", directory)


def inspect_app(app, feed, version, build, public):
    run("codesign", "--verify", "--deep", "--strict", app)
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    expected = dict(CFBundleIdentifier=APP_ID, CFBundleVersion=build, CFBundleShortVersionString=version,
                    SUPublicEDKey=KEY, SUFeedURL=f"{URL}/latest/download/{feed}", SURequireSignedFeed=True,
                    SUVerifyUpdateBeforeExtraction=True, SURequireFeedBundleIdentifier=True)
    require(all(info.get(k) == v for k, v in expected.items()), f"Incorrect identity or feed in {app}")
    require(out("lipo", "-archs", contents / "MacOS/Type4Me") == "arm64", "Expected arm64")
    for name in ("Helpers/agentsview", "Resources/AGENTSVIEW_LICENSE", "Resources/SPARKLE_LICENSE",
                 "Frameworks/Sparkle.framework/Sparkle", "Resources/THIRD_PARTY_LICENSES.txt"):
        require((contents / name).is_file(), f"Missing {name}")
    for name, mode in (("Helpers/agentsview", 0o755), ("Resources/AGENTSVIEW_LICENSE", 0o644)):
        require((contents / name).stat().st_mode & 0o777 == mode, f"Incorrect permissions for {name}")
    require(not (contents / "Resources/MyTypeCredentials.json").exists(), "Unexpected embedded credentials")
    runtime = contents / "Resources/DoubaoOffline"
    require(runtime.is_dir() == (feed == "appcast-offline.xml"), "Wrong offline runtime variant")
    if runtime.is_dir():
        run("python3", "scripts/bundle-doubao-offline-runtime.py", "--runtime-directory", runtime,
            "--deployment-target", info["LSMinimumSystemVersion"], "--verify-only")
    if public:
        run("xcrun", "stapler", "validate", app)
        run("spctl", "--assess", "--type", "execute", app)


def get_previous(tools, work, feed, releases, build):
    """Only use full archives authenticated by the corresponding signed feed."""
    previous = {}
    for index, release in enumerate(releases):
        if len(previous) == HISTORY:
            break
        folder = work / f"history-{index}"
        folder.mkdir(exist_ok=True)
        if isinstance(release, Path):
            folder = release
            if not (folder / feed).exists():
                continue
        else:
            names = {a["name"] for a in release["assets"]}
            if feed not in names:
                continue
            tag = release["tag_name"]
            run("gh", "release", "download", tag, "-R", REPO, "-p", feed, "-D", folder)
        source = item_from_feed(tools, folder / feed)
        old = source.findtext(NS + "version")
        require(old.isdigit() and int(old) < int(build), f"Build must exceed {old}")
        full = source.find("enclosure")
        name = full.attrib["url"].split("/")[-1]
        # A signed, patch-only trial advances the build number but cannot be
        # used as the full archive for generating a subsequent delta.
        if name.endswith(".delta") and any(
            patch.get("url") == full.get("url") for patch in source.findall(f"{NS}deltas/enclosure")
        ):
            continue
        require(re.fullmatch(r"MyType-[A-Za-z0-9.-]+\.dmg", name), "Unexpected archive name")
        if not isinstance(release, Path):
            require(name in names and full.attrib["url"] == f"{URL}/download/{tag}/{name}",
                    "Previous archive does not match its release")
            run("gh", "release", "download", tag, "-R", REPO, "-p", name, "-D", folder)
        verify_file(tools, folder / name, full)
        previous[old] = folder / name
    return previous


def generate_feed(tools, work, assets, dmg, previous, notes, version, build, tag, feed, public):
    archives = work / "archives"
    archives.mkdir()
    for file in [dmg, *previous.values()]:
        shutil.copy2(file, archives / file.name)
    (archives / dmg.with_suffix(".txt").name).write_text(notes)
    prefix = f"{URL}/download/{tag}/"
    xml = archives / feed
    run(tools / "generate_appcast", "--account", ACCOUNT, "--versions", build, "--maximum-deltas",
        str(HISTORY), "--embed-release-notes", "--download-url-prefix", prefix, "-o", xml, archives)
    # Sparkle names deltas using the app name and build numbers alone. Both variants
    # share those values and need distinct asset names on the same GitHub release.
    if feed == "appcast-offline.xml":
        data = xml.read_bytes()
        for patch in archives.glob("*.delta"):
            renamed = "offline-" + patch.name
            data = data.replace((prefix + patch.name).encode(), (prefix + renamed).encode())
            patch.rename(archives / renamed)
        xml.write_bytes(data)
        run(tools / "sign_update", "--account", ACCOUNT, xml)
    item = item_from_feed(tools, xml)
    require(item.findtext(NS + "version") == build and item.findtext(NS + "shortVersionString") == version,
            "The feed does not describe the new build")
    require(item.findtext("description", "").strip() == notes.strip(), "Missing embedded release notes")
    full = item.findall("enclosure")
    require(len(full) == 1 and full[0].get("url") == prefix + dmg.name,
            f"{feed} must point to the full DMG for this release")
    deltas = item.findall(f"{NS}deltas/enclosure")
    # Sparkle can omit every patch. Only local rehearsals may bootstrap a full-only build.
    require(not public or deltas,
            f"{feed} has no delta. Check compatible signed previous builds before publishing.")
    verify_file(tools, dmg, full[0])
    shutil.copy2(dmg, assets / dmg.name)
    for delta in deltas:
        source = delta.attrib[NS + "deltaFrom"]
        patch = archives / delta.attrib["url"].split("/")[-1]
        require(source in previous and patch.suffix == ".delta" and delta.attrib["url"] == prefix + patch.name,
                "Invalid delta source or URL")
        verify_file(tools, patch, delta)
        # A signature only authenticates the patch. Also apply it to the actual old
        # image and verify the reconstructed app before exposing the new feed.
        with mounted_app(previous[source]) as base, tempfile.TemporaryDirectory() as temp:
            restored = Path(temp) / "MyType.app"
            run(tools / "BinaryDelta", "apply", base, restored, patch)
            inspect_app(restored, feed, version, build, public)
        shutil.copy2(patch, assets / patch.name)
    shutil.copy2(xml, assets / feed)


def github_release(args, tag, commit, assets, releases):
    draft = next((r for r in releases if r["tag_name"] == tag), None)
    params = ["-R", REPO, "--target", commit, "--title", f"MyType {args.version}",
              "--notes-file", args.notes]
    if draft:
        require(draft["draft"] and not draft["assets"], "Existing release has assets or is published. Inspect it first.")
        run("gh", "release", "edit", tag, *params)
    else:
        run("gh", "release", "create", tag, "--draft", *params)
    run("gh", "release", "upload", tag, "-R", REPO, *sorted(assets.iterdir()))
    uploaded = json.loads(out("gh", "release", "view", tag, "-R", REPO, "--json", "assets,isDraft,targetCommitish"))
    actual = {a["name"]: a["size"] for a in uploaded["assets"]}
    require(uploaded["isDraft"] and uploaded["targetCommitish"] == commit
            and actual == {f.name: f.stat().st_size for f in assets.iterdir()}, "Draft verification failed")
    if args.publish:
        verify_source(commit, True)
        run("gh", "release", "edit", tag, "-R", REPO, "--draft=false", "--latest")
        require(out("gh", "api", f"repos/{REPO}/releases/latest", "--jq", ".tag_name") == tag,
                "Latest release did not advance")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", help="Display version, e.g. 2.11.0")
    parser.add_argument("build", help="Strictly increasing integer, e.g. 2026122002")
    parser.add_argument("--notes", type=Path, required=True, help="Chinese and English separated by a line with ---")
    parser.add_argument("--rebuild", action="store_true", help="Use a unique tag for a build-only update")
    parser.add_argument("--offline-runtime", type=Path, help="Also build an independently signed offline feed")
    parser.add_argument("--previous", type=Path, action="append", help="Previous local assets directory, newest first")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--local", action="store_true", help="Self-signed local rehearsal. No GitHub writes.")
    mode.add_argument("--draft", action="store_true", help="Upload notarized assets to a GitHub draft")
    mode.add_argument("--publish", action="store_true", help="Build, verify draft and publish as latest")
    args = parser.parse_args()
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", args.version) and re.fullmatch(r"[1-9][0-9]*", args.build),
            "Expected a three-part version and a positive integer build")
    args.notes = args.notes.resolve()
    notes = args.notes.read_text().strip()
    require(len(notes.split("\n---\n")) == 2 and all(s.strip() for s in notes.split("\n---\n")),
            "Provide both translations, separated by ---")
    tag = "v" + args.version + (f"-build.{args.build}" if args.rebuild else "")
    commit = out("git", "rev-parse", "HEAD")
    verify_source(commit, not args.local)
    env = os.environ.copy()
    if args.local:
        env["CODESIGN_IDENTITY"] = "MyType"
        env.setdefault("AGENTSVIEW_BINARY", "/Applications/MyType.app/Contents/Helpers/agentsview")
        env.setdefault("AGENTSVIEW_LICENSE", "/Applications/MyType.app/Contents/Resources/AGENTSVIEW_LICENSE")
        releases = [path.resolve() for path in args.previous or []]
    else:
        require(not args.previous, "Distribution uses GitHub's published archives")
        identities = out("security", "find-identity", "-v", "-p", "codesigning")
        require("Developer ID Application:" in identities, "No valid Developer ID Application identity for distribution")
        releases = json.loads(out("gh", "api", f"repos/{REPO}/releases?per_page=50"))
        existing = next((r for r in releases if r["tag_name"] == tag), None)
        require(not existing or (existing["draft"] and not existing["assets"]), "Tag already released or has draft assets")
        require(not out("git", "ls-remote", "--tags", "origin", "refs/tags/" + tag), "Tag already exists")
    previous = releases if args.local else [r for r in releases if not r["draft"] and not r["prerelease"]]
    require(not previous or args.offline_runtime or args.local
            or not any(a["name"] == "appcast-offline.xml" for a in previous[0]["assets"]),
            "An offline feed is live. Supply --offline-runtime to keep serving it.")
    work = ROOT / "dist" / ("local" if args.local else "releases") / f"{tag}-{args.build}"
    assets = work / "assets"
    require(not work.exists(), f"Output exists, inspect before retrying: {work}")
    assets.mkdir(parents=True)
    # Local rehearsals can use a warm SwiftPM scratch directory. Always invoke
    # swift build for the checked-out revision, even when inputs are unchanged.
    scratch = work / "spm"
    if args.local and env.get("SWIFTPM_SCRATCH_PATH"):
        scratch = Path(env["SWIFTPM_SCRATCH_PATH"]).resolve()
    run("swift", "package", "--scratch-path", scratch, "resolve")
    tools = scratch / "artifacts/sparkle/Sparkle/bin"
    require(out(tools / "generate_keys", "--account", ACCOUNT, "-p") == KEY, "Signing account does not match public key")
    for variable in ("BINARY", "SKIP_BUILD", "TYPE4ME_DEV_BUILD", "BUNDLED_CREDENTIALS_FILE",
                     "HELPER_ENTITLEMENTS", "APP_ENTITLEMENTS", "LOCAL_SIGNING_IDENTITY"):
        env.pop(variable, None)
    env.update(APP_FLAVOR="mytype", VARIANT="pure", ARCH="arm64", APP_VERSION=args.version, APP_BUILD=args.build,
               APP_NAME="MyType", APP_EXECUTABLE="Type4Me", APP_BUNDLE_ID=APP_ID, URL_SCHEME="mytype",
               ENABLE_CPPJIEBA="0", SWIFTPM_SCRATCH_PATH=str(scratch), SKIP_NOTARIZE=str(int(args.local)))
    variants = [("standard", "appcast.xml", "")]
    if args.offline_runtime:
        variants.append(("offline", "appcast-offline.xml", str(args.offline_runtime.resolve(strict=True))))
    for variant, feed, runtime in variants:
        folder = work / variant
        folder.mkdir()
        bases = get_previous(tools, folder, feed, previous, args.build)
        stem = f"MyType-{args.version}-{args.build}-{variant}-arm64"
        env.update(OUT_DIR=str(folder), DMG_NAME=stem, DOUBAO_OFFLINE_RUNTIME_DIR=runtime)
        run("bash", "scripts/build-dmg.sh", env=env)
        dmg = folder / (stem + ("-signed.dmg" if args.local else "-notarized.dmg"))
        run("codesign", "--verify", "--strict", dmg)
        if not args.local:
            run("xcrun", "stapler", "validate", dmg)
        with mounted_app(dmg) as app:
            inspect_app(app, feed, args.version, args.build, not args.local)
        generate_feed(tools, folder, assets, dmg, bases, notes, args.version, args.build, tag, feed, not args.local)
        # Keep the signed app, assets, and logs. Remove only redundant staging
        # copies in the fresh directory created for this variant.
        for temp in [folder / "archives", folder / "dmg-stage", *folder.glob("history-*")]:
            shutil.rmtree(temp)
        for temp in (folder / (stem + ".dmg"), dmg, folder / "app-notary.zip"):
            temp.unlink(missing_ok=True)
    with (assets / "SHA256SUMS.txt").open("w") as manifest:
        for file in sorted(assets.iterdir()):
            if file.name == "SHA256SUMS.txt":
                continue
            digest = hashlib.sha256()
            with file.open("rb") as data:
                for chunk in iter(lambda: data.read(1024 * 1024), b""):
                    digest.update(chunk)
            print(digest.hexdigest(), " " + file.name, file=manifest)
    verify_source(commit, not args.local)
    print(f"Verified {commit} assets at {assets}")
    if not args.local:
        github_release(args, tag, commit, assets, releases)


if __name__ == "__main__":
    main()
