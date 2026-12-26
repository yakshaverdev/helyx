// The diffs of the Changes pane, by scope. One request serves the card row
// and the pane: a diff of the same folder, scope, and transcript state is
// fetched once.

import { useCallback, useEffect, useState } from "react";
import type { Bridge } from "../../../../clients/desktop/src/lib/bridge";
import type { TurnView } from "../../../../clients/desktop/src/lib/turns";
import type { ShellApi } from "../../../../clients/desktop/src/shell/regions";
import { assignCheckpoints } from "./checkpoints";
import { checkpointsDiff, checkpointsList, gitDiff } from "./ops";
import { filesOfDiffText, filesOfGitDiff, turnFiles, workspaceOf, type ChangedFile } from "./workspace";

export type Scope = "turn" | "uncommitted" | "branch";

export const SCOPES: { value: Scope; label: string }[] = [
  { value: "turn", label: "This turn" },
  { value: "uncommitted", label: "Uncommitted" },
  { value: "branch", label: "Branch" },
];

interface DiffResult {
  files: ChangedFile[];
  truncated: boolean;
}

const cache = new Map<string, Promise<DiffResult>>();
const CACHE_SIZE = 12;

function once(key: string, load: () => Promise<DiffResult>): Promise<DiffResult> {
  let hit = cache.get(key);
  if (!hit) {
    hit = load();
    cache.set(key, hit);
    hit.catch(() => cache.delete(key));
    if (cache.size > CACHE_SIZE) cache.delete(cache.keys().next().value!);
  }
  return hit;
}

/** Drops the diffs of a folder: its files changed by a commit. */
export function forget(cwd: string): void {
  for (const key of [...cache.keys()]) if (key.startsWith(cwd + "|")) cache.delete(key);
}

/**
 * The diff of one turn. With the checkpoints of this turn and of the turn
 * before, it is the diff between the two. Else it is the diff blocks that the
 * tool calls of the turn gave.
 */
async function turnDiff(bridge: Bridge, session: string, turns: TurnView[], turn: TurnView): Promise<DiffResult> {
  const list = await checkpointsList(bridge, session).catch(() => []);
  const found = assignCheckpoints(turns, list).get(turn.key);
  if (found?.previous) {
    const { diff, truncated } = await checkpointsDiff(bridge, session, found.previous.turn_id, found.checkpoint.turn_id);
    return { files: filesOfDiffText(diff), truncated };
  }
  return { files: turnFiles(turn), truncated: false };
}

export interface Changes {
  files: ChangedFile[] | null;
  truncated: boolean;
  error: string | null;
  reload: () => void;
}

/** The changed files of a scope for the current thread. `turnKey` names the turn of the `turn` scope. */
export function useChanges(api: ShellApi, scope: Scope, turnKey?: string): Changes {
  const [files, setFiles] = useState<ChangedFile[] | null>(null);
  const [truncated, setTruncated] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [nonce, setNonce] = useState(0);
  const facts = workspaceOf(api.state, api.thread);
  const cwd = facts?.cwd ?? null;
  const session = api.thread?.session ?? null;
  const turn = api.turns.find((t) => t.key === turnKey) ?? api.turns[api.turns.length - 1] ?? null;
  // The diff changes when the transcript does: after each message and each turn.
  const revision = `${api.view?.turn ? "run" : "idle"}:${api.view?.messages.length ?? 0}`;

  useEffect(() => {
    if (!cwd || !session) {
      setFiles(null);
      setTruncated(false);
      return;
    }
    setFiles(null);
    setTruncated(false);
    let live = true;
    const key = `${cwd}|${session}|${scope}|${scope === "turn" ? turn?.key : ""}|${revision}|${nonce}`;
    const load = (): Promise<DiffResult> =>
      scope === "turn"
        ? turn ? turnDiff(api.bridge, session, api.turns, turn) : Promise.resolve({ files: [], truncated: false })
        : gitDiff(api.bridge, cwd, scope).then((diff) => ({ files: filesOfGitDiff(diff), truncated: diff.truncated }));
    once(key, load).then(
      (res) => live && (setFiles(res.files), setTruncated(res.truncated), setError(null)),
      (e) => live && (setFiles([]), setTruncated(false), setError(String(e instanceof Error ? e.message : e))),
    );
    return () => {
      live = false;
    };
    // `api.turns` and `turn` change with `revision`.
  }, [api.bridge, cwd, session, scope, turn?.key, revision, nonce]);

  const reload = useCallback(() => {
    if (cwd) forget(cwd);
    setNonce((n) => n + 1);
  }, [cwd]);
  return { files, truncated, error, reload };
}
