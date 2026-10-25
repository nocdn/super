# Public Apple Developer ID intermediates

These are **public CA certificates**, not signing identities or private keys.
Downloaded unchanged from [Apple PKI](https://www.apple.com/certificateauthority/)
on 2026-10-25:

| File | Source | SHA-256 |
| --- | --- | --- |
| DeveloperIDCA.cer | https://www.apple.com/certificateauthority/DeveloperIDCA.cer | `7afc9d01a62f03a2de9637936d4afe68090d2de18d03f29c88cfb0b1ba63587f` |
| DeveloperIDG2CA.cer | https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer | `f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a` |

`sign-release.py` verifies the pinned hashes and imports both into its temporary
signing keychain. The G2 certificate is byte-identical to the intermediate in the
working Mac's Developer ID signature. Importing an intermediate does not make it
a trusted root; macOS still validates the chain against its built-in Apple roots.
No trust settings or permanent user/system keychains are changed. Both public
certificates disappear with the disposable signing keychain after each job.

Apple lists G1 expiry as 2027-02-01 and G2 expiry as 2031-09-17. If Apple rotates
these intermediates, obtain replacements from Apple PKI and update the pinned
hashes together. Do not put `.p12` exports, `.p8` keys, or any private key here.
