#!/usr/bin/env python3
"""Plan and publish a release of Super and Snap.

Runs in .github/workflows/macos.yml after a push to main (Docs/releases.md):

  plan     Collect the release notes added since the last published release,
           and decide which apps changed. Only those are rebuilt.
  publish  Sign each new ZIP for Sparkle, add it to that app's own appcast,
           and publish a GitHub release with the ZIPs and both appcasts.

Each app's appcast only gains an item when that app changed, with that app's
notes alone, so Snap never offers an update for a Super-only change.
"""

import argparse
from datetime import datetime, timezone
import email.utils
import hashlib
import html
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

from release_notes import APPS, EMPTY_TREE, notes_between

VERSION = re.compile(r"0\.0\.([1-9][0-9]*)")
TAG = re.compile(r"v0\.0\.([1-9][0-9]*)")
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_TOOLS = (
    "https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz",
    "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27",
)
MINIMUM_SYSTEM_VERSION = "26.0"
# Versions are 0.0.(run number of macos.yml + this). 0.0.63 was the last
# release before this workflow started counting, and versions must only grow.
RUN_NUMBER_OFFSET = 63
APPCAST_ITEMS = 10
ET.register_namespace("sparkle", SPARKLE_NS)


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def version_number(version):
    match = VERSION.fullmatch(version)
    if not match:
        raise ValueError(f"Unexpected version {version!r}")
    return int(match.group(1))


def zip_name(app, version):
    return f"{app}-{version}-macOS-arm64.zip"


def appcast_name(app):
    return f"{app.lower()}-appcast.xml"


# MARK: - Planning

def published_versions(releases):
    numbers = []
    for release in releases:
        match = TAG.fullmatch(release["tag_name"])
        if match and not release["draft"] and not release["prerelease"]:
            numbers.append(int(match.group(1)))
    return numbers


def release_build(run_number):
    if not re.fullmatch(r"[1-9][0-9]*", run_number):
        raise ValueError(f"Unexpected run number {run_number!r}")
    return int(run_number) + RUN_NUMBER_OFFSET


def make_plan(build, releases, notes_since):
    """notes_since(tag or None) returns the (app, "- bullet") pairs added since that release."""
    last = max(published_versions(releases), default=0)
    previous_tag = f"v0.0.{last}" if last else None
    plan = {"version": f"0.0.{build}", "build": build, "previous_tag": previous_tag, "skip": build <= last}
    # Notes are taken from the last published release, not the last push, so
    # the notes of a failed build are carried into the next release.
    pairs = [] if plan["skip"] else notes_since(previous_tag)
    notes = {app: [line[2:].strip() for name, line in pairs if name == app] for app in APPS}
    plan["notes"] = {app: bullets for app, bullets in notes.items() if bullets}
    plan["apps"] = [app for app in APPS if app in plan["notes"]]
    plan["skip"] = plan["skip"] or not plan["apps"]
    return plan


def committed_notes_since(tag):
    if tag is None:
        return notes_between(EMPTY_TREE, "HEAD")
    commit = f"refs/tags/{tag}^{{commit}}"
    subprocess.run(["git", "merge-base", "--is-ancestor", commit, "HEAD"], check=True)
    return notes_between(commit, "HEAD")


def list_releases(repo):
    pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"))
    return [release for page in pages for release in page]


def command_plan(args):
    plan = make_plan(
        release_build(os.environ["GITHUB_RUN_NUMBER"]), list_releases(os.environ["GITHUB_REPOSITORY"]),
        committed_notes_since,
    )
    args.output_dir.mkdir(parents=True, exist_ok=True)
    (args.output_dir / "plan.json").write_text(json.dumps(plan, indent=2) + "\n")
    outputs = {
        "skip": str(plan["skip"]).lower(), "version": plan["version"], "build": str(plan["build"]),
        "apps": " ".join(app.lower() for app in plan["apps"]), "sign_apps": " ".join(plan["apps"]),
    }
    with open(os.environ.get("GITHUB_OUTPUT", os.devnull), "a") as output:
        for key, value in outputs.items():
            output.write(f"{key}={value}\n")
    if plan["skip"]:
        print(f"Nothing to publish for {plan['version']}")
    else:
        print(f"Release {plan['version']} rebuilds {', '.join(plan['apps'])}")


# MARK: - Appcasts

def notes_html(bullets):
    def inline(text):
        text = html.escape(text, quote=False)
        return re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    return "<ul>\n" + "".join(f"<li>{inline(bullet)}</li>\n" for bullet in bullets) + "</ul>"


def parse_appcast(text):
    root = ET.fromstring(text)
    items = []
    for item in root.iter("item"):
        enclosure = item.find("enclosure")
        items.append({
            "title": item.findtext("title", ""),
            "pubDate": item.findtext("pubDate", ""),
            "version": item.findtext(f"{{{SPARKLE_NS}}}version", ""),
            "shortVersion": item.findtext(f"{{{SPARKLE_NS}}}shortVersionString", ""),
            "minimumSystemVersion": item.findtext(f"{{{SPARKLE_NS}}}minimumSystemVersion", MINIMUM_SYSTEM_VERSION),
            "description": item.findtext("description", ""),
            "url": enclosure.get("url"),
            "length": enclosure.get("length"),
            "signature": enclosure.get(f"{{{SPARKLE_NS}}}edSignature"),
        })
    return items


def in_repository(url, repo):
    # Every release is in this repository; older items were published when it
    # had another name.
    return re.sub(r"^https://github\.com/[^/]+/[^/]+/releases/", f"https://github.com/{repo}/releases/", url)


def render_appcast(app, repo, items):
    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = app
    ET.SubElement(channel, "link").text = f"https://github.com/{repo}/releases"
    ET.SubElement(channel, "description").text = f"Updates for {app}"
    ET.SubElement(channel, "language").text = "en"
    for entry in items[:APPCAST_ITEMS]:
        item = ET.SubElement(channel, "item")
        ET.SubElement(item, "title").text = entry["title"]
        ET.SubElement(item, "pubDate").text = entry["pubDate"]
        ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = entry["version"]
        ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = entry["shortVersion"]
        ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = entry["minimumSystemVersion"]
        ET.SubElement(item, "description").text = entry["description"]
        ET.SubElement(item, "enclosure", {
            "url": in_repository(entry["url"], repo), "length": entry["length"], "type": "application/octet-stream",
            f"{{{SPARKLE_NS}}}edSignature": entry["signature"],
        })
    ET.indent(rss)
    return '<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(rss, encoding="unicode") + "\n"


def new_item(app, repo, plan, archive, signature):
    version = plan["version"]
    return {
        "title": f"{app} {version}",
        "pubDate": email.utils.format_datetime(datetime.now(timezone.utc)),
        "version": str(plan["build"]),
        "shortVersion": version,
        "minimumSystemVersion": MINIMUM_SYSTEM_VERSION,
        "description": notes_html(plan["notes"][app]),
        "url": f"https://github.com/{repo}/releases/download/v{version}/{archive.name}",
        "length": str(archive.stat().st_size),
        "signature": signature,
    }


def sparkle_sign_update(directory):
    url, digest = SPARKLE_TOOLS
    archive = directory / "sparkle.tar.xz"
    with urllib.request.urlopen(url, timeout=120) as response:
        archive.write_bytes(response.read())
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise RuntimeError("Sparkle tools failed SHA-256 verification")
    tool = directory / "sign_update"
    with tarfile.open(archive) as tar:
        # Only this one regular file is read out of the archive.
        names = [name for name in tar.getnames() if name in {"bin/sign_update", "./bin/sign_update"}]
        member = tar.getmember(names[0])
        if not member.isfile():
            raise RuntimeError("Unexpected sign_update entry in Sparkle's tools")
        tool.write_bytes(tar.extractfile(member).read())
    tool.chmod(0o700)
    return tool


def ed_signature(tool, key_file, archive):
    output = subprocess.check_output([tool, "--ed-key-file", key_file, archive], text=True)
    match = re.search(r'sparkle:edSignature="([A-Za-z0-9+/=]+)" length="([0-9]+)"', output)
    if not match or int(match.group(2)) != archive.stat().st_size:
        raise RuntimeError(f"Sparkle did not sign {archive.name}")
    subprocess.run([tool, "--verify", "--ed-key-file", key_file, archive, match.group(1)], check=True, capture_output=True)
    return match.group(1)


# MARK: - Publication

def release_body(plan, links):
    downloads = " · ".join(f"[{app}]({links[app]})" for app in APPS)
    requirements = (
        "Requires macOS 26 or later and Apple silicon. Unzip, then drag the app into Applications. "
        "Both apps are signed with Developer ID, notarized by Apple, and update themselves from "
        "**Check for Updates…** in their menu."
    )
    sections = []
    for app in APPS:
        bullets = plan["notes"].get(app)
        content = "\n".join(f"- {bullet}" for bullet in bullets) if bullets else "_No changes in this release._"
        sections.append(f"#### {app}\n\n{content}")
    return f"Download {downloads}\n\n{requirements}\n\n### Changelog:\n\n" + "\n\n".join(sections) + "\n"


def forbidden_strings():
    values = [line.strip() for line in os.environ.get("FORBIDDEN_STRINGS", "").splitlines() if line.strip()]
    if not values:
        raise SystemExit("Configure FORBIDDEN_STRINGS in the release environment")
    return values


def check_forbidden(paths, texts, values):
    needles = [form for value in values for form in (value.lower().encode(), value.lower().encode("utf-16-le"))]

    def check(data, where):
        lowered = data.lower()
        if any(needle in lowered for needle in needles):
            # Never print the matching value; the log is public.
            raise RuntimeError(f"Refusing to publish: {where} contains a forbidden string")

    for text in texts:
        check(text.encode(), "the release text")
    for path in paths:
        if path.suffix == ".zip":
            with zipfile.ZipFile(path) as archive:
                for member in archive.infolist():
                    if not member.is_dir():
                        check(archive.read(member), path.name)
        else:
            check(path.read_bytes(), path.name)


def verify_assets(release, files):
    assets = {asset["name"]: asset for asset in release["assets"]}
    if set(assets) != {path.name for path in files}:
        raise RuntimeError("Release must contain exactly the built ZIPs and both appcasts")
    for path in files:
        asset = assets[path.name]
        expected = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
        if asset.get("state") != "uploaded" or asset.get("digest") != expected or asset["size"] != path.stat().st_size:
            raise RuntimeError(f"Uploaded asset failed size/digest verification: {path.name}")


def release_for_tag(repo, tag, releases):
    matches = [release for release in releases if release["tag_name"] == tag]
    if len(matches) > 1:
        raise RuntimeError("Multiple releases use the same tag")
    return matches[0] if matches else None


def command_publish(args):
    repo, target = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
    plan = json.loads(args.plan.read_text())
    version, tag = plan["version"], f"v{plan['version']}"
    releases = list_releases(repo)
    existing = release_for_tag(repo, tag, releases)
    if existing and not existing["draft"]:
        print(f"{tag} is already published; leaving its assets unchanged")
        return
    key = os.environ.get("SPARKLE_PRIVATE_KEY", "").strip()
    if not key:
        raise SystemExit("Configure SPARKLE_PRIVATE_KEY in the release environment")
    values = forbidden_strings()
    with tempfile.TemporaryDirectory(prefix="publish-release-", dir=os.environ.get("RUNNER_TEMP")) as temp:
        temp = Path(temp)
        key_file = temp / "sparkle.key"
        key_file.write_text(key + "\n")
        key_file.chmod(0o600)
        tool = sparkle_sign_update(temp)
        files, appcasts, links = [], [], {}
        for app in APPS:
            previous = []
            if plan["previous_tag"]:
                subprocess.run(
                    ["gh", "release", "download", plan["previous_tag"], "--repo", repo,
                     "--pattern", appcast_name(app), "--dir", str(temp / "previous")],
                    check=True, capture_output=True,
                )
                previous = parse_appcast((temp / "previous" / appcast_name(app)).read_text())
            if app in plan["apps"]:
                archive = args.asset_dir / zip_name(app, version)
                if not archive.is_file() or not archive.stat().st_size:
                    raise SystemExit(f"{archive.name} must be signed before publishing")
                item = new_item(app, repo, plan, archive, ed_signature(tool, key_file, archive))
                previous = [item, *(entry for entry in previous if entry["shortVersion"] != version)]
                files.append(archive)
            if not previous:
                raise RuntimeError(f"{app} has no published build to link to")
            links[app] = in_repository(previous[0]["url"], repo)
            path = temp / appcast_name(app)
            path.write_text(render_appcast(app, repo, previous))
            appcasts.append(path)
        key_file.unlink()
        body = release_body(plan, links)
        check_forbidden([*files, *appcasts], [body], values)
        files += appcasts
        note_file = temp / "release.md"
        note_file.write_text(body)
        if not existing:
            gh("release", "create", tag, "--repo", repo, "--target", target, "--draft",
               "--title", version, "--notes-file", str(note_file))
        else:
            gh("release", "edit", tag, "--repo", repo, "--notes-file", str(note_file))
        gh("release", "upload", tag, "--repo", repo, "--clobber", *(str(path) for path in files))
        verify_assets(release_for_tag(repo, tag, list_releases(repo)), files)
        latest = version_number(version) > max(published_versions(releases), default=0)
        gh("release", "edit", tag, "--repo", repo, "--draft=false", f"--latest={str(latest).lower()}")
    print(f"Published https://github.com/{repo}/releases/tag/{tag}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    plan = sub.add_parser("plan")
    plan.add_argument("--output-dir", type=Path, required=True)
    publish = sub.add_parser("publish")
    publish.add_argument("--plan", type=Path, required=True)
    publish.add_argument("--asset-dir", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "plan":
        command_plan(args)
    else:
        command_publish(args)


if __name__ == "__main__":
    main()
