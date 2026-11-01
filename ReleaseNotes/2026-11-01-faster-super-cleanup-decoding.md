## Super

- Speed up Super Cleanup on Macs with GPU neural accelerators: custom few-row matrix kernels let each check cover an 8-token guess instead of 4 at no extra cost.
- Draft Super Cleanup guesses from the matching place in your transcript, ignoring case and punctuation, so more of each guess is accepted.
- Keep each check within the kernels' fast range, cutting cleanup time by about 9% more, with the slowest cleanups 7% faster.
- Cleaned text is unchanged; together these cut cleanup decoding time by roughly a third.
