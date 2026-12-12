// The Usage page of Settings: the context of the open thread, and the
// activity of the last 7 days. It shows only what the snapshot holds.

import { formatContext } from "../lib/models";
import type { ContextUse, WeekUse } from "../lib/usage";
import { ProviderIcon, providerOf } from "./providerIcons";

interface UsageProps {
  /** The open thread. Null: no thread is open. */
  session: { title: string; context: ContextUse | null } | null;
  week: WeekUse;
  /** The name of a model for a person, from its ref. */
  nameOf: (ref: string) => string;
}

export function Usage({ session, week, nameOf }: UsageProps) {
  const context = session?.context ?? null;
  const moving = [week.running && `${week.running} running`, week.waiting && `${week.waiting} waiting for you`].filter(Boolean).join(" · ");
  return (
    <section className="usage" aria-label="Usage">
      <div className="um-pair">
        <div className="um">
          <div className="um-l">Context of this thread</div>
          <p className="um-v num">{context ? <>{context.percent}<small>%</small></> : "—"}</p>
          <p className="um-s">{session ? session.title : "No thread is open."}</p>
          <div className="bar"><i style={{ width: `${context?.percent ?? 0}%` }} /></div>
          <div className="um-f num">
            <span>{context ? `${formatContext(context.tokens)} used` : "Not known yet"}</span>
            {context && <span>{formatContext(context.window)} window</span>}
          </div>
        </div>
        <div className="um">
          <div className="um-l">This week</div>
          <p className="um-v num">{week.threads}<small> {week.threads === 1 ? "thread" : "threads"}</small></p>
          <p className="um-s">{moving || "No thread is in work now."}</p>
          <div className="um-f num">
            <span>The last 7 days</span>
            <span>{week.models.length} {week.models.length === 1 ? "model" : "models"}</span>
          </div>
        </div>
      </div>
      <h3 className="s-sub">Threads by model, the last 7 days</h3>
      {week.models.length === 0 ? (
        <p className="s-note">No thread had activity in the last 7 days.</p>
      ) : (
        <table className="tbl">
          <tbody>
            {week.models.map((m) => (
              <tr key={m.model}>
                <td><span><ProviderIcon id={providerOf(m.model)} />{nameOf(m.model)}</span></td>
                <td className="num">{m.threads} {m.threads === 1 ? "thread" : "threads"}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
      <p className="s-note">The server does not send token totals or cost to this app yet. This page shows the facts that the app has.</p>
    </section>
  );
}
