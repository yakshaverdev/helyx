import { useMemo, useState } from "react";
import { isFilePath, parseMarkdown, pathOf, type Inline, type MdBlock } from "../lib/markdown";
import { Icon } from "./icons";
import { copyText } from "./ui";

/** Opens a file path of the prose. Null: a path is plain inline code. */
export type OpenPath = ((path: string) => void) | null;

function Inlines({ nodes, onPath }: { nodes: Inline[]; onPath: OpenPath }) {
  return (
    <>
      {nodes.map((n, i) => {
        switch (n.type) {
          case "text":
            return <span key={i}>{n.text}</span>;
          case "code":
            return onPath && isFilePath(n.text) ? (
              <a key={i} className="path" role="button" tabIndex={0} onClick={() => onPath(pathOf(n.text))} onKeyDown={(e) => e.key === "Enter" && onPath(pathOf(n.text))}>
                {n.text}
              </a>
            ) : (
              <code key={i}>{n.text}</code>
            );
          case "strong":
            return <strong key={i}><Inlines nodes={n.children} onPath={onPath} /></strong>;
          case "em":
            return <em key={i}><Inlines nodes={n.children} onPath={onPath} /></em>;
          case "link":
            return (
              <a key={i} href={n.href} target="_blank" rel="noreferrer noopener">
                <Inlines nodes={n.children} onPath={onPath} />
              </a>
            );
        }
      })}
    </>
  );
}

export function CodeBlock({ text, caret }: { text: string; caret?: boolean }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="code-block">
      <pre>
        <code>{text}</code>
        {caret && <span className="caret" />}
      </pre>
      <button
        type="button"
        className="ib sm code-copy"
        aria-label={copied ? "Copied" : "Copy the code"}
        title={copied ? "Copied" : "Copy"}
        onClick={() =>
          copyText(text).then(() => {
            setCopied(true);
            setTimeout(() => setCopied(false), 1500);
          }, () => {})
        }
      >
        <Icon name={copied ? "check" : "copy"} />
      </button>
    </div>
  );
}

function Block({ block, onPath, caret }: { block: MdBlock; onPath: OpenPath; caret: boolean }) {
  const end = caret ? <span className="caret" /> : null;
  switch (block.type) {
    case "heading":
      return <h4><Inlines nodes={block.children} onPath={onPath} />{end}</h4>;
    case "paragraph":
      return <p><Inlines nodes={block.children} onPath={onPath} />{end}</p>;
    case "quote":
      return <blockquote><Inlines nodes={block.children} onPath={onPath} />{end}</blockquote>;
    case "rule":
      return <hr />;
    case "code":
      return <CodeBlock text={block.text} caret={caret} />;
    case "table":
      return (
        <table>
          <thead>
            <tr>{block.head.map((cell, i) => <th key={i}><Inlines nodes={cell} onPath={onPath} /></th>)}</tr>
          </thead>
          <tbody>
            {block.rows.map((row, r) => (
              <tr key={r}>{row.map((cell, i) => <td key={i} className="num"><Inlines nodes={cell} onPath={onPath} /></td>)}</tr>
            ))}
          </tbody>
        </table>
      );
    case "list": {
      const items = block.items.map((item, i) => (
        <li key={i}>
          <Inlines nodes={item} onPath={onPath} />
          {caret && i === block.items.length - 1 && end}
        </li>
      ));
      return block.ordered ? <ol start={block.start}>{items}</ol> : <ul>{items}</ul>;
    }
  }
}

/** Prose of the transcript. `caret` marks the end of text that streams in. */
export function Markdown({ source, onPath = null, caret = false }: { source: string; onPath?: OpenPath; caret?: boolean }) {
  const blocks = useMemo(() => parseMarkdown(source), [source]);
  return (
    <div className="prose">
      {blocks.map((b, i) => <Block key={i} block={b} onPath={onPath} caret={caret && i === blocks.length - 1} />)}
      {caret && blocks.length === 0 && <p><span className="caret" /></p>}
    </div>
  );
}
