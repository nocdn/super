#!/usr/bin/env python3
"""Sign and notarize CI-built apps using a disposable runner keychain."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shlex
import signal
import subprocess
import tempfile
import zipfile

TEAM_ID = "7CAU3XFRLQ"  # Must match SuperPrivilegedXPC.teamID.
APPS = {"Super": "Super.app", "Snap": "Snap Snap.app"}
MACHO_MAGIC = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
DEBUG_ENTITLEMENTS = {"com.apple.security.get-task-allow", "get-task-allow"}
INTERMEDIATE_CERTIFICATES = {
    "DeveloperIDCA.cer": "7afc9d01a62f03a2de9637936d4afe68090d2de18d03f29c88cfb0b1ba63587f",
    "DeveloperIDG2CA.cer": "f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a",
}


def terminate(signum, _frame):
    # Cancellation must unwind the credential/keychain finally block on a
    # persistent Mac too. SIGINT already raises KeyboardInterrupt in Python.
    raise SystemExit(128 + signum)


def run(args, *, sensitive=False):
    result = subprocess.run([str(arg) for arg in args], capture_output=True, text=True)
    if result.returncode:
        # Never include credential-bearing command arguments in exceptions.
        detail = "" if sensitive else f"\n{result.stdout}{result.stderr}"
        raise RuntimeError(f"{Path(args[0]).name} failed with exit {result.returncode}{detail}")
    return result.stdout


def install_intermediates(keychain, directory=None):
    # Fresh self-hosted Macs may not have the Developer ID intermediates cached.
    # Import public Apple certificates only; the system's trusted roots and
    # normal certificate validation still decide trust. Never add trust overrides.
    directory = directory or Path(__file__).resolve().parent / "certificates"
    certificates = []
    for name, expected in INTERMEDIATE_CERTIFICATES.items():
        certificate = directory / name
        if hashlib.sha256(certificate.read_bytes()).hexdigest() != expected:
            raise RuntimeError(f"Apple intermediate certificate SHA-256 mismatch: {name}")
        certificates.append(certificate)
    for certificate in certificates:
        run(["security", "import", certificate, "-k", keychain])


def signing_targets(app):
    binaries, bundles = [], []
    for path in app.rglob("*"):
        if path.is_symlink():
            continue
        if path.is_file():
            with path.open("rb") as file:
                if file.read(4) in MACHO_MAGIC:
                    binaries.append(path)
        elif path.suffix in {".app", ".appex", ".framework", ".xpc"}:
            bundles.append(path)
    # Executables first, then their enclosing containers, inside out. Resource
    # .bundles contain no executable and are sealed by the enclosing app.
    return sorted(binaries, key=lambda p: (-len(p.parts), str(p))) + sorted(
        bundles, key=lambda p: (-len(p.parts), str(p))
    ) + [app]


def read_entitlements(target):
    data = run(["codesign", "--display", "--entitlements", "-", "--xml", target])
    return plistlib.loads(data.encode()) if data.strip() else {}


def distribution_entitlements(entitlements):
    # Xcode can inject debugger access even into ad-hoc Release builds.
    return {key: value for key, value in entitlements.items() if key not in DEBUG_ENTITLEMENTS}


def sign_app(app, identity, keychain):
    with tempfile.TemporaryDirectory(prefix="release-entitlements-") as temp:
        entitlement_file = Path(temp) / "distribution.plist"
        for target in signing_targets(app):
            entitlements = distribution_entitlements(read_entitlements(target))
            args = [
                "codesign", "--force", "--options", "runtime", "--timestamp",
                "--sign", identity, "--keychain", keychain,
                "--preserve-metadata=identifier",
            ]
            if entitlements:
                entitlement_file.write_bytes(plistlib.dumps(entitlements))
                args += ["--entitlements", entitlement_file]
            run([*args, target])
            if DEBUG_ENTITLEMENTS.intersection(read_entitlements(target)):
                raise RuntimeError(f"{target.name}: debugger entitlements remain in distribution code")
    run(["codesign", "--verify", "--deep", "--strict", app])
    details = subprocess.run(
        ["codesign", "--display", "--verbose=4", str(app)], capture_output=True, text=True, check=True
    ).stderr
    if f"TeamIdentifier={TEAM_ID}" not in details or "Authority=Developer ID Application:" not in details:
        raise RuntimeError(f"{app.name}: unexpected distribution signing identity")
    if "runtime" not in details:
        raise RuntimeError(f"{app.name}: hardened runtime is missing")


def validate_archive(path, bundle_name):
    with zipfile.ZipFile(path) as archive:
        for name in archive.namelist():
            parts = Path(name).parts
            if not parts or Path(name).is_absolute() or ".." in parts:
                raise ValueError(f"Unsafe archive path in {path.name}")
            if parts[0] not in {bundle_name, "__MACOSX"}:
                raise ValueError(f"Unexpected content in {path.name}: {parts[0]}")


def notarize(app, archive, key, key_id, issuer_id, diagnostics):
    run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive])
    auth = ["--key", key, "--key-id", key_id, "--issuer", issuer_id]
    response = json.loads(run([
        "xcrun", "notarytool", "submit", archive, *auth,
        "--wait", "--timeout", "20m", "--output-format", "json",
    ]))
    diagnostics.mkdir(parents=True, exist_ok=True)
    (diagnostics / f"{app.stem}-notarization.json").write_text(json.dumps(response, indent=2) + "\n")
    if response.get("status") != "Accepted":
        if response.get("id"):
            log = run(["xcrun", "notarytool", "log", response["id"], *auth])
            (diagnostics / f"{app.stem}-notarization-log.json").write_text(log)
        raise RuntimeError(f"{app.name}: notarization was not accepted; see diagnostics")
    run(["xcrun", "stapler", "staple", "-q", app])
    run(["xcrun", "stapler", "validate", "-q", app])
    run(["codesign", "--verify", "--deep", "--strict", app])
    run(["spctl", "--assess", "--type", "execute", app])
    # The downloadable archive must contain the stapled app, not the input.
    archive.unlink()
    run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive])


def main():
    signal.signal(signal.SIGTERM, terminate)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input-dir", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--apps", nargs="+", choices=sorted(APPS), default=sorted(APPS),
                        help="Apps built for this release; an unchanged app is not rebuilt")
    args = parser.parse_args()
    if not re.fullmatch(r"0\.0\.[1-9][0-9]*", args.version):
        parser.error("Expected an automatically generated 0.0.N version")
    required = [
        "MACOS_CERTIFICATE_P12", "MACOS_CERTIFICATE_PASSWORD",
        "APPLE_API_PRIVATE_KEY_BASE64", "APPLE_API_KEY_ID", "APPLE_API_ISSUER_ID",
    ]
    missing = [name for name in required if not os.environ.get(name)]
    if missing:
        raise SystemExit("Configure these secrets in the release environment first: " + ", ".join(missing))
    os.umask(0o077)
    args.output_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="super-release-", dir=os.environ.get("RUNNER_TEMP")) as temp:
        staging = Path(temp)
        certificate, key, keychain = (staging / name for name in ("identity.p12", "AuthKey.p8", "signing.keychain-db"))
        certificate.write_bytes(base64.b64decode(os.environ["MACOS_CERTIFICATE_P12"], validate=True))
        key.write_bytes(base64.b64decode(os.environ["APPLE_API_PRIVATE_KEY_BASE64"], validate=True))
        password = secrets.token_hex(32)
        old_keychains = shlex.split(run(["security", "list-keychains", "-d", "user"]))
        try:
            run(["security", "create-keychain", "-p", password, keychain], sensitive=True)
            run(["security", "set-keychain-settings", "-lut", "14400", keychain], sensitive=True)
            run(["security", "unlock-keychain", "-p", password, keychain], sensitive=True)
            install_intermediates(keychain)
            run([
                "security", "import", certificate, "-k", keychain,
                "-P", os.environ["MACOS_CERTIFICATE_PASSWORD"], "-T", "/usr/bin/codesign", "-T", "/usr/bin/security",
            ], sensitive=True)
            run(["security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", password, keychain], sensitive=True)
            run(["security", "list-keychains", "-d", "user", "-s", keychain, *old_keychains], sensitive=True)
            identities = run(["security", "find-identity", "-v", "-p", "codesigning", keychain], sensitive=True)
            matches = re.findall(r'([0-9A-F]{40}) "Developer ID Application: [^\n]+\(' + TEAM_ID + r'\)"', identities)
            if len(matches) != 1:
                # Certificate names/hashes and trust errors are public metadata,
                # not private key material or password-bearing arguments.
                diagnostic = run(["security", "find-identity", "-p", "codesigning", keychain], sensitive=True)
                raise RuntimeError("The export must contain exactly one valid Developer ID Application identity for the app's team. Certificate trust diagnostics:\n" + diagnostic)
            for asset, bundle in APPS.items():
                if asset not in args.apps:
                    continue
                name = f"{asset}-{args.version}-macOS-arm64.zip"
                source = args.input_dir / name
                validate_archive(source, bundle)
                work = staging / asset
                work.mkdir()
                run(["ditto", "-x", "-k", source, work])
                app = work / bundle
                sign_app(app, matches[0], keychain)
                notarize(
                    app, args.output_dir / name, key, os.environ["APPLE_API_KEY_ID"],
                    os.environ["APPLE_API_ISSUER_ID"], args.output_dir / "diagnostics",
                )
                print(f"Signed, notarized, stapled, and verified {name}", flush=True)
        finally:
            subprocess.run(["security", "list-keychains", "-d", "user", "-s", *old_keychains], capture_output=True)
            subprocess.run(["security", "delete-keychain", str(keychain)], capture_output=True)


if __name__ == "__main__":
    main()
