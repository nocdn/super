import { createContext, memo, useContext, useEffect, useMemo, useState, type CSSProperties } from "react";
import { Streamdown, defaultRemarkPlugins, type Components } from "streamdown";
import type { TokensResult } from "shiki/core";
import { highlight, prewarmHighlighting } from "./highlight";
import { createMathPlugin } from "@streamdown/math";
import "katex/dist/katex.min.css";
import { safeLink } from "./protocol";
import { request, send } from "./store";
import { CodeBlockGlyph, CopyFeedbackIcon } from "./icons";
import { codeBlockInfo } from "./code-block-info";
import { codeBlockStyle, codeCopyStyle, useCodeBlockCorners } from "./code-block-corners";

const plugins = { math: createMathPlugin({ singleDollarTextMath: true }) };
const MessageContext = createContext({ messageID: "", streaming: false });
type MarkdownNode = { type: string; lang?: string | null; meta?: string | null; children?: MarkdownNode[]; data?: { hProperties?: Record<string, unknown> } };
function prepareCodeBlocks() {
  return (tree: MarkdownNode) => {
    const nodes = [tree];
    while (nodes.length) {
      const node = nodes.pop()!;
      if (node.type === "code") {
        if (node.lang?.toLowerCase() === "math") node.lang = "math";
        else {
          const info = codeBlockInfo(node.lang ?? "", node.meta ?? "");
          node.lang = info.language;
          node.data ??= {};
          // Standard title survives sanitization; arbitrary HAST data/meta does not.
          node.data.hProperties = { ...node.data.hProperties, title: info.label };
        }
      }
      if (node.children) nodes.push(...node.children);
    }
  };
}
const remarkPlugins = [...Object.values(defaultRemarkPlugins), prepareCodeBlocks];
const components: Components = {
  pre: ({ node }) => {
    const element = node?.children.find(child => child.type === "element" && child.tagName === "code");
    if (element?.type !== "element") return null;
    const text = element.children.map(child => child.type === "text" ? child.value : "").join("").replace(/\n$/, "");
    const classes = Array.isArray(element.properties.className) ? element.properties.className : [];
    const language = String(classes.find(value => String(value).startsWith("language-")) ?? "").slice(9);
    const info = codeBlockInfo(language);
    if (typeof element.properties.title === "string") info.label = element.properties.title;
    return <HighlightedCode text={text} info={info} />;
  },
  a: ({ href, children }) => {
    const url = href ? safeLink(href) : undefined;
    return url ? <a href={url} onClick={event => {
      event.preventDefault(); send({ type: "openLink", value: url, command: event.metaKey });
    }}>{children}</a> : <span>{children}</span>;
  },
  // Attachments use the native thumbnail scheme. Generated Markdown must not
  // initiate arbitrary requests or embed an interactive document in the app.
  img: ({ alt }) => <span className="markdown-image-alt">{alt}</span>,
};

/** Real geometry from the first layout: the library's default code container
 * estimates offscreen blocks at 200px, which makes the transcript scrollbar jump.
 * Keep the shared Shiki engine and a fixed header outside the code scroller.
 */
const HighlightedCode = memo(function HighlightedCode({ text, info }: { text: string; info: ReturnType<typeof codeBlockInfo> }) {
  const { container, frame } = useCodeBlockCorners();
  const { language, label, isReact } = info;
  const { messageID, streaming } = useContext(MessageContext);
  const [result, setResult] = useState<{ text: string; value: TokensResult }>();
  const [copyState, setCopyState] = useState<"idle" | "copied" | "failed">("idle");
  useEffect(() => {
    let active = true;
    void highlight(text, language).then(value => {
      if (active && value) setResult({ text, value });
    }).catch(() => { /* Unsupported highlighting keeps the complete plain code. */ });
    return () => { active = false; };
  }, [text, language]);
  useEffect(() => {
    if (copyState === "idle") return;
    const timer = setTimeout(() => setCopyState("idle"), 1500);
    return () => clearTimeout(timer);
  }, [copyState]);
  const copy = async () => {
    try {
      await request({ type: "copyCode", id: messageID, text });
      setCopyState("copied");
    } catch { setCopyState("failed"); }
  };
  const copyLabel = copyState === "copied" ? "Copied code" : copyState === "failed" ? "Couldn’t copy code — try again" : "Copy code";
  return <div className="code-block-frame" ref={frame}>
    <div className="code-block" data-language={language} ref={container} style={codeBlockStyle}>
      <div className="code-block-header">
        <div className="code-block-heading"><CodeBlockGlyph name={isReact ? "react" : "code"} /><span title={label}>{label}</span></div>
        <button type="button" className="code-copy" style={codeCopyStyle} aria-label={copyLabel} title={copyLabel} disabled={streaming || !text} onClick={copy}>
          <CopyFeedbackIcon copied={copyState === "copied"} variant="code" />
        </button>
      </div>
      <div className="code-block-body">
        <pre className="native-code-block"><code>{result?.text === text ? result.value.tokens.map((line, index) =>
          <span key={index}>{line.map((token, tokenIndex) => <span key={tokenIndex}
            style={{ color: token.color, ...token.htmlStyle } as CSSProperties}>{token.content}</span>)}{index < result.value.tokens.length - 1 ? "\n" : ""}</span>
        ) : text}</code></pre>
      </div>
    </div>
  </div>;
});

export const Markdown = memo(function Markdown({ messageID, text, streaming, restored }: { messageID: string; text: string; streaming: boolean; restored: boolean }) {
  const context = useMemo(() => ({ messageID, streaming }), [messageID, streaming]);
  return <MessageContext.Provider value={context}><Streamdown className="markdown" plugins={plugins} components={components} remarkPlugins={remarkPlugins}
    mode={restored ? "static" : "streaming"} isAnimating={streaming} parseIncompleteMarkdown={streaming}
    skipHtml controls={false} lineNumbers={false} codeBlockMaxHeight={0} tableMaxHeight={0}
    linkSafety={{ enabled: false }}>
    {text}
  </Streamdown></MessageContext.Provider>;
});

export function prewarmMarkdown() {
  // All imports resolve to bundled chunks. No CDN, server or credentials.
  prewarmHighlighting();
}
