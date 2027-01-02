import { memo, useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { parseUiChatBlock } from "../../../shared/ui";
import { resolveUiFallbackText } from "../../../shared/uiFallback";
import type { Cite } from "../lib/cites";
import { formatDuration } from "../lib/attention";
import { callSummary, type ToolCall, type TranscriptRow } from "../lib/transcript";
import type { TurnView } from "../lib/turns";
import type { UiBlock } from "../lib/types";
import { DeclarativeBlockView } from "./DeclarativeScreen";
import { DiffCount, DiffLines } from "./DiffLines";
import { HtmlBlock } from "./HtmlBlock";
import { Icon } from "./icons";
import { CodeBlock, Markdown, type OpenPath } from "./Markdown";
import { Ring } from "./ui";

interface TranscriptProps {
  session: string;
  turns: TurnView[];
  /** How long the open turn runs, in ms. */
  elapsed: number;
  durations: Record<string, number>;
  /** What changed in a turn, in the words of each product. */
  factsOf: (turn: TurnView) => { id: string; text: string; arg?: unknown }[];
  onFact: (id: string, arg: unknown) => void;
  /** What each product draws at the end of the footer line of a turn. */
  footOf: (turn: TurnView) => ReactNode;
  onCite: (cite: Cite) => void;
  cited: ReadonlySet<string>;
  onPath: OpenPath;
  /** The kinds of UI block that the Inspector shows: the transcript leaves them out. */
  hiddenBlocks: ReadonlySet<string>;
}

type TurnFact = { id: string; text: string; arg?: unknown };

const EMPTY_FACTS: TurnFact[] = [];

function sameArray<T>(a: readonly T[], b: readonly T[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function sameCalls(a: readonly ToolCall[], b: readonly ToolCall[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    const x = a[i];
    const y = b[i];
    if (
      x.id !== y.id ||
      x.name !== y.name ||
      x.state !== y.state ||
      x.output !== y.output ||
      x.arguments !== y.arguments ||
      !sameArray(x.ui_blocks, y.ui_blocks)
    ) {
      return false;
    }
  }
  return true;
}

function sameRow(a: TranscriptRow, b: TranscriptRow): boolean {
  if (a === b) return true;
  if (a.kind !== b.kind || a.id !== b.id) return false;
  switch (a.kind) {
    case "user":
    case "text":
    case "thinking":
      return a.text === (b as typeof a).text;
    case "tools":
      return sameCalls(a.calls, (b as typeof a).calls);
    case "blocks":
      return sameArray(a.blocks, (b as typeof a).blocks);
  }
}

function sameFacts(a: readonly TurnFact[], b: readonly TurnFact[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i].id !== b[i].id || a[i].text !== b[i].text) return false;
    if (!Object.is(a[i].arg, b[i].arg)) {
      if (
        typeof a[i].arg !== "object" ||
        a[i].arg === null ||
        typeof b[i].arg !== "object" ||
        b[i].arg === null ||
        JSON.stringify(a[i].arg) !== JSON.stringify(b[i].arg)
      ) {
        return false;
      }
    }
  }
  return true;
}

export function Transcript(p: TranscriptProps) {
  const scroller = useRef<HTMLDivElement>(null);
  const atEnd = useRef(true);
  const handlers = useRef(p);
  handlers.current = p;

  const onFact = useCallback((id: string, arg: unknown) => handlers.current.onFact(id, arg), []);
  const onCite = useCallback((cite: Cite) => handlers.current.onCite(cite), []);
  const onPathFn = useCallback((path: string) => handlers.current.onPath?.(path), []);
  const onPath: OpenPath = p.onPath ? onPathFn : null;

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
        {p.turns.map((turn) => (
          <TurnBlock
            key={turn.key}
            turn={turn}
            elapsed={turn.open ? p.elapsed : 0}
            duration={p.durations[turn.key]}
            facts={turn.open ? EMPTY_FACTS : p.factsOf(turn)}
            footOf={p.footOf}
            onFact={onFact}
            onCite={onCite}
            cited={p.cited}
            onPath={onPath}
            hiddenBlocks={p.hiddenBlocks}
          />
        ))}
      </div>
    </div>
  );
}

interface TurnBlockProps {
  turn: TurnView;
  elapsed: number;
  duration: number | undefined;
  facts: TurnFact[];
  footOf: (turn: TurnView) => ReactNode;
  onFact: (id: string, arg: unknown) => void;
  onCite: (cite: Cite) => void;
  cited: ReadonlySet<string>;
  onPath: OpenPath;
  hiddenBlocks: ReadonlySet<string>;
}

function turnBlockEqual(a: TurnBlockProps, b: TurnBlockProps): boolean {
  if (
    a.elapsed !== b.elapsed ||
    a.duration !== b.duration ||
    a.footOf !== b.footOf ||
    a.onFact !== b.onFact ||
    a.onCite !== b.onCite ||
    a.cited !== b.cited ||
    a.onPath !== b.onPath ||
    a.hiddenBlocks !== b.hiddenBlocks ||
    a.turn.open !== b.turn.open ||
    a.turn.index !== b.turn.index ||
    a.turn.key !== b.turn.key ||
    a.turn.tools !== b.turn.tools ||
    a.turn.rows.length !== b.turn.rows.length ||
    !sameFacts(a.facts, b.facts)
  ) {
    return false;
  }
  for (let i = 0; i < a.turn.rows.length; i++) {
    if (!sameRow(a.turn.rows[i], b.turn.rows[i])) return false;
  }
  return true;
}

const TurnBlock = memo(function TurnBlock({
  turn,
  elapsed,
  duration,
  facts,
  footOf,
  onFact,
  onCite,
  cited,
  onPath,
  hiddenBlocks,
}: TurnBlockProps) {
  const last = turn.rows[turn.rows.length - 1];
  const groups = turn.rows.filter((r) => r.kind === "tools").length;
  return (
    <>
      {turn.rows.map((row) => {
        const isLast = row === last;
        if (row.kind === "tools") {
          const live = turn.open && (isLast || row.calls.some((c) => c.state === "running" || c.state === "waiting"));
          const time = live ? elapsed : groups === 1 ? duration : undefined;
          return <WorkGroup key={row.id} calls={row.calls} live={live} time={time} onCite={onCite} cited={cited} />;
        }
        return (
          <Row
            key={row.id}
            row={row}
            onPath={onPath}
            onCite={onCite}
            cited={cited}
            hiddenBlocks={hiddenBlocks}
            caret={turn.open && isLast && row.kind === "text"}
          />
        );
      })}
      {turn.open && last?.kind === "user" && (
        <div className="work live">
          <span className="work-head still"><Ring />Working <span className="num">{formatDuration(elapsed)}</span></span>
        </div>
      )}
      {!turn.open && <TurnFoot turn={turn} facts={facts} footOf={footOf} onFact={onFact} duration={duration} />}
    </>
  );
}, turnBlockEqual);

interface RowProps {
  row: Exclude<TranscriptRow, { kind: "tools" }>;
  onPath: OpenPath;
  onCite: (cite: Cite) => void;
  cited: ReadonlySet<string>;
  hiddenBlocks: ReadonlySet<string>;
  caret: boolean;
}

function rowEqual(a: RowProps, b: RowProps): boolean {
  if (a.caret !== b.caret || !sameRow(a.row, b.row)) return false;
  if (a.row.kind === "text") return a.onPath === b.onPath;
  if (a.row.kind === "blocks") {
    return a.hiddenBlocks === b.hiddenBlocks && a.cited === b.cited && a.onCite === b.onCite;
  }
  return true;
}

const Row = memo(function Row({ row, onPath, onCite, cited, hiddenBlocks, caret }: RowProps) {
  switch (row.kind) {
    case "user":
      return <div className="msg-user">{row.text}</div>;
    case "text":
      return <Markdown source={row.text} onPath={onPath} caret={caret} />;
    case "thinking":
      return <Thinking text={row.text} />;
    case "blocks":
      return <>{row.blocks.filter((b) => !hiddenBlocks.has(b.kind)).map((b, i) => <UiBlockView key={i} block={b} onCite={onCite} cited={cited} />)}</>;
  }
}, rowEqual);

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

interface WorkGroupProps {
  calls: ToolCall[];
  live: boolean;
  time: number | undefined;
  onCite: (c: Cite) => void;
  cited: ReadonlySet<string>;
}

/** The tool calls of one stretch, folded into one line. */
const WorkGroup = memo(function WorkGroup({ calls, live, time, onCite, cited }: WorkGroupProps) {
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
                    {diff && diff.added !== undefined && diff.removed !== undefined ? (
                      <DiffCount added={diff.added} removed={diff.removed} />
                    ) : c.state === "running" && !live ? (
                      "stopped"
                    ) : (
                      CALL_STATE[c.state]
                    )}
                  </span>
                </button>
                {isOpen && (
                  <div className="tool-body">
                    {diff && diff.path && diff.added !== undefined && diff.removed !== undefined && diff.hunks.length > 0 && (
                      <div className="file"><DiffLines path={diff.path} hunks={diff.hunks} onCite={onCite} cited={cited} limit={200} cut={diff.cut} /></div>
                    )}
                    {diff && (!diff.path || diff.added === undefined || diff.removed === undefined || diff.hunks.length === 0) && (
                      <pre className="log">
                        {diff.text || c.output}
                        {diff.cut ? "\n[cut]" : ""}
                      </pre>
                    )}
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
}, (a, b) => a.live === b.live && a.time === b.time && a.onCite === b.onCite && a.cited === b.cited && sameCalls(a.calls, b.calls));

/** One quiet line at the end of each finished turn. A product can add its facts and its controls. */
function TurnFoot({
  turn,
  facts,
  footOf,
  onFact,
  duration,
}: {
  turn: TurnView;
  facts: TurnFact[];
  footOf: (turn: TurnView) => ReactNode;
  onFact: (id: string, arg: unknown) => void;
  duration: number | undefined;
}) {
  return (
    <div className="turn-foot">
      <span>Turn <span className="num">{turn.index}</span></span>
      {duration !== undefined && <><span className="sep" /><span className="num">{formatDuration(duration)}</span></>}
      {facts.map((f) => (
        <span key={f.id} className="foot-part">
          <span className="sep" />
          <button type="button" className="tbtn" onClick={() => onFact(f.id, f.arg)}>{f.text}</button>
        </span>
      ))}
      {footOf(turn)}
    </div>
  );
}

/** A UI block of a tool result. A kind that the client does not know draws its text. */
export function UiBlockView({ block, onCite, cited }: { block: UiBlock; onCite?: (cite: Cite) => void; cited?: ReadonlySet<string> }) {
  switch (block.kind) {
    case "diff":
      if (!block.path || block.added === undefined || block.removed === undefined || block.hunks.length === 0) {
        return (
          <pre className="log">
            {block.text}
            {block.cut ? "\n[cut]" : ""}
          </pre>
        );
      }
      return (
        <div className="file block-file">
          <div className="file-head still">
            <span className="p"><bdi>{block.path}</bdi></span>
            {block.added !== undefined && block.removed !== undefined && (
              <span className="c"><DiffCount added={block.added} removed={block.removed} /></span>
            )}
          </div>
          <DiffLines path={block.path} hunks={block.hunks} onCite={onCite} cited={cited} limit={200} cut={block.cut} />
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
    case "code_trace": {
      if (block.cut || !Array.isArray(block.calls)) {
        return <div className="prose"><p>{block.text}</p></div>;
      }
      return (
        <details className="code-trace">
          <summary className="mono">Code Mode · {block.text}</summary>
          {block.calls.length > 0 && (
            <ul className="code-trace-list">
              {block.calls.map((c) => (
                <li key={c.name} className="mono">
                  <span>{c.name}{c.count > 1 ? ` ×${c.count}` : ""}</span>
                  <span>{c.error > 0 ? `${c.ok} ok, ${c.error} err` : "ok"} · {c.ms} ms</span>
                </li>
              ))}
            </ul>
          )}
        </details>
      );
    }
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
    case "ui": {
      const fallback = resolveUiFallbackText(block.block, block.text);
      const parsed = block.cut ? null : parseUiChatBlock(block.version, block.block);
      if (parsed) return <DeclarativeBlockView block={parsed} fallbackText={fallback} />;
      return <div className="prose"><p>{fallback}</p></div>;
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
