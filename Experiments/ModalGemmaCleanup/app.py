"""Scale-to-zero Gemma 4 26B-A4B cleanup worker for Super Dictate.

  modal deploy app.py

See gemma_cleanup.py for the WebSocket protocol. The engine is loaded and
warmed inside a GPU memory snapshot, so a cold start restores it instead of
loading and compiling. Prime the snapshots after each deploy with a few
`/ready` requests spaced >10 s apart (Modal makes one per worker type).
"""
import asyncio
import json
import threading
import time

import modal

from gemma_cleanup import PromptBuilder, clean_output, image, make_llm, max_tokens_for

GPU = "RTX-PRO-6000"
SPECULATIVE = "mtp4"

app = modal.App("super-gemma-cleanup")

# Super pings every 10 s, so a socket silent for this long is gone even if
# its close never arrived; closing it lets the GPU scale down.
IDLE_SECONDS = 30
# After a result, a socket is only kept briefly for a second final (speech
# resumed in Super's release grace).
AFTER_RESULT_SECONDS = 5


@app.cls(
    image=image.add_local_python_source("gemma_cleanup"),
    gpu=GPU,
    cpu=4,
    memory=16384,
    min_containers=0,
    scaledown_window=2,
    timeout=900,
    enable_memory_snapshot=True,
    experimental_options={"enable_gpu_snapshot": True},
)
# Overlapping dictations share the worker instead of starting another GPU.
@modal.concurrent(max_inputs=8)
class GemmaCleanup:
    @modal.enter(snap=True)
    def load(self):
        import torch
        from vllm import SamplingParams

        start = time.perf_counter()
        self.llm = make_llm(SPECULATIVE)
        # The CUDA stream is per thread and vLLM's int4 kernels only run on
        # the one they were warmed up on, so requests from the socket's
        # worker threads must use this thread's stream.
        self.stream = torch.cuda.current_stream()
        self.load_s = time.perf_counter() - start
        self.builder = PromptBuilder(self.llm.get_tokenizer())
        self.lock = threading.Lock()
        # Real requests before the snapshot, so a restore serves at full speed.
        prefix, suffix = self.builder.parts({"app": "Notes", "dictionary": ["Super"]})
        for _ in range(2):
            self.generate(prefix + "um so this is like a quick test of the the cleanup" + suffix,
                          SamplingParams(temperature=0, max_tokens=32))
        self.llm.reset_prefix_cache()
        print(f"Gemma cleanup ready on {GPU}; load={self.load_s:.1f}s spec={SPECULATIVE}", flush=True)

    def generate(self, text, params):
        import torch
        from vllm.inputs import TokensPrompt

        ids = self.builder.ids(text)
        with self.lock, torch.cuda.stream(self.stream):
            start = time.perf_counter()
            output = self.llm.generate([TokensPrompt(prompt_token_ids=ids)], params, use_tqdm=False)[0]
            elapsed_ms = round((time.perf_counter() - start) * 1000)
        return output, len(ids), elapsed_ms

    # Modal rejects requests without a proxy-auth token (Modal-Key and
    # Modal-Secret headers) before routing them, so a stranger with the URL
    # cannot wake a GPU.
    @modal.asgi_app(requires_proxy_auth=True)
    def web(self):
        from fastapi import FastAPI, WebSocket, WebSocketDisconnect
        from vllm import SamplingParams

        web = FastAPI()
        prefill = SamplingParams(temperature=0, max_tokens=1)

        @web.get("/ready")
        def ready():
            return {"ready": True, "gpu": GPU, "speculative": SPECULATIVE, "load_s": round(self.load_s, 1)}

        @web.websocket("/cleanup")
        async def cleanup(socket: WebSocket):
            await socket.accept()
            await socket.send_json({"type": "ready", "device": GPU})
            parts = None
            # Only the newest partial is worth prefilling.
            pending_partial = {"text": None}
            prefill_task = None
            idle = IDLE_SECONDS

            async def prefill_partials():
                while pending_partial["text"] is not None:
                    text, pending_partial["text"] = pending_partial["text"], None
                    await asyncio.to_thread(self.generate, parts[0] + text, prefill)

            try:
                while True:
                    message = json.loads(await asyncio.wait_for(socket.receive_text(), idle))
                    kind = message.get("type")
                    if kind == "bye":
                        break
                    if kind == "ping":
                        continue
                    if kind == "context":
                        parts = self.builder.parts(message)
                        _, tokens, ms = await asyncio.to_thread(self.generate, parts[0], prefill)
                        await socket.send_json({"type": "context_ok", "prefix_tokens": tokens, "prefill_ms": ms})
                    elif kind == "partial" and parts:
                        pending_partial["text"] = message.get("transcript") or ""
                        if prefill_task is None or prefill_task.done():
                            prefill_task = asyncio.create_task(prefill_partials())
                    elif kind == "final" and parts:
                        pending_partial["text"] = None
                        transcript = (message.get("transcript") or "").strip()
                        params = SamplingParams(temperature=0, max_tokens=max_tokens_for(transcript))
                        start = time.perf_counter()
                        output, tokens, _ = await asyncio.to_thread(
                            self.generate, parts[0] + transcript + parts[1], params
                        )
                        await socket.send_json({
                            "type": "result",
                            "id": message.get("id"),
                            "text": clean_output(output.outputs[0].text),
                            "server_ms": round((time.perf_counter() - start) * 1000),
                            "prompt_tokens": tokens,
                            "cached_tokens": getattr(output, "num_cached_tokens", None),
                            "completion_tokens": len(output.outputs[0].token_ids),
                        })
                        idle = AFTER_RESULT_SECONDS
                    elif kind == "final":
                        await socket.send_json({"type": "error", "id": message.get("id"), "message": "no context"})
            except (WebSocketDisconnect, asyncio.TimeoutError):
                pass
            except Exception as error:
                print(f"cleanup socket failed: {error!r}", flush=True)
                try:
                    await socket.send_json({"type": "error", "message": repr(error)[:300]})
                    await socket.close()
                except Exception:
                    pass
            finally:
                if prefill_task:
                    prefill_task.cancel()
                try:
                    await socket.close()
                except Exception:
                    pass

        return web
