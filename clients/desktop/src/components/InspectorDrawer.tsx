import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { ArrowUpFromLine, FileText, GitCommitHorizontal, History, RefreshCw, RotateCcw, Search, Sparkles, X } from "lucide-react";
import type { Checkpoint, DiffScope, GitDiff, GitFile } from "../lib/types";
import { parseUnifiedDiff, type DiffFile } from "../lib/diff";
import { basename } from "../lib/inbox";
import type { DrawerTabProps, DrawerTabSlot, ShellApi } from "../shell/slots";
import { DiffView } from "./DiffView";
import { IconButton, Spinner } from "./ui";

interface DrawerProps {
  tabs: DrawerTabSlot[];
  active: string;
  onTab: (id: string) => void;
  onClose: () => void;
  api: ShellApi;
}

const MIN_W = 380;
const MAX_W = 720;

export function InspectorDrawer({ tabs, active, onTab, onClose, api }: DrawerProps) {
  const [width, setWidth] = useState(420);
  const drag = useRef<{ x: number; w: number } | null>(null);
  const tab = tabs.find((t) => t.id === active) ?? tabs[0];

  useEffect(() => {
    const move = (e: PointerEvent) => {
      if (!drag.current) return;
      setWidth(Math.min(MAX_W, Math.max(MIN_W, drag.current.w + drag.current.x - e.clientX)));
    };
    const up = () => (drag.current = null);
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
    return () => {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
    };
  }, []);

  if (!tab) return null;
  const Body = tab.render;
  return (
    <aside className="drawer" style={{ width }} aria-label={tab.label}>
      <div
        className="drawer-resize"
        role="separator"
        aria-orientation="vertical"
        aria-label="Resize drawer"
        onPointerDown={(e) => {
          e.preventDefault();
          drag.current = { x: e.clientX, w: width };
        }}
      />
      <div className="drawer-tabs" role="tablist">
        {tabs.map((t) => {
          const Icon = t.icon;
          return (
            <button key={t.id} type="button" role="tab" aria-selected={t.id === tab.id} className={`drawer-tab ${t.id === tab.id ? "is-active" : ""}`} title={`${t.label} (${t.shortcut})`} onClick={() => onTab(t.id)}>
              <Icon size={13} aria-hidden /> {t.label}
            </button>
          );
        })}
        <span className="spacer" />
        <IconButton icon={X} label="Close drawer" onClick={onClose} size={14} />
      </div>
      <div className="drawer-body">
        <Body api={api} />
      </div>
    </aside>
  );
}

const STATUS_LETTER: Record<GitFile["status"], string> = { added: "A", modified: "M", deleted: "D", untracked: "?" };

function useAsync<T>(load: () => Promise<T>, deps: unknown[]): { data: T | null; error: string | null; loading: boolean; reload: () => void } {
  const [data, setData] = useState<T | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [tick, setTick] = useState(0);
  useEffect(() => {
    let live = true;
    setLoading(true);
    setError(null);
    load().then(
      (d) => live && (setData(d), setLoading(false)),
      (e) => live && (setError(String(e)), setLoading(false)),
    );
    return () => {
      live = false;
    };
  }, [...deps, tick]);
  return { data, error, loading, reload: useCallback(() => setTick((t) => t + 1), []) };
}

/** A conventional commit message from the changed files: a first draft to edit. */
export function draftCommitMessage(files: { path: string }[]): string {
  if (!files.length) return "";
  const names = files.map((f) => basename(f.path));
  const tests = files.every((f) => /(^|\/)(test|tests|__tests__)\/|_test\.|\.test\./.test(f.path));
  const docs = files.every((f) => /\.(md|mdx|txt)$/.test(f.path));
  const type = tests ? "test" : docs ? "docs" : "feat";
  const dirs = new Set(files.map((f) => f.path.split("/").slice(-2, -1)[0]).filter(Boolean));
  const scope = dirs.size === 1 ? `(${[...dirs][0]})` : "";
  const list = names.length > 3 ? `${names.slice(0, 3).join(", ")} and ${names.length - 3} more` : names.join(", ");
  return `${type}${scope}: update ${list}`;
}

function emptyGitDiff(diff: string): GitDiff {
  const files = parseUnifiedDiff(diff);
  return { diff, truncated: false, files: files.map((f) => ({ path: f.path, status: "modified", added: f.added, removed: f.removed })) };
}

export function DiffTab({ api }: DrawerTabProps) {
  const [scope, setScope] = useState<DiffScope>("uncommitted");
  const [selected, setSelected] = useState<string | null>(null);
  const [filter, setFilter] = useState("");
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState<"commit" | "push" | null>(null);
  const [status, setStatus] = useState<string | null>(null);
  const turnEnded = api.view?.turn ? "running" : api.view?.messages.length;

  const { data, error, loading, reload } = useAsync<GitDiff | null>(async () => {
    if (!api.cwd) return null;
    if (scope !== "last_turn") return api.bridge.gitDiff(api.cwd, scope);
    if (!api.thread) return emptyGitDiff("");
    const [last] = await api.bridge.checkpointsList(api.thread.session);
    return last ? emptyGitDiff((await api.bridge.checkpointsDiff(api.thread.session, last.turn_id)).diff) : emptyGitDiff("");
  }, [api.cwd, scope, api.thread?.session, turnEnded]);

  const parsed = useMemo(() => new Map(parseUnifiedDiff(data?.diff ?? "").map((f) => [f.path, f])), [data]);
  const files = (data?.files ?? []).filter((f) => !filter || f.path.toLowerCase().includes(filter.toLowerCase()));
  const totals = (data?.files ?? []).reduce((t, f) => ({ a: t.a + (f.added ?? 0), r: t.r + (f.removed ?? 0) }), { a: 0, r: 0 });
  const shown: DiffFile[] = selected ? [parsed.get(selected)].filter((f): f is DiffFile => !!f) : files.map((f) => parsed.get(f.path)).filter((f): f is DiffFile => !!f);

  const commit = async () => {
    if (!api.cwd || !message.trim()) return;
    setBusy("commit");
    try {
      const sha = await api.bridge.gitCommit(api.cwd, message.trim());
      setStatus(`Committed ${sha.slice(0, 7)}`);
      setMessage("");
      reload();
    } catch (e) {
      setStatus(`Commit failed: ${String(e)}`);
    } finally {
      setBusy(null);
    }
  };

  const push = async () => {
    if (!api.cwd) return;
    setBusy("push");
    try {
      const out = await api.bridge.gitPush(api.cwd);
      setStatus(out.split("\n").pop() ?? "Pushed");
    } catch (e) {
      setStatus(`Push failed: ${String(e)}`);
    } finally {
      setBusy(null);
    }
  };

  if (!api.cwd) return <p className="drawer-empty">Choose a project to see its changes.</p>;

  return (
    <div className="diff-tab">
      <div className="drawer-toolbar">
        <div className="seg-control small" role="tablist" aria-label="Diff scope">
          {(["uncommitted", "branch", "last_turn"] as const).map((s) => (
            <button key={s} role="tab" aria-selected={scope === s} className={scope === s ? "is-active" : ""} onClick={() => (setScope(s), setSelected(null))}>
              {s === "uncommitted" ? "Uncommitted" : s === "branch" ? "Branch" : "Last Turn"}
            </button>
          ))}
        </div>
        <IconButton icon={RefreshCw} label="Refresh diff" shortcut="⌘R" size={14} onClick={reload} />
      </div>
      <div className="filter-row">
        <Search size={13} aria-hidden />
        <input className="bare-input" placeholder="Filter files" aria-label="Filter files" value={filter} onChange={(e) => setFilter(e.target.value)} />
        <span className="diff-stat mono"><span className="add">+{totals.a}</span> <span className="del">-{totals.r}</span></span>
      </div>
      <div className="drawer-scroll">
        {loading && !data ? (
          <div className="drawer-empty"><Spinner /> Loading diff…</div>
        ) : error ? (
          <p className="drawer-empty tone-error">{error}</p>
        ) : !files.length ? (
          <p className="drawer-empty">No changes.</p>
        ) : (
          <>
            <ul className="file-list">
              {files.map((f) => (
                <li key={f.path}>
                  <button type="button" className={`file-row ${selected === f.path ? "is-selected" : ""}`} onClick={() => setSelected(selected === f.path ? null : f.path)}>
                    <span className={`file-status st-${f.status}`}>{STATUS_LETTER[f.status]}</span>
                    <span className="file-path mono" title={f.path}>{f.path}</span>
                    {f.added !== null && <span className="diff-stat mono"><span className="add">+{f.added}</span> <span className="del">-{f.removed ?? 0}</span></span>}
                  </button>
                </li>
              ))}
            </ul>
            {shown.map((f) => (
              <section key={f.path} className="diff-file">
                <div className="diff-file-head mono">{f.path}</div>
                <DiffView path={f.path} hunks={f.hunks} onCite={api.cite} />
              </section>
            ))}
            {data?.truncated && <p className="drawer-empty">The server cut this diff.</p>}
          </>
        )}
      </div>
      <div className="git-bar">
        <div className="commit-row">
          <input className="text-input" placeholder="Commit message" aria-label="Commit message" value={message} onChange={(e) => setMessage(e.target.value)} onKeyDown={(e) => e.key === "Enter" && (e.metaKey || e.ctrlKey) && commit()} />
          <button type="button" className="ghost-btn" title="Draft a commit message from the changed files" onClick={() => setMessage(draftCommitMessage(data?.files ?? []))} disabled={!data?.files.length}>
            <Sparkles size={14} aria-hidden /> Draft
          </button>
        </div>
        <div className="commit-actions">
          {status && <span className="git-status muted small" role="status">{status}</span>}
          <span className="spacer" />
          <button type="button" className="ghost-btn" disabled={busy !== null} onClick={push}>
            {busy === "push" ? <Spinner size={13} /> : <ArrowUpFromLine size={14} aria-hidden />} Push
          </button>
          <button type="button" className="primary-btn" disabled={!message.trim() || busy !== null} onClick={commit}>
            {busy === "commit" ? <Spinner size={13} /> : <GitCommitHorizontal size={14} aria-hidden />} Commit
          </button>
        </div>
      </div>
    </div>
  );
}

export function CheckpointsTab({ api }: DrawerTabProps) {
  const session = api.thread?.session ?? null;
  const [selected, setSelected] = useState<string | null>(null);
  const [confirm, setConfirm] = useState(false);
  const [restoring, setRestoring] = useState(false);
  const list = useAsync<Checkpoint[]>(() => (session ? api.bridge.checkpointsList(session) : Promise.resolve([])), [session, api.view?.messages.length]);
  const diff = useAsync<string | null>(
    async () => (session && selected ? (await api.bridge.checkpointsDiff(session, selected)).diff : null),
    [session, selected],
  );
  const files = useMemo(() => parseUnifiedDiff(diff.data ?? ""), [diff.data]);

  if (!session) return <p className="drawer-empty">Open a thread to see its turn checkpoints.</p>;

  const restore = async () => {
    if (!selected) return;
    setRestoring(true);
    try {
      await api.bridge.checkpointsRestore(session, selected);
      api.toast("Files restored to the checkpoint");
      setConfirm(false);
    } catch (e) {
      api.toast(`Restore failed: ${String(e)}`);
    } finally {
      setRestoring(false);
    }
  };

  return (
    <div className="ckpt-tab">
      <div className="drawer-scroll">
        {list.loading && !list.data ? (
          <div className="drawer-empty"><Spinner /> Loading checkpoints…</div>
        ) : !list.data?.length ? (
          <p className="drawer-empty">No checkpoints yet. Helyx captures one at the start of each turn.</p>
        ) : (
          <ol className="timeline">
            {list.data.map((c) => (
              <li key={c.turn_id}>
                <button type="button" className={`timeline-row ${selected === c.turn_id ? "is-selected" : ""}`} onClick={() => (setSelected(c.turn_id), setConfirm(false))}>
                  <History size={13} aria-hidden />
                  <span className="timeline-label">{c.label ?? c.turn_id}</span>
                  <span className="muted small mono">{c.sha.slice(0, 7)}</span>
                  <time className="muted small">{new Date(c.created_at).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })}</time>
                </button>
              </li>
            ))}
          </ol>
        )}
        {selected && (
          <div className="ckpt-preview">
            <div className="drawer-subhead">Changes since this checkpoint</div>
            {diff.loading ? <div className="drawer-empty"><Spinner /></div> : files.length ? files.map((f) => (
              <section key={f.path} className="diff-file">
                <div className="diff-file-head mono">{f.path}</div>
                <DiffView path={f.path} hunks={f.hunks} onCite={api.cite} />
              </section>
            )) : <p className="drawer-empty">The work tree matches this checkpoint.</p>}
          </div>
        )}
      </div>
      {selected && (
        <div className="git-bar">
          {confirm ? (
            <div className="confirm" role="alertdialog" aria-label="Confirm restore">
              <p>Restore files to this checkpoint? Uncommitted changes since then are replaced.</p>
              <div className="commit-actions">
                <span className="spacer" />
                <button type="button" className="ghost-btn" onClick={() => setConfirm(false)}>Cancel</button>
                <button type="button" className="danger-btn" disabled={restoring} onClick={restore}>
                  {restoring ? <Spinner size={13} /> : <RotateCcw size={14} aria-hidden />} Restore files
                </button>
              </div>
            </div>
          ) : (
            <div className="commit-actions">
              <span className="spacer" />
              <button type="button" className="ghost-btn" onClick={() => setConfirm(true)}>
                <RotateCcw size={14} aria-hidden /> Restore…
              </button>
            </div>
          )}
        </div>
      )}
    </div>
  );
}

export function FilesTab({ api }: DrawerTabProps) {
  const [filter, setFilter] = useState("");
  const [selected, setSelected] = useState<string | null>(null);
  const { data, loading } = useAsync<GitDiff | null>(() => (api.cwd ? api.bridge.gitDiff(api.cwd, "uncommitted") : Promise.resolve(null)), [api.cwd]);
  const parsed = useMemo(() => new Map(parseUnifiedDiff(data?.diff ?? "").map((f) => [f.path, f])), [data]);
  const files = (data?.files ?? []).filter((f) => !filter || f.path.toLowerCase().includes(filter.toLowerCase()));
  const preview = selected ? parsed.get(selected) : null;

  if (!api.cwd) return <p className="drawer-empty">Choose a project to browse its files.</p>;

  return (
    <div className="files-tab">
      <div className="filter-row">
        <Search size={13} aria-hidden />
        <input className="bare-input" placeholder="Filter files" aria-label="Filter files" value={filter} onChange={(e) => setFilter(e.target.value)} />
      </div>
      <div className="drawer-scroll">
        <div className="drawer-subhead">Changed in {basename(api.cwd)}</div>
        {loading && !data ? <div className="drawer-empty"><Spinner /></div> : (
          <ul className="file-list">
            {files.map((f) => (
              <li key={f.path}>
                <button type="button" className={`file-row ${selected === f.path ? "is-selected" : ""}`} onClick={() => setSelected(f.path)}>
                  <FileText size={13} aria-hidden />
                  <span className="file-path mono">{f.path}</span>
                </button>
              </li>
            ))}
            {!files.length && <li className="drawer-empty">No files match.</li>}
          </ul>
        )}
        {preview && (
          <section className="diff-file">
            <div className="diff-file-head mono">
              {preview.path}
              <button type="button" className="ghost-btn small" onClick={() => api.cite(`@${preview.path} `)}>Cite file</button>
            </div>
            <DiffView path={preview.path} hunks={preview.hunks} onCite={api.cite} />
          </section>
        )}
        <p className="drawer-note muted small">The full project tree arrives with Helyx.Files.</p>
      </div>
    </div>
  );
}
