import { useEffect, useState } from "react";
import { DiffCount, DiffLines } from "../../shell/DiffLines";
import { Icon } from "../../shell/icons";
import type { InspectorDetailProps } from "../../shell/regions";
import { SCOPES, useChanges, type Scope } from "./changes";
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
  const [open, setOpen] = useState<Record<string, boolean>>(given.file ? { [given.file]: true } : {});
  const [message, setMessage] = useState<string | null>(null);
  const [busy, setBusy] = useState<"commit" | "push" | null>(null);
  const [commit, setCommit] = useState<string | null>(null);
  const [pushed, setPushed] = useState(false);
  const [note, setNote] = useState<string | null>(null);

  useEffect(() => {
    if (given.scope) setScope(given.scope);
    if (given.file) setOpen((o) => ({ ...o, [given.file!]: true }));
  }, [given.scope, given.turn, given.file]);

  const facts = workspaceOf(api.state, api.thread);
  const { files, error, reload } = useChanges(api, scope, given.turn);
  const uncommitted = scope === "uncommitted" ? files : null;
  const draft = message ?? draftCommitMessage(uncommitted ?? []);
  const cwd = facts?.cwd;

  const doCommit = async () => {
    if (!cwd || !draft.trim() || !uncommitted?.length) return;
    setBusy("commit");
    try {
      const sha = (await api.bridge.gitCommit(cwd, draft.trim(), uncommitted.map((file) => file.path))).slice(0, 7);
      setCommit(sha);
      setPushed(false);
      setMessage(null);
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
      await api.bridge.gitPush(cwd);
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

  const canCommit = !!uncommitted?.length && !!draft.trim() && busy === null;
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
        {error && <div className="mp-empty del">{error}</div>}
        {!error && files === null && <div className="mp-empty">Reading the changes</div>}
        {!error && files?.length === 0 && <div className="mp-empty">Nothing to show for this scope.{commit && scope !== "branch" && <><br />The commit is on the branch.</>}</div>}
        {files?.map((f, i) => {
          const shown = open[f.path] ?? i < 2;
          return (
            <div key={f.path} className="file">
              <button type="button" className="file-head" aria-expanded={shown} onClick={() => setOpen((o) => ({ ...o, [f.path]: !shown }))}>
                <Icon name="chevR" small className="chev" />
                <span className="st">{STATUS_LETTER[f.status]}</span>
                <span className="p"><bdi>{f.path}</bdi></span>
                <span className="c"><DiffCount added={f.added} removed={f.removed} /></span>
              </button>
              {shown && <DiffLines path={f.path} hunks={f.hunks} onCite={api.cite} cited={api.cited} />}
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
            placeholder={scope !== "uncommitted" ? "Switch to Uncommitted to commit" : uncommitted?.length ? "Commit message" : "Nothing to commit"}
            aria-label="Commit message"
            disabled={!uncommitted?.length}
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
