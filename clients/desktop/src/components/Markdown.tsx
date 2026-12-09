import { useMemo, useState } from "react";
import { Check, Copy } from "lucide-react";
import { parseMarkdown, type Inline, type MdBlock } from "../lib/markdown";
import { copyText } from "./ui";

function Inlines({ nodes }: { nodes: Inline[] }) {
  return (
    <>
      {nodes.map((n, i) => {
        switch (n.type) {
          case "text":
            return <span key={i}>{n.text}</span>;
          case "code":
            return <code key={i} className="inline-code">{n.text}</code>;
          case "strong":
            return <strong key={i}><Inlines nodes={n.children} /></strong>;
          case "em":
            return <em key={i}><Inlines nodes={n.children} /></em>;
          case "link":
            return (
              <a key={i} href={n.href} target="_blank" rel="noreferrer noopener">
                <Inlines nodes={n.children} />
              </a>
            );
        }
      })}
    </>
  );
}

export function CodeBlock({ lang, text }: { lang: string; text: string }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="code-block">
      <div className="code-head">
        <span className="code-lang">{lang || "text"}</span>
        <button
          type="button"
          className="code-copy"
          aria-label="Copy code"
          onClick={() =>
            copyText(text).then(() => {
              setCopied(true);
              setTimeout(() => setCopied(false), 1500);
            }, () => {})
          }
        >
          {copied ? <Check size={13} aria-hidden /> : <Copy size={13} aria-hidden />}
          <span>{copied ? "Copied" : "Copy"}</span>
        </button>
      </div>
      <pre><code>{text}</code></pre>
    </div>
  );
}

function Block({ block }: { block: MdBlock }) {
  switch (block.type) {
    case "heading": {
      const Tag = `h${Math.min(block.level + 1, 6)}` as "h2";
      return <Tag className={`md-h md-h${block.level}`}><Inlines nodes={block.children} /></Tag>;
    }
    case "paragraph":
      return <p><Inlines nodes={block.children} /></p>;
    case "quote":
      return <blockquote><Inlines nodes={block.children} /></blockquote>;
    case "rule":
      return <hr />;
    case "code":
      return <CodeBlock lang={block.lang} text={block.text} />;
    case "list": {
      const items = block.items.map((item, i) => <li key={i}><Inlines nodes={item} /></li>);
      return block.ordered ? <ol start={block.start}>{items}</ol> : <ul>{items}</ul>;
    }
  }
}

export function Markdown({ source }: { source: string }) {
  const blocks = useMemo(() => parseMarkdown(source), [source]);
  return (
    <div className="md">
      {blocks.map((b, i) => <Block key={i} block={b} />)}
    </div>
  );
}
