"""Latency sweep for the Gemma 4 cleanup on Modal GPUs, on real saved dictations.

  modal run bench.py                       # default sweep
  modal run bench.py --configs rtx:none,rtx:mtp2

Samples come from Super's saved dictations on this Mac and are sent only to
this Modal workspace; results land in results/ (git-ignored).
"""
import json
import time
from pathlib import Path

import modal

from gemma_cleanup import PromptBuilder, clean_output, image, make_llm, max_tokens_for

app = modal.App("gemma-cleanup-bench")
bench_image = image.add_local_python_source("gemma_cleanup")

DATA = Path.home() / "Library/Application Support/bartoszbak.org.Super/super-cleanup-data/dictations.jsonl"


def run(spec, samples):
    from vllm import SamplingParams
    from vllm.inputs import TokensPrompt

    start = time.perf_counter()
    llm = make_llm(spec)
    load_s = time.perf_counter() - start
    builder = PromptBuilder(llm.get_tokenizer())

    def generate(ids, max_tokens):
        t = time.perf_counter()
        out = llm.generate(
            [TokensPrompt(prompt_token_ids=ids)],
            SamplingParams(temperature=0, max_tokens=max_tokens),
            use_tqdm=False,
        )[0].outputs[0]
        return out, (time.perf_counter() - t) * 1000

    first = samples[0]
    prefix, suffix = builder.parts(first["context"])
    for _ in range(2):
        generate(builder.ids(prefix + first["transcript"] + suffix), 64)

    rows = []
    for sample in samples:
        transcript = sample["transcript"]
        prefix, suffix = builder.parts(sample["context"])
        full = builder.ids(prefix + transcript + suffix)
        limit = max_tokens_for(transcript)

        llm.reset_prefix_cache()
        out, cold_ms = generate(full, limit)

        llm.reset_prefix_cache()
        _, prefix_ms = generate(builder.ids(prefix), 1)
        words = transcript.split()
        _, partial_ms = generate(builder.ids(prefix + " ".join(words[: int(len(words) * 0.8)])), 1)
        warm, final_ms = generate(full, limit)

        rows.append({
            "prompt_tokens": len(full),
            "prefix_tokens": len(builder.ids(prefix)),
            "output_tokens": len(warm.token_ids),
            "no_cache_ms": round(cold_ms),
            "prefix_prefill_ms": round(prefix_ms),
            "partial_prefill_ms": round(partial_ms),
            "final_ms": round(final_ms),
            "decode_tok_s": round(len(warm.token_ids) / max(final_ms / 1000, 1e-6), 1),
            "raw": transcript,
            "gemma": clean_output(warm.text),
            "super_cleanup": sample.get("reference"),
            "same_text_both_runs": out.text == warm.text,
        })

    spec_metrics = {}
    try:
        for metric in llm.get_metrics():
            if "spec_decode" in metric.name and hasattr(metric, "value"):
                spec_metrics[metric.name] = metric.value
    except Exception as error:  # metrics are best-effort
        spec_metrics["error"] = repr(error)
    return {"spec": spec, "load_s": round(load_s, 1), "rows": rows, "spec_metrics": spec_metrics}


common = dict(image=bench_image, cpu=4, memory=32768, timeout=3600)


@app.function(gpu="L40S", **common)
def bench_l40s(spec, samples):
    return run(spec, samples)


@app.function(gpu="RTX-PRO-6000", **common)
def bench_rtx(spec, samples):
    return run(spec, samples)


GPUS = {"l40s": bench_l40s, "rtx": bench_rtx}


def load_samples(count=8):
    records = [json.loads(line) for line in DATA.open()]
    dictations = [r for r in records if r.get("event") == "dictation" and len((r.get("raw") or "").split()) >= 8]
    # A spread of lengths from the most recent dictations.
    recent = sorted(dictations[-60:], key=lambda r: len(r["raw"]))
    picks = [recent[round(i * (len(recent) - 1) / (count - 1))] for i in range(count)]
    return [{
        "transcript": r["raw"].strip(),
        "reference": r.get("cleaned") if r.get("cleanupModel") not in (None, "none") else None,
        "context": {
            "app": r.get("app"), "window": r.get("windowTitle"), "dictionary": r.get("dictionary") or [],
            "screen": r.get("screen"), "recent": r.get("recent") or [], "field": r.get("field"),
        },
    } for r in picks]


@app.local_entrypoint()
def main(configs: str = "rtx:none,rtx:mtp2,rtx:mtp4,rtx:ngram5,l40s:mtp2,l40s:mtp4"):
    samples = load_samples()
    jobs = [(gpu, spec) for gpu, spec in (c.split(":") for c in configs.split(","))]
    calls = [(gpu, spec, GPUS[gpu].spawn(None if spec == "none" else spec, samples)) for gpu, spec in jobs]
    out_dir = Path(__file__).parent / "results"
    out_dir.mkdir(exist_ok=True)
    for gpu, spec, call in calls:
        try:
            result = call.get()
        except Exception as error:
            print(f"{gpu}:{spec} FAILED {error!r}")
            continue
        (out_dir / f"{gpu}-{spec}.json").write_text(json.dumps(result, indent=1))
        rows = result["rows"]
        med = lambda key: sorted(r[key] for r in rows)[len(rows) // 2]
        print(
            f"{gpu}:{spec} load={result['load_s']}s final_med={med('final_ms')}ms "
            f"no_cache_med={med('no_cache_ms')}ms prefix_med={med('prefix_prefill_ms')}ms "
            f"tok/s_med={med('decode_tok_s')} spec={result['spec_metrics']}"
        )
