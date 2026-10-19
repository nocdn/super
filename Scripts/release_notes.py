#!/usr/bin/env python3
"""Validate committed, append-only release notes locally and in CI."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
NOTE_NAME = re.compile(r"ReleaseNotes/\d{4}-\d{2}-\d{2}-[a-z0-9]+(?:-[a-z0-9]+)*\.md\Z")


def git(*args):
    return subprocess.check_output(["git", *args]).decode("utf-8").rstrip("\n")


def validate_note(path, text):
    if not NOTE_NAME.fullmatch(path):
        raise ValueError(f"{path}: use ReleaseNotes/YYYY-MM-DD-short-description.md")
    lines = [line for line in text.splitlines() if line.strip()]
    if not 1 <= len(lines) <= 8:
        raise ValueError(f"{path}: write 1–8 concise bullet points")
    for line in lines:
        if not line.startswith("- ") or not 8 <= len(line[2:].strip()) <= 240:
            raise ValueError(f"{path}: each line must be a '- ' bullet of 8–240 characters")
        if re.match(r"- (TODO|TBD|PLACEHOLDER)\b", line, re.I):
            raise ValueError(f"{path}: replace placeholder text with actual changes")
    return lines


def notes_between(base, head):
    # --no-renames makes moving an old note a deletion, which is rejected.
    raw = subprocess.check_output([
        "git", "diff", "--name-status", "--no-renames", "-z", base, head, "--"
    ]).decode("utf-8").split("\0")
    changes = list(zip(raw[0::2], raw[1::2]))
    if not changes:
        return []
    notes = []
    for status, path in changes:
        if not path.startswith("ReleaseNotes/"):
            continue
        if status != "A":
            raise ValueError(f"{path}: published notes are append-only; add a new note instead")
        mode = git("ls-tree", head, "--", path).split()[0]
        if mode != "100644":
            raise ValueError(f"{path}: notes must be regular, non-executable Markdown files")
        text = git("show", f"{head}:{path}")
        notes.extend(validate_note(path, text))
    if not notes:
        raise ValueError(
            "This push has no new committed release note. Add "
            "ReleaseNotes/YYYY-MM-DD-short-description.md with concise '- ' bullets, "
            "commit it with the changes, and push again."
        )
    return notes


def new_branch_base(head, remote="origin"):
    candidate = f"refs/remotes/{remote}/main"
    result = subprocess.run(
        ["git", "merge-base", head, candidate], capture_output=True, text=True
    )
    return result.stdout.strip() if result.returncode == 0 else EMPTY_TREE


def check_push(remote, lines):
    for line in lines:
        local_ref, head, remote_ref, base = line.split()
        if not remote_ref.startswith("refs/heads/") or set(head) == {"0"}:
            continue
        if set(base) == {"0"}:
            base = new_branch_base(head, remote)
        elif subprocess.run(
            ["git", "cat-file", "-e", f"{base}^{{commit}}"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        ).returncode:
            raise ValueError("Fetch the remote branch before pushing so its release notes can be checked")
        notes_between(base, head)


def check_ci_event():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    head = os.environ["GITHUB_SHA"]
    if os.environ["GITHUB_EVENT_NAME"] == "pull_request":
        base = event["pull_request"]["base"]["sha"]
    elif os.environ["GITHUB_EVENT_NAME"] == "push":
        base = event["before"]
        if set(base) == {"0"}:
            base = new_branch_base(head)
    else:
        raise ValueError("Release-note validation requires a push or pull_request event")
    notes = notes_between(base, head)
    print(f"Validated {len(notes)} release-note bullet(s).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for command in ("check", "render"):
        item = sub.add_parser(command)
        item.add_argument("--base", required=True)
        item.add_argument("--head", default="HEAD")
    push = sub.add_parser("pre-push")
    push.add_argument("remote")
    push.add_argument("url", nargs="?")
    sub.add_parser("ci")
    args = parser.parse_args()
    try:
        if args.command == "pre-push":
            check_push(args.remote, sys.stdin)
        elif args.command == "ci":
            check_ci_event()
        else:
            notes = notes_between(args.base, args.head)
            print("\n".join(notes) if args.command == "render" else f"Validated {len(notes)} release-note bullet(s).")
    except (ValueError, subprocess.CalledProcessError) as error:
        print(f"Release notes required: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
