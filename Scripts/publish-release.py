#!/usr/bin/env python3
"""Publish exactly two complete release assets, with committed bullet notes."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from release_notes import APPS, EMPTY_TREE, format_notes, git, notes_between


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def list_releases(repo):
    pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"))
    return [release for page in pages for release in page]


def release_for_tag(repo, tag):
    result = subprocess.run(
        ["gh", "api", f"repos/{repo}/releases/tags/{tag}"], capture_output=True, text=True
    )
    if result.returncode == 0:
        return json.loads(result.stdout)
    if "HTTP 404" in result.stderr:
        # The tag endpoint only finds published releases. Authenticated release
        # listings also include drafts, including their uploaded asset digests.
        matches = [release for release in list_releases(repo) if release["tag_name"] == tag]
        if len(matches) > 1:
            raise RuntimeError("Multiple releases use the same pending tag")
        return matches[0] if matches else None
    raise RuntimeError(result.stderr)


def previous_release(repo, head, releases):
    ancestors = []
    for release in releases:
        if release["draft"] or release["prerelease"] or not re.fullmatch(r"v0\.0\.[1-9][0-9]*", release["tag_name"]):
            continue
        sha = gh("api", f"repos/{repo}/commits/{release['tag_name']}", "--jq", ".sha")
        if sha == head:
            raise RuntimeError("This commit already has a published release")
        if subprocess.run(["git", "merge-base", "--is-ancestor", sha, head]).returncode == 0:
            distance = int(git("rev-list", "--count", f"{sha}..{head}"))
            ancestors.append((distance, sha))
    return min(ancestors)[1] if ancestors else EMPTY_TREE


def verify_assets(release, files):
    assets = {asset["name"]: asset for asset in release["assets"]}
    if set(assets) != {path.name for path in files}:
        raise RuntimeError("Release must contain exactly the Super and Snap ZIPs")
    for path in files:
        asset = assets[path.name]
        expected = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
        if asset.get("state") != "uploaded" or asset.get("digest") != expected or asset["size"] != path.stat().st_size:
            raise RuntimeError(f"Uploaded asset failed size/digest verification: {path.name}")


def release_body(repo, version, notes):
    download = f"https://github.com/{repo}/releases/download/v{version}"
    links = " · ".join(f"[{app}]({download}/{app}-{version}-macOS-arm64.zip)" for app in APPS)
    requirements = (
        "Requires macOS 26 or later and Apple silicon. Unzip, then drag the app into Applications. "
        "Both apps are signed with Developer ID and notarized by Apple."
    )
    return f"Download {links}\n\n{requirements}\n\n{format_notes(notes)}\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--asset-dir", required=True, type=Path)
    parser.add_argument("--version", required=True)
    args = parser.parse_args()
    if not re.fullmatch(r"0\.0\.[1-9][0-9]*", args.version):
        parser.error("Expected an automatically generated 0.0.N version")
    repo, head = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
    tag = f"v{args.version}"
    files = [args.asset_dir / f"{app}-{args.version}-macOS-arm64.zip" for app in APPS]
    if any(not path.is_file() or path.stat().st_size == 0 for path in files):
        raise SystemExit("Both signed application ZIPs must be present before publishing")
    existing = release_for_tag(repo, tag)
    if existing and not existing["draft"]:
        actual = gh("api", f"repos/{repo}/commits/{tag}", "--jq", ".sha")
        if actual != head:
            raise RuntimeError("Refusing to reuse a release tag for another commit")
        # A rerun must not replace published, timestamped/notarized assets.
        if {asset["name"] for asset in existing["assets"]} != {path.name for path in files}:
            raise RuntimeError("Existing release is incomplete; refusing to rewrite it")
        print(f"{tag} is already published for this commit; leaving its assets unchanged")
        return
    if existing and existing["target_commitish"] != head:
        raise RuntimeError("Existing draft targets another commit")
    releases = list_releases(repo)
    base = previous_release(repo, head, releases)
    notes = notes_between(base, head)
    if not notes:
        raise RuntimeError("A release needs new committed bullet notes")
    body = release_body(repo, args.version, notes)
    with tempfile.TemporaryDirectory() as temp:
        note_file = Path(temp) / "release.md"
        note_file.write_text(body)
        if not existing:
            gh("release", "create", tag, "--repo", repo, "--target", head, "--draft", "--title", args.version, "--notes-file", str(note_file))
        else:
            gh("release", "edit", tag, "--repo", repo, "--notes-file", str(note_file))
        gh("release", "upload", tag, "--repo", repo, "--clobber", *(str(path) for path in files))
        verify_assets(release_for_tag(repo, tag), files)
        previous_numbers = [int(item["tag_name"].split(".")[-1]) for item in releases if not item["draft"] and re.fullmatch(r"v0\.0\.[1-9][0-9]*", item["tag_name"])]
        latest = int(args.version.split(".")[-1]) > max(previous_numbers, default=0)
        gh("release", "edit", tag, "--repo", repo, "--draft=false", f"--latest={str(latest).lower()}")
    print(f"Published https://github.com/{repo}/releases/tag/{tag}")


if __name__ == "__main__":
    main()
