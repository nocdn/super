"""IBM's keyword-biasing prompt, bounded for interactive dictation.

The saved dictionary is never modified. Prompt budgeting happens once when
the dictionary changes; preview/final passes reuse the resulting text.
https://huggingface.co/ibm-granite/granite-speech-5.0-2b
"""
import unicodedata
import re

DEFAULT_PROMPT = 'can you transcribe the speech into a written format?'
KEYWORD_PREFIX = 'transcribe the speech to text. Keywords: '
MAX_KEYWORDS = 2000
MAX_PROMPT_TOKENS = 256
SHORTCUT = re.compile(r'(?:cmd|command|ctrl|control|alt|option|opt|shift|super)(?:\s*\+\s*\S+)+', re.IGNORECASE)


def validate_keywords(keywords):
    if not isinstance(keywords, list) or not all(isinstance(word, str) for word in keywords):
        raise ValueError('keywords must be a list of strings')
    selected = []
    seen = set()
    for word in keywords[:MAX_KEYWORDS]:
        word = unicodedata.normalize('NFC', ' '.join(word.split()))
        # Chat/audio control tokens are not dictionary words. In particular,
        # extra audio placeholders would corrupt the audio embedding positions.
        if not word or len(word) > 255 or '<|' in word or '|>' in word:
            continue
        # Shortcut shorthand is a formatting preference, not a spoken name.
        # Biasing toward "cmd+c" can erase a spoken "shift" modifier. Keep
        # those saved entries available to cleanup without biasing the ASR.
        if SHORTCUT.fullmatch(word):
            continue
        key = word.casefold()
        if key not in seen:
            selected.append(word)
            seen.add(key)
    return tuple(selected)


def keyword_prompt(tokenizer, keywords):
    selected = []
    for word in keywords:
        candidate = KEYWORD_PREFIX + ', '.join([*selected, word])
        if len(tokenizer.encode(candidate, add_special_tokens=False)) > MAX_PROMPT_TOKENS:
            break
        selected.append(word)
    prompt = KEYWORD_PREFIX + ', '.join(selected) if selected else DEFAULT_PROMPT
    return prompt, len(selected), len(tokenizer.encode(prompt, add_special_tokens=False))
