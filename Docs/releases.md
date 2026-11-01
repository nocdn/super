# macOS releases

Pushes to `main` build and publish Super and Snap on a registered, self-hosted
Apple silicon Mac. Other branch pushes and same-repository pull requests validate
release notes and build both apps without Apple credentials. Fork pull requests
and public repositories do not run on these personal machines. If the repository
becomes public, configure isolated runners and revisit these guards first.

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
`Validate both apps` status check required in a branch ruleset.

The release body combines new entries since the nearest published ancestor,
including changes from earlier pushes whose builds failed. Notes are supplied by
the agent doing the work; the release job does not invent an AI summary.

## Versions and publication

The workflow uses `0.0.GITHUB_RUN_NUMBER`, beginning with `0.0.1`. The same version
is embedded in both apps and their Finder extensions. Build numbers also use the
run number. Branch and PR builds can leave gaps; rerunning a failed workflow
keeps its original version. Keep the workflow file rather than replacing it with
a new workflow, which would reset GitHub's numbering.

All jobs use `[self-hosted, macOS, ARM64, super-release]`, so neither macOS nor
Linux hosted minutes are needed. Builds use Xcode **27.2** at
`/Applications/Xcode.app`, Release configuration, and a 26.0 deployment target.
The SDK change does not change the minimum supported macOS. Swift dependencies
are locked in the committed `Package.resolved`; the web UI uses `npm ci` and its
lockfile. Node 24 is installed by the pinned `setup-node` action. The shared build
action builds Super and Snap sequentially, with two compiler jobs per app.
It does not install or launch the apps.

The trusted-main release job uses the existing `release` environment, whose
branch policy admits only `main`. Apple secrets are injected only into the
signing step; GitHub's short-lived write token is used by the publishing step.
The release job necessarily has `contents: write`; branch/PR validation has only
`contents: read` and no Apple credentials. Signing re-signs nested
executables, the privileged helper, Finder extensions, and enclosing apps from
the inside out, preserving their identifiers and app permissions while removing
debugger entitlements. It verifies that debugger access is absent, then submits each
app to Apple's notarization service, requires acceptance, staples the ticket,
checks the signatures and Gatekeeper, then creates the final ZIPs. A disposable
keychain and decoded credential files are removed afterward.
The signing script also imports the pinned public Apple Developer ID
intermediates from `Scripts/certificates` into that temporary keychain. Fresh
Macs need these to recognize the exported identity; no permanent trust settings
are changed. Certificate hashes are checked before import.

Publishing follows signing on the same Mac, without intermediate artifact
uploads or a permanent GitHub token on the machine. It creates a
draft for the exact built commit, uploads both ZIPs, verifies their names, sizes,
and SHA-256 digests, and only then publishes. Published assets are not overwritten
on retries. A publication queue retains pending releases during bursts of pushes
(GitHub's queue limit is 100). An older run finishing late cannot replace the
newer version as Latest. Build products and signed ZIPs stay local until release
publication and are removed by an `always()` cleanup step. Notarization
diagnostics are printed into failed job logs before cleanup. There are no Actions
artifact/cache uploads; package sources and Node downloads are cached locally.
Existing artifacts from older hosted runs retain their original expiration.

## Set up a build Mac once

The Mac needs Apple silicon, enough free space for Xcode and build caches, and a
logged-in macOS user session. The current Xcode pin is 27.2. Install the
Apple-signed Xcode app at `/Applications/Xcode.app`
from the Mac App Store or Apple Developer Downloads, then complete its one-time
administrator setup in Terminal (or run `bash Scripts/prepare-release-xcode.sh`
from this checkout to perform these steps):

```sh
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept
sudo xcodebuild -runFirstLaunch
xcodebuild -downloadComponent MetalToolchain
```

If the initial command-line license check stalls, stop it with Control+C and
open Xcode directly from Applications. Accept the license, authorize its system
components, and select macOS (simulators for other platforms are unnecessary).
Then rerun the helper to finish Metal installation. This GUI first-run step was
needed on the Air; signature verification alone did not make CLI setup usable.

Install GitHub CLI and optionally a current Python (`brew install gh python@3.13`).
Clone this repository into a normal setup checkout, authenticate `gh` as a
repository administrator, then run:

```sh
python3 Scripts/setup-release-runner.py setup
```

The setup checks the toolchain, downloads the latest stable official macOS ARM64
Actions runner, verifies its SHA-256 digest against GitHub's release metadata,
registers it for `nocdn/super` with the `super-release` label, and installs GitHub's
official non-root `launchd` service. Automatic runner updates remain enabled.
Runner credentials and its separate `_work` checkout live under
`~/.local/share/super-actions-runner` (private to that user), outside development
checkouts. Setup is repeatable and will not replace a runner for another repo.

When administering the Air from another authenticated Mac, no long-lived GitHub
login needs to be installed on the Air. Copy the setup checkout there over SSH,
then pipe a one-hour registration token directly into the setup command:

```sh
gh api --method POST repos/nocdn/super/actions/runners/registration-token --jq .token |
  ssh air 'python3 ~/github/super/Scripts/setup-release-runner.py setup --registration-token-stdin'
```

Use a current Python explicitly if the machine's `python3` still points at old
Command Line Tools. Signing/notarization secrets remain in GitHub's existing
`release` environment and are delivered only for release jobs. Neither the
registration token nor Apple credentials belong in git.

Setup also installs `com.nocdn.super-release-power`, a user LaunchAgent running
`caffeinate -s`. It prevents idle system sleep **on AC power only**, while allowing
the screen to sleep and leaving battery sleep settings unchanged. Keep the Air
plugged in with its lid open. Low Power Mode can make builds slower. After a
reboot, log in to the runner's macOS user so its LaunchAgents start; FileVault
preboot/login is not bypassed. A Mac that is asleep or offline cannot accept
jobs; GitHub queues them and fails jobs still waiting after 24 hours.

```sh
python3 Scripts/setup-release-runner.py doctor  # Check Xcode and prerequisites
python3 Scripts/setup-release-runner.py status
python3 Scripts/setup-release-runner.py stop    # Stop runner and AC wake hold
python3 Scripts/setup-release-runner.py start
python3 Scripts/setup-release-runner.py remove  # Unregister; keep build caches
```

`remove` requires an authenticated administrator `gh` session, or a removal token
from `POST repos/nocdn/super/actions/runners/remove-token` supplied with
`--registration-token-stdin`. The runner is scoped to this private repository,
runs as an ordinary user, and should not execute unreviewed fork code. Repository
writers are trusted with access to this runner account; it is not a sandbox.
One runner executes one job at a time. Additional registered Macs can share the
same labels; each complete release runs on one available Mac and the release
queue prevents simultaneous publication. Builds never modify the setup checkout.

Caches survive jobs under the runner's `_work/_tool` directory and `~/.npm`.
Each app has one reusable Xcode DerivedData directory for the pinned toolchain,
so incremental builds can reuse compiled dependencies without creating another
cache for every release. Old checked-out products and temporary ZIPs are cleaned
by checkout and the final cleanup step. Stop the runner before manually removing
its caches to reclaim space.

After upgrading Xcode, complete its first-launch packages and install the matching
Metal Toolchain again. Update the version pin and cache paths together; `doctor`
checks the installed version, first-launch status, and actual Metal compiler.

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

Actions are pinned to verified commit SHAs and updated through Dependabot,
including the composite build action in `.github/actions/build-macos`. The
current workflow uses GitHub's documented `concurrency.queue: max`; older
actionlint versions may need that one newly documented key excluded from their
schema check while still linting everything else.

## References

- [Adding self-hosted runners](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners)
- [Running the macOS runner as a service](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/configure-the-application)
- [Runner routing, updates, and queue limits](https://docs.github.com/en/actions/reference/runners/self-hosted-runners)
- [Xcode system requirements](https://developer.apple.com/xcode/system-requirements)
- [Installing Xcode components and the Metal toolchain](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)
- [Secure use of GitHub Actions](https://docs.github.com/en/actions/reference/security/secure-use)
- [Installing Apple signing certificates on runners](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications)
- [Apple notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
- [GitHub concurrency queues](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)
- [GitHub release publication and immutable assets](https://cli.github.com/manual/gh_release_create)
