#!/usr/bin/env python3
"""Store local Apple exports and the Sparkle key as encrypted release-environment secrets."""

import argparse
import base64
import getpass
import json
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--certificate", type=Path, required=True, help="Developer ID Application .p12 export")
    parser.add_argument("--notary-key", type=Path, required=True, help="App Store Connect team API .p8 key")
    parser.add_argument("--key-id", required=True)
    parser.add_argument("--issuer-id", required=True)
    parser.add_argument("--sparkle-key", type=Path, required=True,
                        help="Sparkle EdDSA private key exported with generate_keys -x")
    parser.add_argument("--repo", default="nocdn/super-releases")
    args = parser.parse_args()
    certificate = args.certificate.expanduser().read_bytes()
    private_key = args.notary_key.expanduser().read_bytes()
    if b"PRIVATE KEY" not in private_key:
        parser.error("The notarization key is not a PEM private key")
    sparkle_key = args.sparkle_key.expanduser().read_text().strip()
    if len(base64.b64decode(sparkle_key, validate=True)) not in {32, 64, 96}:
        parser.error("The Sparkle key is not an exported EdDSA private key")
    password = getpass.getpass("Password protecting the .p12 export (hidden): ")
    if not password:
        parser.error("Use a password-protected certificate export")
    # This environment is restricted to main; no approval is needed for each
    # routine release, and pull-request jobs cannot access these secrets.
    endpoint = f"repos/{args.repo}/environments/release"
    current = subprocess.run(["gh", "api", endpoint], capture_output=True, text=True)
    if current.returncode:
        if "HTTP 404" not in current.stderr:
            raise SystemExit(current.stderr)
        subprocess.run([
            "gh", "api", "--method", "PUT", endpoint, "--input", "-",
        ], input=json.dumps({"deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True}}), text=True, check=True, stdout=subprocess.DEVNULL)
    else:
        policy = json.loads(current.stdout).get("deployment_branch_policy") or {}
        if not policy.get("custom_branch_policies"):
            raise SystemExit("The existing release environment has a different branch policy; review it before adding secrets")
    policies = json.loads(subprocess.check_output([
        "gh", "api", f"repos/{args.repo}/environments/release/deployment-branch-policies",
    ], text=True))["branch_policies"]
    if not any(item["name"] == "main" and item.get("type", "branch") == "branch" for item in policies):
        subprocess.run([
            "gh", "api", "--method", "POST", f"repos/{args.repo}/environments/release/deployment-branch-policies",
            "--input", "-",
        ], input=json.dumps({"name": "main", "type": "branch"}), text=True, check=True, stdout=subprocess.DEVNULL)
    values = {
        "MACOS_CERTIFICATE_P12": base64.b64encode(certificate).decode(),
        "MACOS_CERTIFICATE_PASSWORD": password,
        "APPLE_API_PRIVATE_KEY_BASE64": base64.b64encode(private_key).decode(),
        "APPLE_API_KEY_ID": args.key_id,
        "APPLE_API_ISSUER_ID": args.issuer_id,
        "SPARKLE_PRIVATE_KEY": sparkle_key,
    }
    for name, value in values.items():
        subprocess.run([
            "gh", "secret", "set", name, "--repo", args.repo, "--env", "release",
        ], input=value, text=True, check=True)
        print(f"Configured {name}")
    print("Release signing is configured. Private key values were not printed or added to Git.")


if __name__ == "__main__":
    main()
