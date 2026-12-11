// The Inspector: the right side of a thread. A floating card is the index,
// and a pane that pushes the stage is the detail. The two are never open
// together.

import { useEffect, useState } from "react";
import { DiffCount } from "./DiffLines";
import { Icon } from "./icons";
import type { DetailSchema, InspectorContribution, InspectorSummary, ShellApi } from "./regions";
import { safely } from "./regions";
import { Checklist } from "./Transcript";
import { Guard, IconButton, Ring } from "./ui";

/**
 * Runs the summary hook of one contribution and gives its value to the shell.
 * It draws nothing. A hook that fails gives no value, so its row is not drawn.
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

export function InspectorProbes({ contributions, api, onSummary }: { contributions: InspectorContribution[]; api: ShellApi; onSummary: (id: string, summary: InspectorSummary | null) => void }) {
  return (
    <>
      {contributions.filter((c) => c.useSummary).map((c) => (
        <Guard key={`${c.id}:${api.thread?.session}`} onError={() => onSummary(c.id, null)}>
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

/** The index: one row for each contribution that has a value. */
export function InspectorCard({ rows, onOpen }: { rows: InspectorRow[]; onOpen: (id: string) => void }) {
  const [open, setOpen] = useState(false);
  if (rows.length === 0) return null;
  return (
    <div className={`icard fresh ${open ? "open" : ""}`} role="group" aria-label="Inspector">
      {rows.map(({ contribution: c, summary }) => (
        <button key={c.id} type="button" className="irow" onClick={() => onOpen(c.id)}>
          <Icon name={c.icon} />
          <span>{c.label}</span>
          <span className={`v ${summary.live ? "agent" : ""}`}><SummaryValue summary={summary} /></span>
        </button>
      ))}
      {rows.length > 1 && (
        <button type="button" className="imore" onClick={() => setOpen(true)}>
          <span className="num">{rows.length - 1} more</span>
          <Icon name="chevD" small />
        </button>
      )}
    </div>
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

/** The detail: a pane in the shell tone. Close, or Esc, goes back to the card. */
export function InspectorPane({ contribution, arg, summary, api, onClose }: { contribution: InspectorContribution; arg: unknown; summary: InspectorSummary | null; api: ShellApi; onClose: () => void }) {
  const title = contribution.title ? safely(() => contribution.title!(arg), contribution.label) : contribution.label;
  const subtitle = contribution.subtitle ? safely(() => contribution.subtitle!(arg), null) : null;
  const Detail = contribution.detail;
  return (
    <aside className="pane fresh" aria-label={title}>
      <div className="pane-head">
        <h2>{title}</h2>
        <span className="sum">{subtitle ? <span className="mono">{subtitle}</span> : summary && <SummaryValue summary={summary} />}</span>
        <IconButton icon="x" label="Close" shortcut="esc" onClick={onClose} />
      </div>
      <Guard key={`${contribution.id}:${api.thread?.session}`} fallback={<div className="pane-body"><div className="mp-empty">This view failed. The thread is not affected.</div></div>}>
        {"kind" in Detail ? <SchemaDetail schema={Detail} api={api} /> : <Detail api={api} arg={arg} />}
      </Guard>
    </aside>
  );
}
