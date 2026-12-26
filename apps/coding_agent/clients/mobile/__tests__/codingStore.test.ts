// The state of Helyx Code on the phone: the changes of a thread, the commit
// and its push, and the restore of a checkpoint. The controller hears of the
// replies through the neutral store.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MOCK_LINK, createFakeMobileBridge } from "../../../../../clients/mobile/src/__tests__/fakeTransport";
import type { KeyValue } from "../../../../../clients/mobile/src/lib/secureStorage";
import { Store } from "../../../../../clients/mobile/src/lib/store";
import { EMPTY_SNAPSHOT, type Snapshot } from "../../../../../clients/mobile/src/lib/types";
import type { Thread } from "../../../../../clients/mobile/src/lib/attention";
import { CODING_OP_TIMEOUT_MARGIN_MS, CODING_OP_TIMEOUT_MS, codingOf, codingState, type DiffScope } from "../codingStore";
import { projectGrouping } from "../grouping";

const NOW_MS = 1_800_000_000_000;
const settle = (ms = 200) => vi.advanceTimersByTimeAsync(ms);
const diffFile = (path: string, added = 1) => ({ path, status: "modified" as const, added, removed: 0 });
const diffSnap = (send: number, diff: string, path: string, added = 1): Snapshot => ({
  ...EMPTY_SNAPSHOT,
  replies: [{ type: "custom", send, op: "git.diff", json: JSON.stringify({ diff, truncated: false, files: [diffFile(path, added)] }) }],
  outcomes: [{ send, outcome: { type: "ok" } }],
});
const diffChanges = (scope: DiffScope, diff: string, path: string, added = 1) => ({
  cwd: "/repo",
  scope,
  diff,
  truncated: false,
  files: [diffFile(path, added)],
});

async function connected() {
  const bridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
  let emitSnapshot: ((s: Snapshot) => void) | null = null;
  const origListen = bridge.addSnapshotListener.bind(bridge);
  vi.spyOn(bridge, "addSnapshotListener").mockImplementation((listener) => {
    emitSnapshot = listener;
    return origListen(listener);
  });
  const data = new Map<string, string>();
  const storage: KeyValue = { get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
  const store = new Store({ bridge, storage });
  await store.boot();
  const paired = store.pair(MOCK_LINK);
  await settle();
  expect(await paired).toBe(true);
  return { bridge, store, coding: codingOf(store), state: () => codingState(store.getState()), emit: (s: Snapshot) => emitSnapshot!(s) };
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW_MS);
});
afterEach(() => vi.useRealTimers());

describe("the coding store", () => {
  it("restores a checkpoint with Undo and sets session permission mode", async () => {
    const { store, bridge, coding, state } = await connected();
    await store.openThread("s-docs");
    void coding.requestCheckpoints("s-docs");
    await settle();
    expect(state().checkpoints["s-docs"].map((c) => c.turnId)).toEqual(["turn-docs-2", "turn-docs-1"]);

    const invokeSpy = vi.spyOn(bridge, "invokeOp");
    await coding.restore("s-docs", "turn-docs-1");
    expect(store.getState().toast).toMatchObject({ text: "Files restored", undo: true });
    store.undo();
    expect(invokeSpy).toHaveBeenLastCalledWith("checkpoints.restore", JSON.stringify({ session: "s-docs", turn_id: "turn-docs-2" }));

    const modeSpy = vi.spyOn(bridge, "setMode");
    await coding.setPermission("s-docs", "autoAcceptEdits");
    expect(modeSpy).toHaveBeenCalledWith("s-docs", "autoAcceptEdits", null);
  });

  it("scopes diffs, commits explicit paths, clears changes on thread switch, and drops state on forget", async () => {
    const { bridge, store, coding, state } = await connected();
    const invokeSpy = vi.spyOn(bridge, "invokeOp");
    await store.openThread("s-docs");
    await coding.requestChanges("/home/dev/helyx", "uncommitted");
    await coding.requestCheckpoints("s-docs");
    expect(state().changes).toBeNull();
    await settle(400);
    expect(state().changes?.cwd).toBe("/home/dev/helyx");
    expect(state().changes?.scope).toBe("uncommitted");
    expect(state().changes?.files.map((f) => f.path)).toEqual(["clients/rust/net/src/pair.rs", "clients/rust/net/tests/pair.rs"]);
    expect(state().checkpoints["s-docs"]?.length).toBeGreaterThan(0);

    // Inspector pill hides stale cached changes when thread has no cwd or a different cwd.
    const { changesPill } = await import("../thread");
    const current = store.getState();
    const baseThread = { id: "t", title: "t", project: null, model: "m", status: "idle" as const, activeAt: 0, inbox: { pinned: false, snoozedUntil: null, settledAt: null, archivedAt: null, lastReadSeq: 0, state: "active" as const, unread: false }, child: false };
    expect(changesPill({ state: current, thread: { ...baseThread, cwd: null } })).toBeNull();
    expect(changesPill({ state: current, thread: { ...baseThread, cwd: "/home/dev/other" } })).toBeNull();
    expect(changesPill({ state: current, thread: { ...baseThread, cwd: "/home/dev/helyx" } })).not.toBeNull();

    // Rejects empty path list; awaits explicit paths commit outcome.
    invokeSpy.mockClear();
    expect(await coding.commit("/home/dev/helyx", "Guard the reconnect", [])).toBe(false);
    expect(invokeSpy).not.toHaveBeenCalled();
    const committed = coding.commit("/home/dev/helyx", "Guard the reconnect", ["clients/rust/net/src/pair.rs"]);
    await settle(400);
    expect(await committed).toBe(true);
    expect(invokeSpy).toHaveBeenCalledWith(
      "git.commit",
      JSON.stringify({ cwd: "/home/dev/helyx", message: "Guard the reconnect", paths: ["clients/rust/net/src/pair.rs"] }),
    );
    expect(state().lastCommit).toBe("c0ffee1d");

    // Switching threads clears changes; forgetting server clears changes, lastCommit, and checkpoints.
    await store.openThread("s-hero");
    expect(state().changes).toBeNull();
    await coding.requestChanges("/home/dev/helyx", "uncommitted");
    await settle(400);
    expect(state().changes).not.toBeNull();
    expect(state().lastCommit).toBe("c0ffee1d");

    await store.forget();
    expect(state().changes).toBeNull();
    expect(state().lastCommit).toBeNull();
    expect(state().checkpoints).toEqual({});
  });

  it("matches diff replies by send ID across out-of-order replies and server refusals", async () => {
    const { bridge, coding, state, emit } = await connected();
    let nextSend = 500;
    vi.spyOn(bridge, "invokeOp").mockImplementation(async () => ++nextSend);

    // 1. Out-of-order: Branch (501) requested first, Uncommitted (502) second; 502 arrives first, late 501 ignored.
    await coding.requestChanges("/repo", "branch");
    await coding.requestChanges("/repo", "uncommitted");
    emit(diffSnap(502, "uncommitted-diff", "u.ts", 1));
    expect(state().changes).toEqual(diffChanges("uncommitted", "uncommitted-diff", "u.ts", 1));
    emit(diffSnap(501, "branch-diff", "b.ts", 2));
    expect(state().changes?.scope).toBe("uncommitted");
    expect(state().changes?.files.map((f) => f.path)).toEqual(["u.ts"]);

    // 2. Server refusal (503 fails with no reply): records changesError and does not block subsequent diff (504).
    await coding.requestChanges("/repo", "branch");
    emit({ ...EMPTY_SNAPSHOT, outcomes: [{ send: 503, outcome: { type: "failed", reason: "git error" } }] });
    expect(state().changes).toBeNull();
    expect(state().changesError).toBe("git error");

    await coding.requestChanges("/repo", "uncommitted");
    expect(state().changesError).toBeNull();
    emit(diffSnap(504, "fresh-diff", "fresh.ts", 1));
    expect(state().changes).toEqual(diffChanges("uncommitted", "fresh-diff", "fresh.ts", 1));
    expect(state().changesError).toBeNull();
  });

  it("waits the full git.commit timeout", async () => {
    expect(CODING_OP_TIMEOUT_MS["git.commit"]).toBe(95_000 + CODING_OP_TIMEOUT_MARGIN_MS);

    const { bridge, store, coding } = await connected();
    vi.spyOn(bridge, "invokeOp").mockImplementation(async () => 999);
    let resolved: boolean | undefined;
    const pending = coding.commit("/home/dev/helyx", "Slow commit", ["a.ts"]).then((ok) => {
      resolved = ok;
      return ok;
    });

    // Must still be waiting past the old 65 s timeout and the 95 s server deadline.
    await vi.advanceTimersByTimeAsync(95_000);
    expect(resolved).toBeUndefined();

    // Times out only after 95_000 + 15_000 = 110_000 ms.
    await vi.advanceTimersByTimeAsync(15_000);
    expect(await pending).toBe(false);
    expect(store.getState().toast?.text).toBe("Request timed out.");
  });

  it("keeps background worktrees.list failures silent and groups threads by project", async () => {
    const { bridge, store, coding, emit } = await connected();
    vi.spyOn(bridge, "invokeOp").mockResolvedValueOnce(777);
    coding.listWorktrees("/not-a-repo");
    await Promise.resolve();
    emit({ ...EMPTY_SNAPSHOT, outcomes: [{ send: 777, outcome: { type: "failed", reason: "not a git repo" } }] });
    expect(store.getState().toast).toBeNull();

    const base = { title: "t", model: "m", status: "idle" as const, activeAt: 1, child: false, inbox: { pinned: false, snoozedUntil: null, settledAt: null, archivedAt: null, lastReadSeq: 0, state: "active" as const, unread: false } };
    const grouped = projectGrouping([
      { ...base, id: "n1", project: null, cwd: null } satisfies Thread,
      { ...base, id: "p1", project: "helyx", cwd: null } satisfies Thread,
      { ...base, id: "p2", project: "helyx", cwd: "/home/dev/helyx" } satisfies Thread,
    ]);
    expect(grouped).toMatchObject([
      { key: "No project", cwd: null },
      { key: "helyx", cwd: "/home/dev/helyx" },
    ]);
  });
});
