"""Paired local-file and 1x release checks for Granite keyword biasing.

Run with the managed Granite Python. All paths are explicit and all audio,
dictionary terms, transcripts, and automatic references stay on this Mac.
Reference agreement is not a human-ground-truth accuracy measurement.
"""
import argparse
import base64
import json
import os
from pathlib import Path
import queue
import re
import statistics
import subprocess
import sys
import threading
import time

import jiwer
import soundfile as sf
from whisper_normalizer.english import EnglishTextNormalizer


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runtime', type=Path, required=True)
    parser.add_argument('--support', type=Path, required=True)
    parser.add_argument('--dictionary', type=Path, required=True)
    parser.add_argument('--clips', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--repetitions', type=int, default=2)
    parser.add_argument('--skip-live', action='store_true')
    parser.add_argument('--human-references', action='store_true')
    args = parser.parse_args()
    if not 1 <= args.repetitions <= 5:
        parser.error('--repetitions must be in 1..5')
    args.output.mkdir(parents=True, exist_ok=False)
    args.output.chmod(0o700)
    words = json.loads(args.dictionary.read_text())
    rows = [json.loads(line) for line in args.clips.read_text().splitlines()]
    env = dict(os.environ, PYTHONPATH=str(args.support / 'vendor'),
               SUPER_GRANITE_MODEL_DIR=str(args.support / 'model'),
               HF_HUB_OFFLINE='1', PYTHONDONTWRITEBYTECODE='1', TOKENIZERS_PARALLELISM='false')
    log = (args.output / 'worker.stderr.log').open('w')
    process = subprocess.Popen([sys.executable, '-u', str(args.runtime / 'worker.py'),
                                '--interval', '0.5', '--segment-seconds', '25'],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
                               text=True, bufsize=1, env=env)
    events = queue.Queue()

    def read():
        try:
            for line in process.stdout:
                events.put(json.loads(line))
        finally:
            events.put({'event': 'eof'})
    threading.Thread(target=read, daemon=True).start()

    def send(value):
        process.stdin.write(json.dumps(value) + '\n')
        process.stdin.flush()

    def run(row, keywords, live=False):
        audio, rate = sf.read(row['path'], dtype='float32')
        assert rate == 16000 and audio.ndim == 1
        send({'op': 'begin', 'id': row['id'], 'keywords': keywords})
        assert events.get(timeout=60)['event'] == 'begun'
        start = time.perf_counter()
        for offset in range(0, len(audio), 1600 if live else 160000):
            end = min(offset + (1600 if live else 160000), len(audio))
            if live:
                time.sleep(max(0, start + end / rate - time.perf_counter()))
            send({'op': 'append', 'pcm': base64.b64encode(audio[offset:end].astype('<f4').tobytes()).decode()})
        release = time.perf_counter()
        send({'op': 'finish'})
        segments = 0
        while True:
            event = events.get(timeout=60)
            if event['event'] == 'final':
                break
            if event['event'] == 'segment':
                segments += 1
            elif event['event'] != 'partial':
                raise RuntimeError(event)
        assert event['id'] == row['id']
        assert 0 <= event['keyword_count'] <= len(keywords)
        if not keywords:
            assert event['keyword_count'] == 0
        return {'id': row['id'], 'live': live, 'dictionary': bool(keywords),
                'requested_terms': len(keywords), 'selected_terms': event['keyword_count'],
                'prompt_text_tokens': event['prompt_text_tokens'], 'segments': segments,
                'seconds': time.perf_counter() - start,
                'release_ms': (time.perf_counter() - release) * 1000, 'text': event['text']}

    records = []
    try:
        ready = events.get(timeout=60)
        assert ready['event'] == 'ready', ready
        # Equalize model/kernel startup before paired measurements.
        run(rows[0], [])
        run(rows[0], words)
        with (args.output / 'runs.jsonl').open('w') as output:
            def record(row, keywords, live=False):
                result = run(row, keywords, live)
                records.append(result)
                output.write(json.dumps(result) + '\n'); output.flush()
                return result
            for repetition in range(args.repetitions):
                for index, row in enumerate(rows if repetition % 2 == 0 else rows[::-1]):
                    for keywords in ([[], words] if (index + repetition) % 2 == 0 else [words, []]):
                        record(row, keywords)
                print('File pairs complete:', repetition + 1, flush=True)
            # A short and a segmented recording, each paired at true 1x speed.
            live_rows = [] if args.skip_live else [min(rows, key=lambda r: r['duration']), max(rows, key=lambda r: r['duration'])]
            for index, row in enumerate(live_rows):
                for keywords in ([[], words] if index == 0 else [words, []]):
                    result = record(row, keywords, True)
                    print('Live:', round(row['duration'], 2), 'dictionary=', bool(keywords),
                          'release_ms=', round(result['release_ms'], 1), flush=True)
            # Deliberately huge list: runtime must bound the prompt and reset it
            # before the following dictionary-off hold.
            measured = list(records)
            stress = record(rows[-1], ['rareterm' + str(i) for i in range(2000)])
            assert stress['prompt_text_tokens'] <= 256
            record(rows[-1], [])
        normal = EnglishTextNormalizer()
        references = {row['id']: row for row in rows}
        summary = {'dictionary_terms': len(words), 'file_clips': len(rows), 'file_repetitions': args.repetitions,
                   'reference_type': 'human references' if args.human_references else 'automatic MAI transcripts, not human ground truth',
                   'stress_prompt_tokens': stress['prompt_text_tokens']}
        for enabled in [False, True]:
            selected = [r for r in measured if not r['live'] and r['dictionary'] == enabled]
            errors = reference_words = hits = expected = 0
            for record in selected:
                row = references[record['id']]
                score = jiwer.process_words(normal(row['reference']), normal(record['text']))
                errors += score.substitutions + score.deletions + score.insertions
                reference_words += score.hits + score.substitutions + score.deletions
                for word in row.get('keywords', []):
                    expected += 1
                    hits += bool(re.search(r'(?<!\w)' + re.escape(word) + r'(?!\w)', record['text'], re.I))
            summary['on' if enabled else 'off'] = {
                'file_median_ms': statistics.median(r['seconds'] for r in selected) * 1000,
                'word_errors': errors, 'reference_words': reference_words,
                'reference_disagreement_percent': errors / reference_words * 100,
                'keyword_mentions_matched': hits, 'keyword_mentions_expected': expected,
                'selected_terms': sorted(set(r['selected_terms'] for r in selected)),
                'prompt_text_tokens': sorted(set(r['prompt_text_tokens'] for r in selected)),
                'live_release_ms': [r['release_ms'] for r in records if r['live'] and r['dictionary'] == enabled]}
        (args.output / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
        print(json.dumps(summary, indent=2), flush=True)
    finally:
        if process.poll() is None:
            try:
                send({'op': 'shutdown'}); process.wait(timeout=10)
            except Exception:
                process.terminate(); process.wait(timeout=10)
        log.close()


if __name__ == '__main__':
    main()
