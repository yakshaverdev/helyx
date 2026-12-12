import { useEffect, useRef, useState } from "react";
import type { Cite } from "../lib/cites";
import { formatDuration } from "../lib/attention";
import { callSummary, type ToolCall, type TranscriptRow } from "../lib/transcript";
import type { TurnCheckpoint, TurnView } from "../lib/turns";
import type { UiBlock } from "../lib/types";
import { DiffCount, DiffLines } from "./DiffLines";
import { HtmlBlock } from "./HtmlBlock";
import { Icon } from "./icons";
import { CodeBlock, Markdown, type OpenPath } from "./Markdown";
import { Menu, Ring, useDismiss } from "./ui";

interface TranscriptProps {
  session: string;
  turns: TurnView[];
  /** How long the open turn runs, in ms. */
  elapsed: number;
  durations: Record<string, number>;
  checkpoints: Map<string, TurnCheckpoint>;
  /** The checkpoint that the person restored last. */
  restored: string | null;
  onRestore: (turn: TurnView, checkpoint: TurnCheckpoint) => void;
  /** What changed in a turn, in the words of each product. */
  factsOf: (turn: TurnView) => { id: string; text: string; arg?: unknown }[];
  onFact: (id: string, arg: unknown) => void;
  onCite: (cite: Cite) => void;
  cited: ReadonlySet<string>;
  onPath: OpenPath;
  /** The kinds of UI block that the Inspector shows: the transcript leaves them out. */
  hiddenBlocks: ReadonlySet<string>;
}

export function Transcript(p: TranscriptProps) {
  const scroller = useRef<HTMLDivElement>(null);
  const atEnd = useRef(true);

  // Follow the stream only while the person is at the end.
  useEffect(() => {
    const el = scroller.current;
    if (el && atEnd.current) el.scrollTop = el.scrollHeight;
  });
  useEffect(() => {
    atEnd.current = true;
  }, [p.session]);

  return (
    <div
      className="transcript scroll"
      ref={scroller}
      onScroll={(e) => {
        const el = e.currentTarget;
        atEnd.current = el.scrollHeight - el.scrollTop - el.clientHeight < 48;
      }}
    >
      <div className="col" role="log" aria-live="polite" aria-relevant="additions">
        {p.turns.map((turn) => <TurnBlock key={turn.key} turn={turn} p={p} />)}
      </div>
    </div>
  );
}

function TurnBlock({ turn, p }: { turn: TurnView; p: TranscriptProps }) {
  const last = turn.rows[turn.rows.length - 1];
  const groups = turn.rows.filter((r) => r.kind === "tools").length;
  const duration = p.durations[turn.key];
  return (
    <>
      {turn.rows.map((row) => {
        const isLast = row === last;
        if (row.kind === "tools") {
          const live = turn.open && (isLast || row.calls.some((c) => c.state === "running" || c.state === "waiting"));
          const time = live ? p.elapsed : groups === 1 ? duration : undefined;
          return <WorkGroup key={row.id} calls={row.calls} live={live} time={time} onCite={p.onCite} cited={p.cited} />;
        }
        return <Row key={row.id} row={row} p={p} caret={turn.open && isLast && row.kind === "text"} />;
      })}
      {turn.open && last?.kind === "user" && (
        <div className="work live">
          <span className="work-head still"><Ring />Working <span className="num">{formatDuration(p.elapsed)}</span></span>
        </div>
      )}
      {!turn.open && <TurnFoot turn={turn} p={p} duration={duration} />}
    </>
  );
}

function Row({ row, p, caret }: { row: Exclude<TranscriptRow, { kind: "tools" }>; p: TranscriptProps; caret: boolean }) {
  switch (row.kind) {
    case "user":
      return <div className="msg-user">{row.text}</div>;
    case "text":
      return <Markdown source={row.text} onPath={p.onPath} caret={caret} />;
    case "thinking":
      return <Thinking text={row.text} />;
    case "blocks":
      return <>{row.blocks.filter((b) => !p.hiddenBlocks.has(b.kind)).map((b, i) => <UiBlockView key={i} block={b} onCite={p.onCite} cited={p.cited} />)}</>;
  }
}

function Thinking({ text }: { text: string }) {
  const [open, setOpen] = useState(false);
  return (
    <div className="work">
      <button type="button" className="work-head" aria-expanded={open} onClick={() => setOpen((o) => !o)}>
        <Icon name="chevR" small className="chev" />
        Thought
      </button>
      {open && <div className="tools thought"><Markdown source={text} /></div>}
    </div>
  );
}

const CALL_STATE: Record<ToolCall["state"], string> = { running: "running", waiting: "waits for you", ok: "", error: "failed" };

/** The tool calls of one stretch, folded into one line. */
function WorkGroup({ calls, live, time, onCite, cited }: { calls: ToolCall[]; live: boolean; time: number | undefined; onCite: (c: Cite) => void; cited: ReadonlySet<string> }) {
  const [open, setOpen] = useState<boolean | null>(null);
  const [expanded, setExpanded] = useState<string | null>(null);
  const shown = open ?? live;
  const failed = calls.filter((c) => c.state === "error").length;
  // A call that waits for an answer is your move, not the agent's.
  const waiting = live && calls.some((c) => c.state === "waiting");
  return (
    <div className={`work ${waiting ? "you" : live ? "live" : ""}`}>
      <button type="button" className="work-head" aria-expanded={shown} onClick={() => setOpen(!shown)}>
        <Icon name="chevR" small className="chev" />
        {waiting ? "Waits for you" : live ? "Working" : "Worked"}
        {time !== undefined && !waiting && <span className="num">{formatDuration(time)}</span>}
        <span aria-hidden>·</span>
        <span className="num">{calls.length} {calls.length === 1 ? "tool" : "tools"}</span>
        {failed > 0 && <span className="del num">· {failed} failed</span>}
      </button>
      {shown && (
        <div className="tools">
          {calls.map((c) => {
            const diff = c.ui_blocks.find((b): b is Extract<UiBlock, { kind: "diff" }> => b.kind === "diff");
            const isOpen = expanded === c.id;
            const running = c.state === "running" && live && !waiting;
            return (
              <div key={c.id}>
                <button type="button" className={`tool ${running ? "live" : ""}`} aria-expanded={isOpen} onClick={() => setExpanded(isOpen ? null : c.id)}>
                  <span className="n">{c.name}</span>
                  <span className="a">{callSummary(c)}</span>
                  <span className={`d num ${c.state === "error" ? "del" : ""}`}>
                    {running && <Ring />}
                    {diff ? <DiffCount added={diff.added} removed={diff.removed} /> : c.state === "running" && !live ? "stopped" : CALL_STATE[c.state]}
                  </span>
                </button>
                {isOpen && (
                  <div className="tool-body">
                    {diff && <div className="file"><DiffLines path={diff.path} hunks={diff.hunks} onCite={onCite} cited={cited} limit={200} /></div>}
                    {!diff && <pre className="log">{c.output || JSON.stringify(c.arguments, null, 2)}</pre>}
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}

/** One quiet line at the end of each finished turn. The transcript is the timeline of its checkpoints. */
function TurnFoot({ turn, p, duration }: { turn: TurnView; p: TranscriptProps; duration: number | undefined }) {
  const [menu, setMenu] = useState(false);
  const anchor = useDismiss<HTMLSpanElement>(menu, () => setMenu(false));
  const found = p.checkpoints.get(turn.key);
  const facts = p.factsOf(turn);
  const short = found?.checkpoint.sha.slice(0, 7);
  const restored = !!found && p.restored === found.checkpoint.turn_id;
  return (
    <div className="turn-foot">
      <span>Turn <span className="num">{turn.index}</span></span>
      {duration !== undefined && <><span className="sep" /><span className="num">{formatDuration(duration)}</span></>}
      {facts.map((f) => (
        <span key={f.id} className="foot-part">
          <span className="sep" />
          <button type="button" className="tbtn" onClick={() => p.onFact(f.id, f.arg)}>{f.text}</button>
        </span>
      ))}
      {found && (
        <span className="foot-part">
          <span className="sep" />
          <span className="anchor" ref={anchor}>
            <button type="button" className="tbtn" aria-expanded={menu} disabled={restored} onClick={() => setMenu((m) => !m)}>
              <Icon name="restore" small />
              {restored ? "Restored" : "Restore"} <span className="mono">{short}</span>
            </button>
            {menu && (
              <Menu
                label={`Restore to the end of turn ${turn.index}`}
                place="down right"
                width={280}
                items={[{ value: "files", label: "Files", detail: "The files go back to this checkpoint. The conversation stays as it is." }]}
                onPick={() => {
                  setMenu(false);
                  p.onRestore(turn, found);
                }}
              />
            )}
          </span>
        </span>
      )}
    </div>
  );
}

/** A UI block of a tool result. A kind that the client does not know draws its text. */
export function UiBlockView({ block, onCite, cited }: { block: UiBlock; onCite?: (cite: Cite) => void; cited?: ReadonlySet<string> }) {
  switch (block.kind) {
    case "diff":
      return (
        <div className="file block-file">
          <div className="file-head still">
            <span className="p"><bdi>{block.path}</bdi></span>
            <span className="c"><DiffCount added={block.added} removed={block.removed} /></span>
          </div>
          <DiffLines path={block.path} hunks={block.hunks} onCite={onCite} cited={cited} limit={200} />
        </div>
      );
    case "plan":
      return <Checklist items={block.steps.map((s) => ({ text: s.text, state: s.done ? "done" : "open" }))} />;
    case "todo":
      return <Checklist items={block.items.map((i) => ({ text: i.text, state: i.status === "done" ? "done" : i.status === "in_progress" ? "current" : "open" }))} />;
    case "diagram":
      return <div className="prose"><CodeBlock text={block.source} /></div>;
    case "html":
      // A block that the server cut holds no page: it draws its text.
      if (typeof block.html !== "string") return <div className="prose"><p>{block.text}</p></div>;
      return <HtmlBlock title={block.title ?? block.text} html={block.html} height={block.height} />;
    case "media": {
      const label = block.caption ?? block.alt ?? block.text;
      if (!block.url) {
        return (
          <figure className="media">
            <div className="prose">
              <p>
                {label}
                {block.path && (
                  <>
                    {" "}
                    <code className="mono">{block.path}</code>
                  </>
                )}
              </p>
            </div>
          </figure>
        );
      }
      return (
        <figure className="media">
          {block.mime.startsWith("video/") ? <video src={block.url} controls /> : <img src={block.url} alt={label} />}
          {(block.caption ?? block.alt) && <figcaption>{block.caption ?? block.alt}</figcaption>}
        </figure>
      );
    }
    default:
      return <div className="prose"><p>{(block as { text: string }).text}</p></div>;
  }
}

/** A plan: done, current with the ring, and open steps. */
export function Checklist({ items, live = false }: { items: { text: string; state: "done" | "current" | "open" }[]; live?: boolean }) {
  return (
    <ol className="plan">
      {items.map((item, i) => (
        <li key={i} className={item.state === "done" ? "done" : item.state === "current" ? "cur" : ""}>
          <span className="bx">{item.state === "done" ? <Icon name="check" small /> : item.state === "current" && live ? <Ring /> : null}</span>
          {item.text}
        </li>
      ))}
    </ol>
  );
}
