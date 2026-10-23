"""One end-to-end run of the cleanup socket, as Super drives it.

  MODAL_KEY=wk-... MODAL_SECRET=ws-... python test_client.py
  (needs `websockets`; e.g. ~/parakeet-bench/.venv/bin/python)
"""
import asyncio
import json
import os
import time

import websockets

URL = "wss://kayetic--super-gemma-cleanup-gemmacleanup-web.us-east.modal.run/cleanup"
TRANSCRIPT = "um so yeah I think we should like move the the meeting to Thursday no wait Friday and invite Bartek too"


async def main():
    start = time.perf_counter()
    ms = lambda: round((time.perf_counter() - start) * 1000)
    headers = {"Modal-Key": os.environ["MODAL_KEY"], "Modal-Secret": os.environ["MODAL_SECRET"]}
    async with websockets.connect(URL, additional_headers=headers, open_timeout=900, max_size=2**20) as socket:
        print("ready", ms(), json.loads(await socket.recv()))
        await socket.send(json.dumps({
            "type": "context", "app": "Slack", "window": "#general", "dictionary": ["Bartek", "Super"],
            "screen": "Team standup\nAgenda: release planning", "recent": [], "field": "",
        }))
        print("context", ms(), json.loads(await socket.recv()))
        await socket.send(json.dumps({"type": "partial", "transcript": TRANSCRIPT[:50]}))
        await asyncio.sleep(0.5)
        sent = time.perf_counter()
        await socket.send(json.dumps({"type": "final", "id": "t1", "transcript": TRANSCRIPT}))
        reply = json.loads(await socket.recv())
        print("result", round((time.perf_counter() - sent) * 1000), "ms after final:", reply)
        await socket.send(json.dumps({"type": "bye"}))


asyncio.run(main())
