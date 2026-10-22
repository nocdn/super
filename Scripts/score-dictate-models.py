#!/usr/bin/env python3
"""Score cached local transcripts against cached MAI Transcribe 2 references.

No credentials or requests. Requires jiwer and whisper-normalizer.
Usage: python score-dictate-models.py ~/dictation-dataset/wispr-flow --output summary.json
"""
import argparse
import json
from pathlib import Path

import jiwer
from whisper_normalizer.english import EnglishTextNormalizer


def read_results(path):
    # Cloud retry files can contain earlier failures and later successes.
    return {r["id"]: r for r in map(json.loads, path.open()) if "error" not in r}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    transcripts = args.dataset / "transcripts"
    references = read_results(transcripts / "mai-mai-transcribe-2.jsonl")
    normalize = EnglishTextNormalizer()
    sources = {
        "Phonon 2 (Core ML)": "phonon-2-coreml.jsonl",
        "Bark 3.0 Pro (native)": "bark-3.0-pro-native.jsonl",
        "Parakeet v3": "parakeet-v3.jsonl",
        "Apple SpeechTranscriber": "apple-speechtranscriber.jsonl",
    }
    models = {name: read_results(transcripts / file) for name, file in sources.items()}
    metadata = {r["id"]: r for r in map(json.loads, (args.dataset / "metadata.jsonl").open()) if r.get("audioFile")}
    ids = sorted(set(metadata).intersection(references, *models.values()))
    refs = {i: normalize(references[i].get("text", "")) for i in ids}
    words = sum(len(text.split()) for text in refs.values())
    summary = {
        "reference": "MAI Transcribe 2 (model-generated reference, not human ground truth)",
        "normalization": "Whisper EnglishTextNormalizer; ignores casing and punctuation, standardizes numbers",
        "clips": len(ids),
        "reference_words": words,
        "empty_reference_clips": sum(not text for text in refs.values()),
        "models": {},
    }
    for name, rows in models.items():
        substitutions = deletions = insertions = 0
        clip_errors = {}
        empty_insertions = 0
        for i in ids:
            hypothesis = normalize(rows[i].get("text", rows[i].get("hyp", "")))
            if not refs[i]:
                count = len(hypothesis.split())
                insertions += count
                empty_insertions += count
                clip_errors[i] = count
            else:
                result = jiwer.process_words(refs[i], hypothesis)
                substitutions += result.substitutions
                deletions += result.deletions
                insertions += result.insertions
                clip_errors[i] = result.substitutions + result.deletions + result.insertions
        errors = substitutions + deletions + insertions
        summary["models"][name] = {
            "word_error_rate_percent": 100 * errors / words,
            "word_errors": errors,
            "substitutions": substitutions,
            "deletions": deletions,
            "insertions": insertions,
            "insertions_on_empty_references": empty_insertions,
            "errors_per_clip": clip_errors,
        }
    encoded = json.dumps(summary, indent=2)
    if args.output:
        args.output.write_text(encoded + "\n")
    print(json.dumps({**summary, "models": {name: {k: v for k, v in values.items() if k != "errors_per_clip"} for name, values in summary["models"].items()}}, indent=2))


if __name__ == "__main__":
    main()
