import { createHighlighterCore, type TokensResult } from "shiki/core";
import { createOnigurumaEngine } from "shiki/engine/oniguruma";
import { bundledLanguages } from "shiki/langs";
import { bundledThemes } from "shiki/themes";

// A single cached WASM engine avoids the code plugin's expensive cold
// JavaScript-regex compilation and per-language highlighter construction.
const highlighter = createHighlighterCore({
  themes: [bundledThemes["github-light"], bundledThemes["github-dark"]],
  langs: [],
  engine: createOnigurumaEngine(import("shiki/wasm")),
});
const languages = new Map<string, Promise<void>>();
const cache = new Map<string, Promise<TokensResult>>();
let cachedCharacters = 0;

async function loadLanguage(language: string) {
  const engine = await highlighter;
  if (!languages.has(language)) {
    const loader = bundledLanguages[language as keyof typeof bundledLanguages];
    languages.set(language, engine.loadLanguage(loader));
  }
  await languages.get(language);
  return engine;
}

export function highlight(text: string, language: string): Promise<TokensResult | undefined> {
  const normalized = language.trim().toLowerCase();
  if (!Object.hasOwn(bundledLanguages, normalized) || text.length > 200_000) return Promise.resolve(undefined);
  // Full source is the key: equal-length middle edits must never reuse tokens
  // from different code with an identical prefix/suffix.
  const key = JSON.stringify([normalized, text]);
  let result = cache.get(key);
  if (!result) {
    result = loadLanguage(normalized).then(engine => engine.codeToTokens(text, {
      lang: normalized, themes: { light: "github-light", dark: "github-dark" },
    }));
    cache.set(key, result);
    cachedCharacters += key.length;
    while (cache.size > 64 || cachedCharacters > 1_000_000) {
      const oldest = cache.keys().next().value!;
      cachedCharacters -= oldest.length;
      cache.delete(oldest);
    }
  }
  return result;
}

export function prewarmHighlighting() {
  void highlight("export function Greeting({ name }) { return <strong>{name}</strong>; }", "jsx").catch(() => {});
  void highlight("export function Greeting({ name }: { name: string }) { return <strong>{name}</strong>; }", "tsx").catch(() => {});
  void highlight("let value = 1", "swift").catch(() => {});
}
