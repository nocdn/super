# macOS releases and updates

Super and Snap are published from the public repository
[nocdn/super-releases](https://github.com/nocdn/super-releases), built on free
GitHub-hosted Macs. This repository stays private: the public side only ever
sees one source commit at build time (no history), the release-note bullets,
and the signed apps. Nothing is built on personal Macs any more.

Each published app updates itself with [Sparkle](https://sparkle-project.org)
2.10.1, from its **own** appcast, so Snap only offers an update when Snap
changed, with Snap's notes alone, and likewise for Super.

## How a push becomes a release

1. A push to `main` here runs `.github/workflows/macos.yml` on Ubuntu: it tests
   the release tooling, validates the push's notes, then
   `Scripts/request-public-build.py` writes `builds/0.0.N.json` to the public
   repository with a write-only deploy key (`RELEASES_DEPLOY_KEY`). The request
   holds the version, the source commit, and this push's bullets grouped by
   app, committed as `github-actions[bot]`.
2. That push starts the public repository's `release.yml` (its source copy is
   `Distribution/super-releases/.github/workflows/release.yml`) on the
   `xcode-27` image. It fetches the requested commit with a read-only deploy key
   (`SOURCE_DEPLOY_KEY`) at depth 1, deletes `.git`, and runs the scripts from
   that checkout.
3. `Scripts/public-release.py plan` merges every request newer than the last
   published release (so notes of a failed build are carried forward) and
   rebuilds **only the apps with notes**. The first public release builds both.
4. `Scripts/build-release.sh` builds each app with Xcode 27.2, keeping compiler
   output in a private log file (only errors are shown on failure, since the
   logs are public). Release builds get `SUFeedURL`; local builds do not.
5. `Scripts/sign-release.py` re-signs everything inside out with Developer ID
   (Sparkle's XPC services, Autoupdate, and Updater.app included), notarizes,
   staples, and checks Gatekeeper.
6. `Scripts/public-release.py publish` signs each new ZIP with Sparkle's EdDSA
   key, adds an item to that app's appcast (keeping the last 10), copies the
   other app's appcast unchanged, refuses to publish if any file or text
   contains a value from `FORBIDDEN_STRINGS`, then creates a draft, uploads,
   verifies sizes and SHA-256 digests, and publishes.

Every release carries `snap-appcast.xml` and `super-appcast.xml`, so each app's
feed is always
`https://github.com/nocdn/super-releases/releases/latest/download/<app>-appcast.xml`.
The release page links each app's newest ZIP, which may be in an earlier
release when that app didn't change.

## Notes required before pushing

Install this checkout's hook once:

```sh
git config core.hooksPath .githooks
```

Every push needs a **new, committed** `ReleaseNotes/YYYY-MM-DD-short-description.md`
with 1–8 concise bullets grouped under the app they affect:

```md
## Snap

- Fix cropped screenshots saved from the editor.

## Super

- Keep the current app active when opening the quota popover.
```

**The sections decide what ships.** An app with bullets is rebuilt and its
users are offered an update with exactly those bullets; an app without a section
is not rebuilt and its users see nothing. Put a change under both apps only when
both apps actually change (for example shared code in `Shared/SharedUI`).
Omit unaffected sections, put Snap first, and never edit an existing note. The
hook and CI validate the notes; do not use `--no-verify` or `[skip ci]`.

## Versions

Versions are `0.0.GITHUB_RUN_NUMBER` of this repository's `macos.yml`, which
keeps counting from the earlier private releases (the last private one was
0.0.61). `CFBundleVersion` is the run number, which only grows, as Sparkle needs.
Keep the workflow file's name, or the numbering resets.

## In the apps

`Shared/SharedUI/Sources/SharedUI/AppUpdater.swift` starts Sparkle when the
bundle has an `https` `SUFeedURL` and `SUPublicEDKey`, adds **Check for
Updates…** to each menu bar menu, and adds an automatic-check switch and a
manual check to Settings → General. Checks run daily
(`SUEnableAutomaticChecks`), Sparkle asks before installing, and each update's
EdDSA signature is checked before extraction
(`SUVerifyUpdateBeforeExtraction`). As menu bar apps, both use Sparkle's gentle
reminders so a background check never steals focus. `./run.sh` builds have no
feed and say so in Settings.

## Secrets

Public repository, `release` environment (deployments from `main` only):

- `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD`: Developer ID
  Application export for team `7CAU3XFRLQ`.
- `APPLE_API_PRIVATE_KEY_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`:
  App Store Connect team key for notarization.
- `SPARKLE_PRIVATE_KEY`: the EdDSA key whose public half is `SUPublicEDKey` in
  `Super/Info.plist` and `Snap/snap/Info.plist`.
- `SOURCE_DEPLOY_KEY`: private half of the read-only deploy key on this repo.
- `FORBIDDEN_STRINGS`: one value per line that must never be published (for
  example a work email). GitHub also masks these in every log.

This repository, `release` environment: `RELEASES_DEPLOY_KEY` (private half of
the write deploy key on the public repo) and the same `FORBIDDEN_STRINGS`.

`python3 Scripts/setup-release-secrets.py` uploads the Apple and Sparkle
secrets from local files, asking for the `.p12` password with hidden input.

**Keep the Sparkle key safe.** Installed copies only accept updates signed with
it. It is in the login Keychain (account `super-snap-updates`) and in
`~/Library/Application Support/SuperReleaseSigning/sparkle-ed25519.key`. Back up
that folder (with the `.p12` and notary key) somewhere private.

## Checks

```sh
python3 -m unittest discover -s Tests -p 'test_release_*.py' -v
python3 Scripts/release_notes.py check --base origin/main --head HEAD
bash Scripts/build-release.sh super 0.0.1 1 release-output
bash Scripts/build-release.sh snap 0.0.1 1 release-output
```

Local release builds are ad-hoc signed and have no update feed unless
`UPDATE_FEED_REPO=nocdn/super-releases` is set. For normal local installation
and testing, keep using `./run.sh both`.

## References

- [Sparkle: publishing an update](https://sparkle-project.org/documentation/publishing/)
- [Sparkle: background (dockless) apps and gentle reminders](https://sparkle-project.org/documentation/gentle-reminders/)
- [GitHub-hosted runners (free for public repositories)](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)
- [Deploy keys](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys)
- [Apple notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
