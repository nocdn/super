## Snap

- Fix every OCR ending in "Recognition failed" until Snap was reopened, which happened after macOS deleted its text recognition model to free up disk space. Snap now has the model rebuilt and copies the text.
- The pill says "Preparing OCR model" while that happens, about 30 seconds, instead of "Copied" before there is anything to paste.
- QR codes are copied as soon as they're found, without waiting for text recognition.

## Super

- Fix dictation cleanup going without the text on your screen until Super was reopened, after macOS deleted the text recognition model to free up disk space. Super now has the model rebuilt in the background while you carry on dictating.
