import { useEffect, useRef, useState } from "react";
import {
  Brain,
  ChevronDown,
  ChevronRight,
  CircleCheck,
  CircleX,
  FileDiff,
  Image as ImageIcon,
  ListTodo,
  MessageCircleQuestion,
  Route,
  Workflow,
  X,
  ArrowRightLeft,
  Circle,
  CircleDot,
  Hand,
} from "lucide-react";
import type { SessionView, UiBlock } from "../lib/types";
import { callSummary, transcriptRows, type ToolCall, type TranscriptRow } from "../lib/transcript";
import { formatDuration } from "../lib/inbox";
import { CodeBlock, Markdown } from "./Markdown";
import { DiffView } from "./DiffView";
import { Spinner } from "./ui";

interface TranscriptViewProps {
  view: SessionView;
  onCite: (text: string) => void;
}

export function TranscriptView({ view, onCite }: TranscriptViewProps) {
  const rows = transcriptRows(view.turn?.partial ? [...view.messages, view.turn.partial] : view.messages, new Set(view.asks.map((a) => a.call_id)));
  const scroller = useRef<HTMLDivElement>(null);
  const pinned = useRef(true);

  // Follow the stream while the reader stays at the bottom.
  useEffect(() => {
    const el = scroller.current;
    if (el && pinned.current) el.scrollTop = el.scrollHeight;
  });
  useEffect(() => {
    pinned.current = true;
  }, [view.session]);

  return (
    <div
      className="transcript"
      ref={scroller}
      onScroll={(e) => {
        const el = e.currentTarget;
        pinned.current = el.scrollHeight - el.scrollTop - el.clientHeight < 48;
      }}
    >
      <div className="transcript-inner" role="log" aria-live="polite" aria-relevant="additions">
        {rows.map((row) => <Row key={row.id} row={row} onCite={onCite} />)}
        {view.turn && (
          <div className="turn-status">
            <Spinner size={13} />
            <span>Working {formatDuration(view.turn.elapsed_ms)}</span>
          </div>
        )}
      </div>
    </div>
  );
}

function Row({ row, onCite }: { row: TranscriptRow; onCite: (text: string) => void }) {
  switch (row.kind) {
    case "user":
      return <div className="msg-user"><Markdown source={row.text} /></div>;
    case "text":
      return <div className="msg-assistant"><Markdown source={row.text} /></div>;
    case "thinking":
      return <Thinking text={row.text} />;
    case "tools":
      return <ToolGroup calls={row.calls} onCite={onCite} />;
    case "blocks":
      return <>{row.blocks.map((b, i) => <UiBlockView key={i} block={b} onCite={onCite} />)}</>;
  }
}

function Thinking({ text }: { text: string }) {
  const [open, setOpen] = useState(false);
  return (
    <div className="thinking">
      <button type="button" className="disclosure" aria-expanded={open} onClick={() => setOpen((o) => !o)}>
        {open ? <ChevronDown size={13} aria-hidden /> : <ChevronRight size={13} aria-hidden />}
        <Brain size={13} aria-hidden />
        <span>Thinking</span>
      </button>
      {open && <div className="thinking-body"><Markdown source={text} /></div>}
    </div>
  );
}

function CallState({ state }: { state: ToolCall["state"] }) {
  if (state === "running") return <Spinner size={13} />;
  if (state === "waiting") return <Hand size={13} className="tone-waiting" aria-label="Waiting for you" />;
  if (state === "error") return <CircleX size={13} className="tone-error" aria-label="Failed" />;
  return <CircleCheck size={13} className="tone-success" aria-label="Done" />;
}

function ToolGroup({ calls, onCite }: { calls: ToolCall[]; onCite: (text: string) => void }) {
  const [open, setOpen] = useState(false);
  const [expanded, setExpanded] = useState<string | null>(null);
  const running = calls.some((c) => c.state === "running");
  const waiting = calls.some((c) => c.state === "waiting");
  const failed = calls.filter((c) => c.state === "error").length;
  return (
    <div className={`tool-group ${open ? "is-open" : ""}`}>
      <button type="button" className="disclosure tool-summary" aria-expanded={open} onClick={() => setOpen((o) => !o)}>
        {open ? <ChevronDown size={13} aria-hidden /> : <ChevronRight size={13} aria-hidden />}
        {waiting ? <Hand size={13} className="tone-waiting" aria-hidden /> : running ? <Spinner size={13} /> : failed ? <CircleX size={13} className="tone-error" aria-hidden /> : <CircleCheck size={13} className="tone-success" aria-hidden />}
        <span>
          {waiting ? "Waiting for you" : running ? "Working" : "Worked"} · {calls.length} {calls.length === 1 ? "tool" : "tools"}
          {failed > 0 && <span className="tone-error"> · {failed} failed</span>}
        </span>
      </button>
      {open && (
        <ul className="tool-list">
          {calls.map((c) => {
            const diff = c.ui_blocks.find((b): b is Extract<UiBlock, { kind: "diff" }> => b.kind === "diff");
            const isOpen = expanded === c.id;
            return (
              <li key={c.id} className="tool-call">
                <button type="button" className="tool-call-head" aria-expanded={isOpen} onClick={() => setExpanded(isOpen ? null : c.id)}>
                  <CallState state={c.state} />
                  <span className="tool-name">{c.name}</span>
                  <span className="tool-arg mono">{callSummary(c)}</span>
                  {diff && <span className="diff-stat mono"><span className="add">+{diff.added}</span> <span className="del">-{diff.removed}</span></span>}
                </button>
                {isOpen && (
                  <div className="tool-call-body">
                    {diff ? <DiffView path={diff.path} hunks={diff.hunks} onCite={onCite} limit={200} /> : null}
                    {c.output && <pre className="tool-output mono">{c.output}</pre>}
                    {!c.output && !diff && <pre className="tool-output mono">{JSON.stringify(c.arguments, null, 2)}</pre>}
                  </div>
                )}
              </li>
            );
          })}
        </ul>
      )}
    </div>
  );
}

export function UiBlockView({ block, onCite }: { block: UiBlock; onCite?: (text: string) => void }) {
  switch (block.kind) {
    case "diff":
      return (
        <div className="ui-card">
          <div className="ui-card-head">
            <FileDiff size={14} aria-hidden />
            <span className="mono">{block.path}</span>
            <span className="diff-stat mono"><span className="add">+{block.added}</span> <span className="del">-{block.removed}</span></span>
          </div>
          <DiffView path={block.path} hunks={block.hunks} onCite={onCite} limit={200} />
        </div>
      );
    case "plan":
      return (
        <div className="ui-card">
          <div className="ui-card-head"><Route size={14} aria-hidden /> Plan</div>
          <ol className="plan-list">
            {block.steps.map((s, i) => (
              <li key={i} className={s.done ? "is-done" : ""}>
                {s.done ? <CircleCheck size={14} className="tone-success" aria-label="Done" /> : <Circle size={14} aria-label="Pending" />}
                <span>{s.text}</span>
              </li>
            ))}
          </ol>
        </div>
      );
    case "todo":
      return (
        <div className="ui-card">
          <div className="ui-card-head"><ListTodo size={14} aria-hidden /> To do</div>
          <ul className="plan-list">
            {block.items.map((item, i) => (
              <li key={i} className={item.status === "done" ? "is-done" : ""}>
                {item.status === "done" ? <CircleCheck size={14} className="tone-success" aria-label="Done" /> : item.status === "in_progress" ? <CircleDot size={14} className="tone-working" aria-label="In progress" /> : <Circle size={14} aria-label="Pending" />}
                <span>{item.text}</span>
              </li>
            ))}
          </ul>
        </div>
      );
    case "diagram":
      return (
        <div className="ui-card">
          <div className="ui-card-head"><Workflow size={14} aria-hidden /> Diagram</div>
          <CodeBlock lang="mermaid" text={block.source} />
        </div>
      );
    case "media":
      return (
        <figure className="ui-card media">
          <div className="ui-card-head"><ImageIcon size={14} aria-hidden /> {block.caption ?? "Media"}</div>
          {block.mime.startsWith("video/") ? <video src={block.url} controls /> : <img src={block.url} alt={block.caption ?? block.text} />}
        </figure>
      );
    default:
      return <div className="ui-card ui-card-text">{(block as { text: string }).text}</div>;
  }
}

/** The ephemeral answer of `/btw`: it never enters the thread. */
export function SideChatCard({ question, answer, onClose }: { question: string; answer: string | null; onClose: () => void }) {
  return (
    <div className="float-card side-chat" role="dialog" aria-label="Side chat">
      <div className="float-card-head">
        <MessageCircleQuestion size={14} aria-hidden />
        <span className="float-card-title">By the way</span>
        <span className="muted">fast model · not in the thread</span>
        <button type="button" className="icon-btn" aria-label="Close side chat (Esc)" onClick={onClose}><X size={14} aria-hidden /></button>
      </div>
      <p className="side-q">{question}</p>
      {answer === null ? <div className="side-a muted"><Spinner size={13} /> Thinking…</div> : <div className="side-a"><Markdown source={answer} /></div>}
    </div>
  );
}

/** The draft of `/handoff`, with one click to start the fresh thread. */
export function HandoffCard({ prompt, onStart, onClose, onEdit }: { prompt: string; onStart: () => void; onClose: () => void; onEdit: () => void }) {
  return (
    <div className="float-card handoff" role="dialog" aria-label="Handoff draft">
      <div className="float-card-head">
        <ArrowRightLeft size={14} aria-hidden />
        <span className="float-card-title">Handoff draft</span>
        <button type="button" className="icon-btn" aria-label="Close handoff" onClick={onClose}><X size={14} aria-hidden /></button>
      </div>
      <div className="handoff-body"><Markdown source={prompt} /></div>
      <div className="float-card-actions">
        <button type="button" className="ghost-btn" onClick={onEdit}>Edit in composer</button>
        <button type="button" className="primary-btn" onClick={onStart}>Start Handoff Thread</button>
      </div>
    </div>
  );
}
