# macOS releases and updates

Super and Snap are built, signed, and published from this repository on free
GitHub-hosted Macs. Nothing is built on personal Macs.

Each published app updates itself with [Sparkle](https://sparkle-project.org)
2.10.1, from its **own** appcast, so Snap only offers an update when Snap
changed, with Snap's notes alone, and likewise for Super.

## How a push becomes a release

Everything is in `.github/workflows/macos.yml`:

1. Every push and pull request tests the release tooling and validates the
   release notes, on Ubuntu.
2. A push to `main` then runs the release job on the `xcode-27` image, one
   release at a time. `Scripts/publish-release.py plan` collects the notes
   added since the last published release (so the notes of a failed build are
   carried forward) and rebuilds **only the apps with notes**.
3. `Scripts/build-release.sh` builds each app with Xcode 27.2, keeping compiler
   output in a file and showing only errors. Release builds get `SUFeedURL`;
   local builds do not.
4. `Scripts/sign-release.py` re-signs everything inside out with Developer ID
   (Sparkle's XPC services, Autoupdate, and Updater.app included), notarizes,
   staples, and checks Gatekeeper.
5. `Scripts/publish-release.py publish` signs each new ZIP with Sparkle's EdDSA
   key, adds an item to that app's appcast (keeping the last 10), carries the
   other app's appcast over, refuses to publish if any file or text contains a
   value from `FORBIDDEN_STRINGS`, then creates a draft, uploads, verifies sizes
   and SHA-256 digests, and publishes.

If GitHub cannot hand out a Mac ("The job was not acquired by Runner"), re-run
the failed job; it keeps its version.

Every release carries `snap-appcast.xml` and `super-appcast.xml`, so each app's
feed is always
`https://github.com/nocdn/super/releases/latest/download/<app>-appcast.xml`.
The release page links each app's newest ZIP, which may be in an earlier
release when that app didn't change.

0.0.62 and 0.0.63 were published when this repository was called
`nocdn/super-releases`, and read their feed from that address. GitHub redirects
it here, so **never create another repository named `nocdn/super-releases`**: it
would cut those copies off from updates.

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

This repository is public, so the hook also refuses commits whose author or
committer email is not a GitHub noreply address. Set yours once per checkout:

```sh
git config user.email ID+USERNAME@users.noreply.github.com
```

## Versions

Versions are `0.0.N`, where `N` is the run number of `macos.yml` plus 63
(`RUN_NUMBER_OFFSET` in `Scripts/publish-release.py`), continuing from 0.0.63.
`CFBundleVersion` is `N`, which only grows, as Sparkle needs. Keep the workflow
file's name, or the numbering resets.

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

`release` environment (deployments from `main` only; pull requests cannot read it):

- `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD`: Developer ID
  Application export for team `7CAU3XFRLQ`.
- `APPLE_API_PRIVATE_KEY_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`:
  App Store Connect team key for notarization.
- `SPARKLE_PRIVATE_KEY`: the EdDSA key whose public half is `SUPublicEDKey` in
  `Super/Info.plist` and `Snap/snap/Info.plist`.
- `FORBIDDEN_STRINGS`: one value per line that must never be published (for
  example a work email). GitHub also masks these in every log.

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
`UPDATE_FEED_REPO=nocdn/super` is set. For normal local installation
and testing, keep using `./run.sh both`.

## References

- [Sparkle: publishing an update](https://sparkle-project.org/documentation/publishing/)
- [Sparkle: background (dockless) apps and gentle reminders](https://sparkle-project.org/documentation/gentle-reminders/)
- [GitHub-hosted runners (free for public repositories)](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)
- [Apple notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
