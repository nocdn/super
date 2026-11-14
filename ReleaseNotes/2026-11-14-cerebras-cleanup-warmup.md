## Super

- Cerebras cleanup is faster and steadier: Super sends Cerebras your prompt while you speak, so it's cached when you let go. In tests the median fell from 240 to 208 ms and the slowest tenth from 439 to 258 ms.
- Cerebras cleanup now also sees the app, window, text already in the field and your last two dictations there, like Super Cleanup does, so it spells names consistently and continues a sentence you've started.
- Cloud cleanup now copies model names, file names and commands exactly as your screen shows them, such as "gpt-oss-120b", instead of re-capitalizing them as "GPT-OSS 120B". Ordinary names like Groq keep their capitals.
