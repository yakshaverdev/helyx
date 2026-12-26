import { useEffect, useState } from "react";
import { DiffCount, DiffLines } from "../../../../clients/desktop/src/shell/DiffLines";
import { Icon } from "../../../../clients/desktop/src/shell/icons";
import type { InspectorDetailProps } from "../../../../clients/desktop/src/shell/regions";
import { SCOPES, useChanges, type Scope } from "./changes";
import { gitCommit, gitPush } from "./ops";
import { STATUS_LETTER, draftCommitMessage, workspaceOf } from "./workspace";

/** What opens the pane: a scope, the turn of the `This turn` scope, and a file to show open. */
export interface ChangesArg {
  scope?: Scope;
  turn?: string;
  file?: string;
}

/** The Changes pane: scope tabs, one sheet for each file, and the commit row. */
export function ChangesPane({ api, arg }: InspectorDetailProps) {
  const given = (arg ?? {}) as ChangesArg;
  const [scope, setScope] = useState<Scope>(given.scope ?? api.pref<Scope>("code.reviewScope"));
  const [open, setOpen] = useState<Map<string, boolean>>(() => (given.file ? new Map([[given.file, true]]) : new Map()));
  const [picked, setPicked] = useState<Map<string, boolean>>(() => new Map());
  const [message, setMessage] = useState<string | null>(null);
  const [busy, setBusy] = useState<"commit" | "push" | null>(null);
  const [commit, setCommit] = useState<string | null>(null);
  const [pushed, setPushed] = useState(false);
  const [note, setNote] = useState<string | null>(null);

  useEffect(() => {
    if (given.scope) setScope(given.scope);
    if (given.file) {
      setOpen((o) => {
        const next = new Map(o);
        next.set(given.file!, true);
        return next;
      });
    }
  }, [given.scope, given.turn, given.file]);

  const facts = workspaceOf(api.state, api.thread);
  const { files, truncated, error, reload } = useChanges(api, scope, given.turn);
  const uncommitted = scope === "uncommitted" ? files : null;
  // Only include files whose diff is complete and visible by default. If the
  // server truncated the diff, or a file is untracked / has no shown hunks,
  // require explicit selection so unseen changes are never committed blindly.
  const isSelected = (file: { path: string; status: string; hunks: unknown[] }) =>
    picked.get(file.path) ?? (!truncated && file.status !== "untracked" && file.hunks.length > 0);
  const chosen = uncommitted ? uncommitted.filter(isSelected) : [];
  const draft = message ?? draftCommitMessage(chosen.length ? chosen : uncommitted ?? []);
  const cwd = facts?.cwd;

  const doCommit = async () => {
    if (!cwd || !draft.trim() || !chosen.length) return;
    setBusy("commit");
    try {
      const sha = (await gitCommit(api.bridge, cwd, draft.trim(), chosen.map((file) => file.path))).slice(0, 7);
      setCommit(sha);
      setPushed(false);
      setMessage(null);
      setPicked(new Map());
      setNote(null);
      reload();
      api.toast(`Committed as ${sha}`);
      if (api.pref<boolean>("code.pushAfterCommit")) await doPush();
    } catch (e) {
      setNote(`The commit failed: ${e instanceof Error ? e.message : String(e)}`);
    } finally {
      setBusy(null);
    }
  };

  const doPush = async () => {
    if (!cwd) return;
    setBusy("push");
    try {
      await gitPush(api.bridge, cwd);
      setPushed(true);
      setNote(null);
      api.toast(facts?.branch ? `Pushed ${facts.branch}` : "Pushed");
    } catch (e) {
      setNote(`The push failed: ${e instanceof Error ? e.message : String(e)}`);
    } finally {
      setBusy(null);
    }
  };

  if (!facts) return <div className="pane-body"><div className="mp-empty">This thread has no folder.</div></div>;

  const canCommit = chosen.length > 0 && !!draft.trim() && busy === null;
  const canPush = busy === null && !pushed && (commit !== null || (scope === "branch" && !!files?.length));

  return (
    <>
      <div className="tabs" role="tablist" aria-label="Scope">
        {SCOPES.map((s) => (
          <button key={s.value} type="button" role="tab" className="tab" aria-selected={scope === s.value} onClick={() => setScope(s.value)}>
            {s.label}
          </button>
        ))}
      </div>
      <div className="pane-body scroll">
        {truncated && (
          <div className="mp-empty">Diff truncated. All files are unselected by default — select the files you want to commit.</div>
        )}
        {error && <div className="mp-empty del">{error}</div>}
        {!error && files === null && <div className="mp-empty">Reading the changes</div>}
        {!error && files?.length === 0 && <div className="mp-empty">Nothing to show for this scope.{commit && scope !== "branch" && <><br />The commit is on the branch.</>}</div>}
        {files?.map((f, i) => {
          const shown = open.get(f.path) ?? i < 2;
          const checked = isSelected(f);
          return (
            <div key={f.path} className="file">
              <div className="file-row">
                {scope === "uncommitted" && (
                  <input
                    type="checkbox"
                    className="file-pick"
                    checked={checked}
                    aria-label={`Include ${f.path} in commit`}
                    onChange={(e) =>
                      setPicked((p) => {
                        const next = new Map(p);
                        next.set(f.path, e.target.checked);
                        return next;
                      })
                    }
                  />
                )}
                <button
                  type="button"
                  className="file-head"
                  aria-expanded={shown}
                  onClick={() =>
                    setOpen((o) => {
                      const next = new Map(o);
                      next.set(f.path, !shown);
                      return next;
                    })
                  }
                >
                  <Icon name="chevR" small className="chev" />
                  <span className="st">{STATUS_LETTER[f.status]}</span>
                  <span className="p"><bdi>{f.path}</bdi></span>
                  {f.added !== null && f.removed !== null && (
                    <span className="c"><DiffCount added={f.added} removed={f.removed} /></span>
                  )}
                </button>
              </div>
              {shown &&
                (f.hunks.length > 0 ? (
                  <DiffLines path={f.path} hunks={f.hunks} onCite={api.cite} cited={api.cited} cut={f.cut} />
                ) : (
                  <div className="mp-empty">
                    {f.status === "untracked"
                      ? "Untracked file. Check the box to include it in the commit."
                      : "Diff not shown (binary or truncated). Check the box to include it in the commit."}
                  </div>
                ))}
            </div>
          );
        })}
      </div>
      <div className="pane-foot">
        <label className="field">
          <input
            value={draft}
            onChange={(e) => setMessage(e.target.value)}
            onKeyDown={(e) => e.key === "Enter" && (e.metaKey || e.ctrlKey) && canCommit && void doCommit()}
            placeholder={scope !== "uncommitted" ? "Switch to Uncommitted to commit" : chosen.length ? "Commit message" : uncommitted?.length ? "Select files to commit" : "Nothing to commit"}
            aria-label="Commit message"
            disabled={!chosen.length}
            spellCheck={false}
          />
        </label>
        <button type="button" className="btn ink" disabled={!canCommit} onClick={() => void doCommit()}>
          {busy === "commit" ? "Committing" : "Commit"}
        </button>
        <button type="button" className="btn quiet" disabled={!canPush} onClick={() => void doPush()}>
          {busy === "push" ? "Pushing" : pushed ? "Pushed" : "Push"}
        </button>
        {(note || commit) && (
          <span className="note">
            {note ?? (
              <>
                <span className="mono">{commit}</span>
                {facts.branch && <> on <span className="mono">{facts.branch}</span></>}
                {pushed ? ", pushed" : ", not pushed"}
              </>
            )}
          </span>
        )}
      </div>
    </>
  );
}
