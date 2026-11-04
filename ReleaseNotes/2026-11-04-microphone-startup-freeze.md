## Super
- Open the Mac microphone directly when AirPods are the default input, avoiding Bluetooth startup stalls.
- Keep microphone fallback startup off the UI thread so stopping or cancelling stays responsive.
- Cancel stale microphone-helper startup requests before retrying.
