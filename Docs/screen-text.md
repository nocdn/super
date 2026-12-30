# Reading text on the screen

Snap's text selection and Super's screen text use the same reader: the `ScreenText` module in `Shared/SharedUI`. It runs [PP-OCRv6 medium](https://huggingface.co/PaddlePaddle/PP-OCRv6_medium_rec_safetensors) (PaddlePaddle, June 2026, Apache 2.0) on the GPU with our own Metal kernels, and only needs Apple's Vision for scripts the model doesn't know. Everything stays on the Mac.

## Why not only Vision

| Wrong characters | Vision | ScreenText |
| --- | --- | --- |
| 48 generated snippets: code, addresses and hashes, English, Polish, interface | 1.81% | 0.16% |
| 15 real web pages, Retina | 0.74% | 0.45% |
| 15 real web pages, standard resolution | 1.00% | 0.47% |

macOS also deletes Vision's compiled models when the disk runs low. A running app then can't read anything, and rebuilding them takes about half a minute. This model ships in the app, whole, and loads in under 0.1 s.

## How it works

`TextRecognizer` is what the apps call.

1. **Find.** The detector marks where text is. Up to 1.5 megapixels it works at full size. Larger Retina pictures are shrunk for it, at most to one pixel per point, which finds the same lines.
2. **Cut out.** `ScreenTextLayout` turns the marks into lines, level or at an angle. A line is as tall as most of its letters are, so a superscript doesn't squeeze the rest.
3. **Read.** All lines go through the reader side by side in one wide strip, each at its own width. No line is padded to the length of another, or sees its neighbour. Lines it's less than 90% sure of get a second look at 1.35 times the width, which fixes tightly packed letters.
4. **Order.** Columns are read one after another, and tables row by row.

The model knows most languages in Latin letters, Chinese and Japanese. It leaves out letters it doesn't know, such as Cyrillic, Korean or many Vietnamese ones. That shows as ink with no letter for it, and `ScreenTextPage.doubt` says how much of the text is like that. Vision then reads the doubtful part again, and replaces only doubtful lines, with ones that have letters the model lacks. When most of a picture is doubtful, Vision reads all of it, however long its model takes to prepare. For the odd word, it gets one second.

If the GPU fails, Vision reads the picture. If Vision fails too, `TextRecognitionHelper` starts a second, headless copy of the app, because only a new process can rebuild Vision's models. Snap's Fast mode is Vision's fast mode.

## The model file

`Resources/ScreenText.model` (51 MB) is built from the official weights by `Scripts/build-screen-text-model.py`, which explains the format. It removes channels that training left at zero, folds each batch normalisation and each group of parallel kernels into one convolution, and stores half floats. Over 1,882 lines (70,199 characters), one line differed from the original network's reading, by one character. 8-bit weights would save 20 MB, but changed 3.6% of the lines slightly, so they aren't used.

The GPU reads the file as it's mapped into memory. It unloads two minutes after the last picture. A whole display takes up to 0.6 GB of working memory, given back straight away.

## Speed

Once loaded, from picture to text, with Vision's accurate mode for comparison:

| | M5 Pro | Vision, M5 Pro | M1 | Vision, M1 |
| --- | --- | --- | --- | --- |
| Snippet, 1,094 x 266 | 20 ms | 50 ms | 0.2 s | 0.07 s |
| Web page, 2,560 x 1,720 | 130 ms | 155 ms | 1.1 to 1.3 s | 0.23 s |
| Whole display of code, 3,024 x 1,964 | 160 ms | 185 ms | 1.5 s | 0.28 s |

Nearly all of it is matrix multiplication, at about 70% of what the GPU can do. The M5's neural accelerators make the difference: older Macs read the same text, but take longer than Vision does. A doubtful part adds Vision's own time. The first read after an app update takes 1 to 2 s more, as macOS compiles the kernels once. Snap prepares the model when a selection starts, and Super when it launches and at key-down.

## Changing it

`Scripts/test-screen-text.sh` tests the real model, the layout and every fallback. Vision is a fake there. To measure accuracy, compare readings of the same pictures before and after, line by line.
