#!/usr/bin/env python3
"""Ask the public release repository to build, sign, and publish a main commit.

Runs in this private repository's CI after a push to main. It writes one
build request, builds/VERSION.json, to the public repository with a
write-only deploy key. The request names the source commit and carries the
release-note bullets of this push, grouped by app; the source itself, its
history, and its authors never leave this repository.
"""

import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import time
import urllib.request

from release_notes import APPS, new_branch_base, notes_between

PUBLIC_REPO = "nocdn/super-releases"
# Commits in the public repository are made by this GitHub-provided identity.
BOT = ("github-actions[bot]", "41898828+github-actions[bot]@users.noreply.github.com")
VERSION = re.compile(r"0\.0\.[1-9][0-9]*")


def build_request(base, head, version, build):
    notes = notes_between(base, head)
    by_app = {}
    for app in APPS:
        bullets = [line[2:].strip() for name, line in notes if name == app]
        if bullets:
            by_app[app] = bullets
    return {"version": version, "build": build, "source_commit": head, "notes": by_app}


def check_forbidden(text):
    values = [line.strip().lower() for line in os.environ.get("FORBIDDEN_STRINGS", "").splitlines() if line.strip()]
    if not values:
        raise SystemExit("Configure FORBIDDEN_STRINGS in this repository's release environment")
    if any(value in text.lower() for value in values):
        # Never print the value: the public repository would show it.
        raise SystemExit("Refusing to send a build request that contains a forbidden string")


def github_known_hosts():
    # GitHub's SSH host keys, from its HTTPS metadata endpoint, so the deploy
    # key is only ever offered to github.com.
    request = urllib.request.Request("https://api.github.com/meta")
    if os.environ.get("GH_TOKEN"):
        # Anonymous API calls from shared runners are rate limited.
        request.add_header("Authorization", f"Bearer {os.environ['GH_TOKEN']}")
    with urllib.request.urlopen(request, timeout=30) as response:
        keys = json.load(response)["ssh_keys"]
    return "".join(f"github.com {key}\n" for key in keys)


def git(*args, cwd=None, env=None):
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout


def push_request(request, deploy_key):
    with tempfile.TemporaryDirectory(prefix="public-build-request-") as temp:
        temp = Path(temp)
        key, hosts, checkout = temp / "deploy-key", temp / "known_hosts", temp / "public"
        key.write_text(deploy_key.strip() + "\n")
        key.chmod(0o600)
        hosts.write_text(github_known_hosts())
        env = {
            **os.environ,
            "GIT_SSH_COMMAND": " ".join(shlex.quote(part) for part in [
                "ssh", "-i", str(key), "-o", "IdentitiesOnly=yes", "-o", f"UserKnownHostsFile={hosts}",
                "-o", "StrictHostKeyChecking=yes",
            ]),
            "GIT_AUTHOR_NAME": BOT[0], "GIT_AUTHOR_EMAIL": BOT[1],
            "GIT_COMMITTER_NAME": BOT[0], "GIT_COMMITTER_EMAIL": BOT[1],
        }
        git("clone", "--quiet", "--depth", "50", f"git@github.com:{PUBLIC_REPO}.git", str(checkout), env=env)
        path = checkout / "builds" / f"{request['version']}.json"
        if path.exists():
            existing = json.loads(path.read_text())
            if existing.get("source_commit") != request["source_commit"]:
                raise SystemExit(f"{path.name} already requests another commit")
            print(f"{path.name} was already requested; nothing to do")
            return
        path.parent.mkdir(exist_ok=True)
        text = json.dumps(request, indent=2) + "\n"
        check_forbidden(text)
        path.write_text(text)
        git("add", str(path.relative_to(checkout)), cwd=checkout, env=env)
        git("commit", "--quiet", "-m", f"Build {request['version']}", cwd=checkout, env=env)
        for attempt in range(5):
            try:
                git("push", "--quiet", "origin", "HEAD:main", cwd=checkout, env=env)
                break
            except subprocess.CalledProcessError:
                if attempt == 4:
                    raise
                time.sleep(3 * (attempt + 1))
                git("pull", "--quiet", "--rebase", "origin", "main", cwd=checkout, env=env)
        print(f"Requested {request['version']} for {', '.join(request['notes'])}")


def main():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    head = os.environ["GITHUB_SHA"]
    base = event["before"]
    if set(base) == {"0"}:
        base = new_branch_base(head)
    run_number = os.environ["GITHUB_RUN_NUMBER"]
    version = f"0.0.{run_number}"
    if not VERSION.fullmatch(version):
        raise SystemExit("Unexpected version")
    request = build_request(base, head, version, int(run_number))
    if not request["notes"]:
        raise SystemExit("A release needs new committed bullet notes")
    deploy_key = os.environ.get("RELEASES_DEPLOY_KEY", "")
    if "PRIVATE KEY" not in deploy_key:
        raise SystemExit("Configure RELEASES_DEPLOY_KEY in this repository's release environment")
    push_request(request, deploy_key)


if __name__ == "__main__":
    main()
