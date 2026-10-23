Dictate uses cuelume's Default theme at normal emphasis, from
https://github.com/danielwh2/cuelume/tree/2a1ba4fc1b67e8371c9f37e37a51e61353166335.
See `cuelume-LICENSE.txt` for the MIT license.

- `cuelume-ready.wav` is the upstream `claude-code/sounds/default/ready.wav`.
- `cuelume-success.wav` is rendered with upstream's `scripts/sound.mjs`.

To reproduce the success cue in a checkout of that revision, run `npm ci` and
`npm run build`, then:

```sh
node --input-type=module -e 'import {stereo, wav} from "./scripts/sound.mjs"; wav("cuelume-success.wav", [stereo("default", "success")], 0);'
```
