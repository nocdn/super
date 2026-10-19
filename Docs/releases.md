# macOS releases

Pushes to `main` build and publish Super and Snap. Other branch pushes and pull
requests validate release notes and build both apps without Apple credentials.
The repository stays private until its owner changes its visibility.

Downloads are `Super-VERSION-macOS-arm64.zip` and
`Snap-VERSION-macOS-arm64.zip`. Each contains one `.app` to unzip and drag into
Applications. These builds require **macOS 26+ and Apple silicon**. Node, Xcode,
and a separate installer are not needed to run the apps. AI credentials, optional
models, and macOS feature permissions are configured in the apps after launch.

## Notes required before pushing

Install this checkout's hook once:

```sh
git config core.hooksPath .githooks
```

Every push containing changes needs a **new, committed** file named
`ReleaseNotes/YYYY-MM-DD-short-description.md`. Write 1–8 concise bullets total,
grouped under the app they affect, for example:

```md
## Snap

- Fix cropped screenshots saved from the editor.

## Super

- Keep the current app active when opening the quota popover.
```

Omit unaffected app sections from the note file. Include changes affecting both
apps under both headings, with Snap first. Published releases begin with
`Download Snap · Super`, followed by the macOS requirements and installation
instructions, then `### Changelog:` with `#### Snap` and `#### Super` sections.
An unaffected app gets a short “No changes in this release” message. The original
unsectioned entries remain readable without rewriting history.

Existing entries are append-only. Uncommitted notes, editing an old entry, or
reusing an entry from the previous push do not pass. Dependency-update PRs also
need a note before merging. The hook validates the commits being pushed, and
GitHub runs the same validator before any build or release. Do not use
`--no-verify` or `[skip ci]`.

Git hooks are local and can be bypassed; GitHub cannot reject an already accepted
direct push with an Actions check. The server-side check therefore blocks
publication independently. If PR-only merges are adopted later, make the
`Release notes` status check required in a branch ruleset.

The release body combines new entries since the nearest published ancestor,
including changes from earlier pushes whose builds failed. Notes are supplied by
the agent doing the work; the release job does not invent an AI summary.

## Versions and publication

The workflow uses `0.0.GITHUB_RUN_NUMBER`, beginning with `0.0.1`. The same version
is embedded in both apps and their Finder extensions. Build numbers also use the
run number. Branch and PR builds can leave gaps; rerunning a failed workflow
keeps its original version. Keep the workflow file rather than replacing it with
a new workflow, which would reset GitHub's numbering.

Builds use the `macos-26` Apple silicon runner, Xcode 26.6, Release configuration,
and a 26.0 deployment target. Swift dependencies are locked in the committed
`Package.resolved`; the web UI uses `npm ci` and its lockfile. Build jobs have no
Apple secrets and do not install or launch the apps.

Signing runs separately using the `release` environment. It re-signs nested
executables, the privileged helper, Finder extensions, and enclosing apps from
the inside out, preserving their identifiers and app permissions while removing
debugger entitlements. It verifies that debugger access is absent, then submits each
app to Apple's notarization service, requires acceptance, staples the ticket,
checks the signatures and Gatekeeper, then creates the final ZIPs. A disposable
keychain and decoded credential files are removed afterward.

Publishing has its own job and the only `contents: write` token. It creates a
draft for the exact built commit, uploads both ZIPs, verifies their names, sizes,
and SHA-256 digests, and only then publishes. Published assets are not overwritten
on retries. A publication queue retains pending releases during bursts of pushes
(GitHub's queue limit is 100). An older run finishing late cannot replace the
newer version as Latest. CI artifacts expire after seven days; release assets do
not use that expiration. Public repositories additionally get build-provenance
attestations, verifiable with `gh attestation verify FILE --repo nocdn/super`.

## One-time Apple signing setup

The signing identity must be **Developer ID Application** for team `7CAU3XFRLQ`,
which Super's privileged helper also requires. Export that identity, including
its private key, as a password-protected `.p12` from Keychain Access. Keep the
export outside this repository. An Apple Development certificate is not a
distribution identity.

For notarization, use an App Store Connect **team API key** with access to
notarization. Download its `.p8` private key once and record its key ID and issuer
ID. Do not revoke a key used by other projects. A fresh key or an export password
may require an owner action in Apple's UI; no credential contents should be
posted in chat or committed.

Upload the local exports with this command. It asks for the export password on
the terminal with input hidden, and passes secret values to `gh` over stdin:

```sh
python3 Scripts/setup-release-secrets.py \
  --certificate /private/path/DeveloperID.p12 \
  --notary-key /private/path/AuthKey_KEYID.p8 \
  --key-id KEYID \
  --issuer-id ISSUER_UUID
```

It configures the GitHub `release` environment for `main` and stores these
encrypted environment secrets:

- `MACOS_CERTIFICATE_P12`: base64-encoded certificate and private key export.
- `MACOS_CERTIFICATE_PASSWORD`: the export's password.
- `APPLE_API_PRIVATE_KEY_BASE64`: base64-encoded notarization private key.
- `APPLE_API_KEY_ID` and `APPLE_API_ISSUER_ID`: notarization account identifiers.

There is no unsigned fallback for published releases. Missing credentials,
failed signing, or rejected notarization fail the job. After adding credentials,
rerun the failed workflow in Actions to publish its original version.

## Checks

```sh
python3 -m unittest discover -s Tests -p 'test_release_*.py' -v
python3 Scripts/release_notes.py check --base origin/main --head HEAD
bash Scripts/build-release.sh super 0.0.1 1 release-output
bash Scripts/build-release.sh snap 0.0.1 1 release-output
```

Local release builds create ad-hoc-signed validation ZIPs; these are not the
signed/notarized public downloads. For normal local installation and testing,
continue to use `./run.sh both` with the stable development signing identity.

Actions are pinned to verified commit SHAs and updated through Dependabot. The
current workflow uses GitHub's documented `concurrency.queue: max`; older
actionlint versions may need that one newly documented key excluded from their
schema check while still linting everything else.

## References

- [GitHub-hosted macOS runners](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)
- [macOS 26 runner image and Xcode versions](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md)
- [Secure use of GitHub Actions](https://docs.github.com/en/actions/reference/security/secure-use)
- [Installing Apple signing certificates on runners](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications)
- [Apple notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
- [GitHub concurrency queues](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)
- [GitHub release publication and immutable assets](https://cli.github.com/manual/gh_release_create)
