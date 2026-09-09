const languageNames: Record<string, string> = {
  jsx: "JavaScript React", tsx: "TypeScript React", js: "JavaScript", javascript: "JavaScript",
  ts: "TypeScript", typescript: "TypeScript", swift: "Swift", py: "Python", python: "Python",
  sh: "Shell", bash: "Bash", shell: "Shell", zsh: "Zsh", json: "JSON", html: "HTML", css: "CSS",
  sql: "SQL", yaml: "YAML", yml: "YAML", md: "Markdown", markdown: "Markdown", rust: "Rust",
  rs: "Rust", go: "Go", java: "Java", cpp: "C++", c: "C", text: "Plain text", plaintext: "Plain text",
};

export function codeBlockInfo(rawLanguage: string, meta = "") {
  const assigned = /(?:^|\s)(?:title|filename|file)=(?:"([^"]+)"|'([^']+)'|([^\s"']+))/i.exec(meta);
  const bare = meta.trim();
  let filename = assigned ? assigned[1] ?? assigned[2] ?? assigned[3]
    : /^[\w@./\\-]+\.[\w+-]+$/.test(bare) ? bare : undefined;
  let language = rawLanguage.trim().toLowerCase();
  if (!filename && /[/\\]|\.[\w+-]+$/.test(rawLanguage)) {
    filename = rawLanguage;
    language = rawLanguage.split(".").at(-1)?.toLowerCase() ?? "";
  }
  const languageLabel = Object.hasOwn(languageNames, language) ? languageNames[language] : language;
  return { language, label: filename || languageLabel || "Plain text",
    isReact: language === "jsx" || language === "tsx" };
}
