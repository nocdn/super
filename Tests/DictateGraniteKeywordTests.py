"""Pure prompt tests: no weights, preferences, network, or audio access."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'GraniteRuntime'))
from keywords import DEFAULT_PROMPT, MAX_PROMPT_TOKENS, keyword_prompt, validate_keywords


class Tokenizer:
    def encode(self, text, add_special_tokens=False):
        # A deliberately costly tokenizer exercises the exact budget rather
        # than relying on an English character-count approximation.
        return list(text.encode('utf-8'))


class KeywordTests(unittest.TestCase):
    def test_empty_uses_unchanged_plain_prompt(self):
        self.assertEqual(keyword_prompt(Tokenizer(), ())[0], DEFAULT_PROMPT)

    def test_official_prompt_and_unicode(self):
        prompt, count, tokens = keyword_prompt(Tokenizer(), ('Kumo/Kit', 'Łódź', 'two words'))
        self.assertEqual(prompt, 'transcribe the speech to text. Keywords: Kumo/Kit, Łódź, two words')
        self.assertEqual(count, 3)
        self.assertLessEqual(tokens, MAX_PROMPT_TOKENS)

    def test_normalizes_and_rejects_audio_chat_markers(self):
        self.assertEqual(validate_keywords(['', 'café', 'cafe\u0301', ' CAFÉ ', 'two\n words', '<|audio|>', '<|end_of_text|>']), ('café', 'two words'))
        for value in ['word', [1], None]:
            with self.assertRaises(ValueError):
                validate_keywords(value)

    def test_long_lists_are_bounded_without_changing_saved_words(self):
        words = ['keyword' + str(i) for i in range(500)]
        prompt, count, tokens = keyword_prompt(Tokenizer(), validate_keywords(words))
        self.assertGreater(count, 0)
        self.assertLess(count, len(words))
        self.assertLessEqual(tokens, MAX_PROMPT_TOKENS)
        self.assertEqual(len(words), 500)
        self.assertTrue(prompt.endswith(words[count - 1]))

    def test_shortcut_shorthand_does_not_override_spoken_modifiers(self):
        self.assertEqual(validate_keywords(['cmd+c', 'cmd+v', 'Command + Shift + C', 'CTRL+ALT+Delete', 'C++', 'AGENTS.md', 'Tauri']), ('C++', 'AGENTS.md', 'Tauri'))
        self.assertEqual(keyword_prompt(Tokenizer(), validate_keywords(['cmd+c']))[0], DEFAULT_PROMPT)


if __name__ == '__main__':
    unittest.main()
