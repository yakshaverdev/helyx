// The Inspector: the right side of a thread. A docked rail of cards is the
// index: `Server` and `Usage` from the shell, and one card for each
// contribution that has a value. A pane in the same column is the detail.
// The two are never open together.

import { useEffect, type ReactNode } from "react";
import { formatContext } from "../lib/models";
import type { ContextUse } from "../lib/usage";
import { DiffCount } from "./DiffLines";
import { Icon } from "./icons";
import type { CardBody, DetailSchema, InspectorContribution, InspectorSummary, ShellApi, TurnFoot } from "./regions";
import { safely } from "./regions";
import { ServerMark, serverName, serverPlace, serverState, type ServerChoice } from "./ServerMenu";
import { Checklist } from "./Transcript";
import { Guard, IconButton, Ring } from "./ui";

/**
 * Runs the summary hook of one contribution and gives its value to the shell.
 * It draws nothing. A hook that fails gives no value, so its card is not drawn.
 */
function Probe({ contribution, api, onSummary }: { contribution: InspectorContribution; api: ShellApi; onSummary: (id: string, summary: InspectorSummary | null) => void }) {
  const summary = contribution.useSummary!(api);
  const key = JSON.stringify(summary);
  useEffect(() => {
    onSummary(contribution.id, summary);
    // `key` is the value of `summary`.
  }, [contribution.id, key]);
  return null;
}

/**
 * Runs the turn hook of one contribution and gives its control to the shell.
 * It draws nothing. The control goes away with the probe.
 */
function FootProbe({ contribution, api, onTurnFoot }: { contribution: InspectorContribution; api: ShellApi; onTurnFoot: (id: string, foot: TurnFoot | null) => void }) {
  const foot = contribution.useTurnFoot!(api);
  useEffect(() => {
    onTurnFoot(contribution.id, foot);
    return () => onTurnFoot(contribution.id, null);
  }, [contribution.id, foot]);
  return null;
}

interface ProbesProps {
  contributions: InspectorContribution[];
  api: ShellApi;
  bundleKey?: string | null;
  onSummary: (id: string, summary: InspectorSummary | null) => void;
  onTurnFoot: (id: string, foot: TurnFoot | null) => void;
}

export function InspectorProbes({ contributions, api, bundleKey = null, onSummary, onTurnFoot }: ProbesProps) {
  const bKey = bundleKey ?? "static";
  return (
    <>
      {contributions.filter((c) => c.useTurnFoot).map((c) => (
        <Guard key={`${bKey}:foot:${c.id}:${api.thread?.session}`} silent onError={() => onTurnFoot(c.id, null)}>
          <FootProbe contribution={c} api={api} onTurnFoot={onTurnFoot} />
        </Guard>
      ))}
      {contributions.filter((c) => c.useSummary).map((c) => (
        <Guard key={`${bKey}:${c.id}:${api.thread?.session}`} silent onError={() => onSummary(c.id, null)}>
          <Probe contribution={c} api={api} onSummary={onSummary} />
        </Guard>
      ))}
    </>
  );
}

export interface InspectorRow {
  contribution: InspectorContribution;
  summary: InspectorSummary;
}

export function SummaryValue({ summary }: { summary: InspectorSummary }) {
  return (
    <>
      {summary.live && <Ring />}
      {summary.added !== undefined && <DiffCount added={summary.added} removed={summary.removed ?? 0} />}
      {summary.text && <span className="num">{summary.text}</span>}
    </>
  );
}

/** The body of a card, from its data. */
function Body({ body, onOpen }: { body: CardBody; onOpen: (() => void) | null }) {
  switch (body.kind) {
    case "facts":
      return (
        <dl className="kv">
          {body.facts.map((f) => (
            <div key={f.label}>
              <dt>{f.label}</dt>
              <dd className={f.mono ? "mono" : undefined} title={f.value}>{f.value}</dd>
            </div>
          ))}
        </dl>
      );
    case "files":
      return (
        <>
          {body.files.map((f) => (
            <button key={f.path} type="button" className="frow" title={f.path} disabled={!onOpen} onClick={() => onOpen?.()}>
              <span>&lrm;{f.path}</span>
              {f.added !== null && f.removed !== null && (
                <span className="ds"><DiffCount added={f.added} removed={f.removed} /></span>
              )}
            </button>
          ))}
          {!!body.more && <p className="card-more num">and {body.more} more</p>}
          {body.action && onOpen && <button type="button" className="btn quiet sm" onClick={onOpen}>{body.action}</button>}
        </>
      );
    case "steps":
      return (
        <>
          {body.items.map((item, i) => (
            <div key={i} className={`step ${item.state === "done" ? "done" : item.state === "current" ? "cur" : ""}`}>
              <span className="g">{item.state === "done" ? <Icon name="check" small /> : item.state === "current" ? <Ring /> : <span className="o" />}</span>
              <span>{item.text}</span>
            </div>
          ))}
        </>
      );
    case "lines":
      return (
        <>
          {body.lines.map((line, i) => (
            <div key={i} className={`cline ${line.live ? "live" : ""}`}>
              <span className={line.mono ? "mono" : undefined} title={line.text}>{line.text}</span>
              {line.live ? <Ring /> : line.state && <span className="q">{line.state}</span>}
            </div>
          ))}
        </>
      );
  }
}

function Card({ icon, label, value, onOpen, children }: { icon: Parameters<typeof Icon>[0]["name"]; label: string; value?: ReactNode; onOpen?: () => void; children?: ReactNode }) {
  const head = (
    <>
      <Icon name={icon} small />
      {label}
      {value && <span className="r">{value}</span>}
    </>
  );
  return (
    <section className="card" aria-label={label}>
      {onOpen ? <button type="button" className="card-h" onClick={onOpen}>{head}</button> : <div className="card-h">{head}</div>}
      {children}
    </section>
  );
}

interface InspectorRailProps {
  /** One row for each contribution that has a value. */
  rows: InspectorRow[];
  server: Pick<ServerChoice, "active" | "status">;
  /** The context of the thread. Null: the server did not say. */
  context: ContextUse | null;
  onOpen: (id: string) => void;
  onUsage: () => void;
}

/** The index: a docked column in `shell` tone, with cards in `stage` tone. It is never an empty column. */
export function InspectorRail({ rows, server, context, onOpen, onUsage }: InspectorRailProps) {
  return (
    <aside className="rail scroll" aria-label="Inspector">
      <Card icon="server" label="Server" value={serverState(server.status)}>
        <div className="srv-pill">
          <ServerMark active={server.active} status={server.status} />
          <b>{serverName(server.active)}</b>
          <span className="q">{serverPlace(server.active)}</span>
        </div>
      </Card>
      {rows.map(({ contribution: c, summary }) => {
        const open = c.detail ? () => onOpen(c.id) : null;
        return (
          <Card key={c.id} icon={c.icon} label={c.label} value={(summary.live || summary.added !== undefined || summary.text) && <SummaryValue summary={summary} />} onOpen={open ?? undefined}>
            {summary.card && <Body body={summary.card} onOpen={open} />}
          </Card>
        );
      })}
      <Card icon="chart" label="Usage" value={context ? `${context.percent}%` : undefined}>
        {context && <div className="bar"><i style={{ width: `${context.percent}%` }} /></div>}
        <div className="use num">
          <span>{context ? `Context ${context.percent}% of ${formatContext(context.window)}` : "The context is not known yet"}</span>
          <button type="button" onClick={onUsage}>This week</button>
        </div>
      </Card>
    </aside>
  );
}

function SchemaDetail({ schema, api }: { schema: DetailSchema; api: ShellApi }) {
  if (schema.kind === "checklist") {
    return (
      <div className="pane-body scroll">
        <Checklist items={safely(() => schema.items(api), [])} live={!!api.view?.turn} />
      </div>
    );
  }
  if (schema.kind === "log") {
    const stop = schema.stop;
    const live = schema.live ? safely(() => schema.live!(api), false) : false;
    return (
      <div className="pane-body scroll">
        <pre className="log">{safely(() => schema.text(api), "")}</pre>
        {live && stop && <button type="button" className="btn quiet" onClick={() => api.run(stop.command)}>{stop.label}</button>}
      </div>
    );
  }
  const sheets = safely(() => schema.sheets(api), []);
  return (
    <div className="pane-body scroll">
      {sheets.length === 0 && <div className="mp-empty">{schema.empty}</div>}
      {sheets.map((s, i) => (
        <div key={i} className="sub">
          <div className="sub-top">
            <b>{s.title}</b>
            {s.live ? <span className="move agent"><Ring />{s.state}</span> : s.state && <span className="sub-state">{s.state}</span>}
          </div>
          {s.body && <p>{s.body}</p>}
        </div>
      ))}
    </div>
  );
}

/** The detail: a pane in the shell tone. Close, or Esc, goes back to the rail. */
export function InspectorPane({ contribution, arg, summary, api, bundleKey = null, onClose }: { contribution: InspectorContribution; arg: unknown; summary: InspectorSummary | null; api: ShellApi; bundleKey?: string | null; onClose: () => void }) {
  const title = contribution.title ? safely(() => contribution.title!(arg), contribution.label) : contribution.label;
  const subtitle = contribution.subtitle ? safely(() => contribution.subtitle!(arg), null) : null;
  const Detail = contribution.detail;
  if (!Detail) return null;
  return (
    <aside className="pane fresh" aria-label={title}>
      <div className="pane-head">
        <h2>{title}</h2>
        <span className="sum">{subtitle ? <span className="mono">{subtitle}</span> : summary && <SummaryValue summary={summary} />}</span>
        <IconButton icon="x" label="Close" shortcut="esc" onClick={onClose} />
      </div>
      <Guard key={`${bundleKey ?? "static"}:${contribution.id}:${api.thread?.session}`} fallback={<div className="pane-body"><div className="mp-empty">This view failed. The thread is not affected.</div></div>}>
        {"kind" in Detail ? <SchemaDetail schema={Detail} api={api} /> : <Detail api={api} arg={arg} />}
      </Guard>
    </aside>
  );
}
