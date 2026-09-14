/** Convert model reasoning Markdown to restrained display-only plain text. */
export function plainReasoning(value: string) {
  return value.split("\n").map(line => {
    if (/^\s{0,3}(?:`{3,}|~{3,})[^\n]*$/.test(line)
        || /^\s{0,3}(?:={3,}|-{3,}|(?:\*\s*){3,}|(?:_\s*){3,})\s*$/.test(line)
        || /^\s*\|?(?:\s*:?-{3,}:?\s*\|)+\s*$/.test(line)) return "";
    let text = line
      .replace(/^(\s{0,3})(?:>\s*)+/, "$1")
      .replace(/^(\s{0,3})#{1,6}(?:\s+|$)/, "$1")
      .replace(/^(\s*)(?:[-+*]|\d+[.)])\s+/, "$1")
      .replace(/^(\s*)\[[ xX]\]\s+/, "$1")
      .replace(/!\[([^\]]*)\]\([^\n)]*\)/g, "$1")
      .replace(/\[([^\]]+)\]\([^\n)]*\)/g, "$1")
      .replace(/\[([^\]]+)\]\[[^\n\]]*\]/g, "$1")
      .replace(/<(https?:\/\/[^>]+)>/g, "$1")
      .replace(/`+([^`\n]+?)`+/g, "$1");
    for (let index = 0; index < 3; index++) {
      text = text
        .replace(/(^|[^\p{L}\p{N}_])\*\*\*([^\n]*?\S)\*\*\*(?=$|[^\p{L}\p{N}_])/gu, "$1$2")
        .replace(/(^|[^\p{L}\p{N}_])___([^\n]*?\S)___(?=$|[^\p{L}\p{N}_])/gu, "$1$2")
        .replace(/(^|[^\p{L}\p{N}_])\*\*([^\n]*?\S)\*\*(?=$|[^\p{L}\p{N}_])/gu, "$1$2")
        .replace(/(^|[^\p{L}\p{N}_])__([^\n]*?\S)__(?=$|[^\p{L}\p{N}_])/gu, "$1$2")
        .replace(/(^|[^\p{L}\p{N}_])~~([^\n]*?\S)~~(?=$|[^\p{L}\p{N}_])/gu, "$1$2")
        .replace(/(^|[^\p{L}\p{N}_])\*([^*\n]*?\S)\*(?=$|[^\p{L}\p{N}_])/gu, "$1$2")
        .replace(/(^|[^\p{L}\p{N}_])_([^_\n]*?\S)_(?=$|[^\p{L}\p{N}_])/gu, "$1$2");
    }
    text = text
      .replace(/^(\s*)(?:\*{2,3}|_{2,3}|~~)(?=\S)/, "$1")
      .replace(/(\S)(?:\*{2,3}|_{2,3}|~~)(\s*)$/, "$1$2")
      .replace(/\\([\\`*_[\]{}()#+\-.!>])/g, "$1");
    if (/^\s*\|.*\|\s*$/.test(text)) {
      text = text.replace(/^\s*\|\s*|\s*\|\s*$/g, "").replace(/\s+\|\s+/g, "  ");
    }
    return text;
  }).join("\n");
}
