#!/usr/bin/env python3
"""Install/manage this repository's non-root macOS Actions runner."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import socket
import subprocess
import sys
import tempfile
import urllib.request

REPO = "nocdn/super"
RUNNER_LABEL = "super-release"
DEFAULT_DIRECTORY = Path.home() / ".local/share/super-actions-runner"
POWER_LABEL = "com.nocdn.super-release-power"
API = "https://api.github.com/repos/actions/runner/releases/latest"


def run(args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, **kwargs)


def github(*args):
    return run(["gh", "api", *args], capture_output=True, text=True).stdout.strip()


def runner_asset(release):
    version = release["tag_name"].removeprefix("v")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected a stable Actions runner release")
    name = f"actions-runner-osx-arm64-{version}.tar.gz"
    asset = next((asset for asset in release["assets"] if asset["name"] == name), None)
    if asset is None:
        raise ValueError("Runner release has no macOS ARM64 asset")
    url = f"https://github.com/actions/runner/releases/download/v{version}/{name}"
    if asset["browser_download_url"] != url:
        raise ValueError("Runner asset does not come from actions/runner")
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", asset.get("digest") or ""):
        raise ValueError("Runner release has no SHA-256 digest")
    return asset


def download_runner(directory):
    request = urllib.request.Request(API, headers={"User-Agent": "super-release-runner-setup"})
    with urllib.request.urlopen(request, timeout=60) as response:
        asset = runner_asset(json.load(response))
    with tempfile.TemporaryDirectory(prefix="super-runner-download-") as temp:
        archive = Path(temp) / asset["name"]
        digest = hashlib.sha256()
        with urllib.request.urlopen(asset["browser_download_url"], timeout=60) as response, archive.open("wb") as output:
            while block := response.read(1024 * 1024):
                digest.update(block)
                output.write(block)
        if "sha256:" + digest.hexdigest() != asset["digest"]:
            raise ValueError("Runner archive SHA-256 verification failed")
        run(["tar", "-xzf", archive, "-C", directory])
    print(f"Installed and SHA-256 verified {asset['name']}", flush=True)


def power_service(enable):
    path = Path.home() / "Library/LaunchAgents" / f"{POWER_LABEL}.plist"
    domain = f"gui/{os.getuid()}"
    if enable:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(plistlib.dumps({
            "Label": POWER_LABEL,
            "ProgramArguments": ["/usr/bin/caffeinate", "-s"],
            "RunAtLoad": True,
            "KeepAlive": True,
        }))
        path.chmod(0o600)
        active = subprocess.run(["launchctl", "print", f"{domain}/{POWER_LABEL}"], capture_output=True)
        if active.returncode:
            run(["launchctl", "bootstrap", domain, path])
    elif path.exists():
        active = subprocess.run(["launchctl", "print", f"{domain}/{POWER_LABEL}"], capture_output=True)
        if active.returncode == 0:
            run(["launchctl", "bootout", f"{domain}/{POWER_LABEL}"])
        path.unlink()


def check_registration(directory):
    registration = directory / ".runner"
    if not registration.exists():
        return False
    # Runner.Listener writes this JSON with a UTF-8 BOM on current macOS builds.
    settings = json.loads(registration.read_text(encoding="utf-8-sig"))
    if settings.get("gitHubUrl", "").rstrip("/").lower() != f"https://github.com/{REPO}":
        raise ValueError("Existing runner directory belongs to another repository")
    return True


def check_host(root):
    process = subprocess.Popen(
        ["bash", str(root / "Scripts/check-release-host.sh")],
        stdin=subprocess.DEVNULL, start_new_session=True,
    )
    try:
        status = process.wait(timeout=60)
    except subprocess.TimeoutExpired as error:
        raise RuntimeError("Xcode did not respond within a minute. Open Xcode in Applications, finish its first-run setup, then retry.") from error
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
    if status:
        raise RuntimeError("Release host checks failed; finish Xcode/Metal setup and retry.")


def set_runner_running(directory, enabled):
    service = directory / ".service"
    if not service.exists():
        raise ValueError("Runner service is not installed")
    plist = Path(service.read_text().strip())
    label = plistlib.loads(plist.read_bytes())["Label"]
    active = subprocess.run(
        ["launchctl", "print", f"gui/{os.getuid()}/{label}"], capture_output=True
    ).returncode == 0
    # GitHub's svc.sh start uses launchctl load, which fails if already loaded.
    if active != enabled:
        run([directory / "svc.sh", "start" if enabled else "stop"], cwd=directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["setup", "status", "start", "stop", "remove", "doctor"])
    parser.add_argument("--directory", type=Path, default=DEFAULT_DIRECTORY)
    parser.add_argument("--registration-token-stdin", action="store_true", help="Read a short-lived registration/removal token from stdin, without storing a GitHub login")
    args = parser.parse_args()
    directory = args.directory.expanduser().resolve()
    if sys.platform != "darwin" or os.uname().machine != "arm64" or os.getuid() == 0:
        parser.error("Run as a normal user on an Apple silicon Mac")
    os.umask(0o077)
    os.environ["PATH"] = ":".join([
        str(Path.home() / ".local/share/super-release-tools/node/bin"),
        "/opt/homebrew/opt/python@3.13/libexec/bin", "/opt/homebrew/opt/node@24/bin",
        "/opt/homebrew/bin", "/usr/local/bin", os.environ["PATH"],
    ])
    root = Path(__file__).resolve().parents[1]
    if args.command in {"setup", "doctor"}:
        check_host(root)
        if args.command == "doctor":
            return
    if args.command == "setup":
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        directory.chmod(0o700)
        if not check_registration(directory):
            if args.registration_token_stdin:
                token = sys.stdin.readline().strip()
            else:
                if github(f"repos/{REPO}", "--jq", ".private") != "true":
                    raise ValueError("This personal runner is restricted to a private repository")
                token = github("--method", "POST", f"repos/{REPO}/actions/runners/registration-token", "--jq", ".token")
            if not token:
                raise ValueError("Missing short-lived runner registration token")
            download_runner(directory)
            name = "super-" + re.sub(r"[^A-Za-z0-9_-]", "-", socket.gethostname().split(".")[0])
            # config.sh's official token argument is short-lived; never print it.
            configured = subprocess.run([
                str(directory / "config.sh"), "--unattended", "--url", f"https://github.com/{REPO}",
                "--token", token, "--name", name, "--labels", RUNNER_LABEL, "--work", "_work",
            ], cwd=directory)
            if configured.returncode:
                raise RuntimeError("Runner registration failed; see config.sh output")
        if not (directory / ".service").exists():
            run([directory / "svc.sh", "install"], cwd=directory)
        set_runner_running(directory, True)
        power_service(True)
        run([directory / "svc.sh", "status"], cwd=directory)
    elif args.command in {"status", "start", "stop"}:
        if not check_registration(directory):
            raise ValueError("Runner is not registered; run setup first")
        if args.command == "status":
            run([directory / "svc.sh", "status"], cwd=directory)
        else:
            set_runner_running(directory, args.command == "start")
            power_service(args.command == "start")
    elif args.command == "remove":
        if not check_registration(directory):
            raise ValueError("Runner is not registered")
        token = sys.stdin.readline().strip() if args.registration_token_stdin else github(
            "--method", "POST", f"repos/{REPO}/actions/runners/remove-token", "--jq", ".token"
        )
        if not token:
            raise ValueError("Missing short-lived runner removal token")
        run([directory / "svc.sh", "uninstall"], cwd=directory)
        power_service(False)
        result = subprocess.run([str(directory / "config.sh"), "remove", "--token", token], cwd=directory)
        if result.returncode:
            raise RuntimeError("Runner removal failed; see config.sh output")
        print(f"Unregistered runner. Build caches remain in {directory}; remove them separately if unwanted.")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        # Do not include command arguments: config.sh handles a sensitive token.
        print(f"Release runner setup failed: {type(error).__name__}: " + (
            "A prerequisite command failed." if isinstance(error, subprocess.CalledProcessError) else str(error)
        ), file=sys.stderr)
        sys.exit(1)
