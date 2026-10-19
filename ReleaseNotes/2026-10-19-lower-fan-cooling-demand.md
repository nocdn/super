## Super

- Fix lower fan speed failing when macOS already requests more cooling than its minimum target; retain the higher per-fan cooling demand instead.
- Avoid rejecting a mode switch because the fans are still coasting down from maximum speed.
