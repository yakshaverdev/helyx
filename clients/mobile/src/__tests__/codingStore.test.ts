// The state of Helyx Code on the phone: the changes of a thread, the commit
// and its push, and the restore of a checkpoint. The controller hears of the
// replies through the neutral store.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MOCK_LINK, MockServer } from "../lib/mock";
import type { KeyValue } from "../lib/ota";
import { Store } from "../lib/store";
import { EMPTY_SNAPSHOT, type Snapshot } from "../lib/types";
import {
  CODING_OP_TIMEOUT_MARGIN_MS,
  CODING_OP_TIMEOUT_MS,
  codingOf,
  codingState,
} from "../products/coding_agent/codingStore";

const NOW_MS = 1_800_000_000_000;

function memory(): KeyValue {
  const data = new Map<string, string>();
  return { get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
}

const settle = (ms = 200) => vi.advanceTimersByTimeAsync(ms);

async function connected() {
  const bridge = new MockServer({ now: () => Math.floor(Date.now() / 1000), pace: 1 });
  const store = new Store({ bridge, storage: memory() });
  await store.boot();
  const paired = store.pair(MOCK_LINK);
  await settle();
  await paired;
  return { bridge, store, coding: codingOf(store), state: () => codingState(store.getState()) };
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW_MS);
});
afterEach(() => vi.useRealTimers());

describe("the coding store", () => {
  it("restores a checkpoint and Undo restores the newest one", async () => {
    const { store, bridge, coding, state } = await connected();
    await store.openThread("s-docs");
    void coding.requestCheckpoints("s-docs");
    await settle();
    expect(state().checkpoints["s-docs"].map((c) => c.turnId)).toEqual(["turn-docs-2", "turn-docs-1"]);
    const spy = vi.spyOn(bridge, "checkpointsRestore");
    await coding.restore("s-docs", "turn-docs-1");
    expect(store.getState().toast).toMatchObject({ text: "Files restored", undo: true });
    store.undo();
    expect(spy).toHaveBeenLastCalledWith("s-docs", "turn-docs-2");
  });

  it("keeps the changes of a diff scoped, then awaits the commit outcome with explicit paths", async () => {
    const { bridge, coding, state } = await connected();
    const spy = vi.spyOn(bridge, "gitCommit");
    await coding.requestChanges("/home/dev/helyx", "uncommitted");
    expect(state().changes).toBeNull();
    await settle(400);
    expect(state().changes?.cwd).toBe("/home/dev/helyx");
    expect(state().changes?.scope).toBe("uncommitted");
    expect(state().changes?.files.map((f) => f.path)).toEqual(["clients/rust/net/src/pair.rs", "clients/rust/net/tests/pair.rs"]);
    expect(await coding.commit("/home/dev/helyx", "Guard the reconnect", [])).toBe(false);
    expect(spy).not.toHaveBeenCalled();
    const committed = coding.commit("/home/dev/helyx", "Guard the reconnect", ["clients/rust/net/src/pair.rs"]);
    await settle(400);
    expect(await committed).toBe(true);
    expect(spy).toHaveBeenCalledWith("/home/dev/helyx", "Guard the reconnect", ["clients/rust/net/src/pair.rs"]);
    expect(state().lastCommit).toBe("c0ffee1d");
  });

  it("matches diff replies by send ID across out-of-order replies and server refusals", async () => {
    const bridge = new MockServer({ now: () => Math.floor(Date.now() / 1000), pace: 1 });
    let emitSnapshot: ((s: Snapshot) => void) | null = null;
    const origListen = bridge.addSnapshotListener.bind(bridge);
    vi.spyOn(bridge, "addSnapshotListener").mockImplementation((listener) => {
      emitSnapshot = listener;
      return origListen(listener);
    });
    const storage = memory();
    const store = new Store({ bridge, storage });
    const coding = codingOf(store);
    const state = () => codingState(store.getState());
    await store.boot();
    const paired = store.pair(MOCK_LINK);
    await settle();
    expect(await paired).toBe(true);

    let nextSend = 500;
    vi.spyOn(bridge, "gitDiff").mockImplementation(async () => ++nextSend);

    // 1. Out-of-order: Branch (501) requested first, Uncommitted (502) requested second.
    // Uncommitted (502) arrives first, then Branch (501) arrives late and must be ignored.
    await coding.requestChanges("/repo", "branch");
    await coding.requestChanges("/repo", "uncommitted");
    emitSnapshot!({
      ...EMPTY_SNAPSHOT,
      replies: [{ type: "gitDiff", send: 502, diff: "uncommitted-diff", truncated: false, files: [{ path: "u.ts", status: "modified", added: 1, removed: 0 }] }],
      outcomes: [{ send: 502, outcome: { type: "ok" } }],
    });
    expect(state().changes).toEqual({
      cwd: "/repo",
      scope: "uncommitted",
      diff: "uncommitted-diff",
      truncated: false,
      files: [{ path: "u.ts", status: "modified", added: 1, removed: 0 }],
    });
    emitSnapshot!({
      ...EMPTY_SNAPSHOT,
      replies: [{ type: "gitDiff", send: 501, diff: "branch-diff", truncated: false, files: [{ path: "b.ts", status: "modified", added: 2, removed: 0 }] }],
      outcomes: [{ send: 501, outcome: { type: "ok" } }],
    });
    expect(state().changes?.scope).toBe("uncommitted");
    expect(state().changes?.files.map((f) => f.path)).toEqual(["u.ts"]);

    // 2. Server refusal (503 fails with no reply): records changesError and must not block subsequent diff (504).
    await coding.requestChanges("/repo", "branch");
    emitSnapshot!({
      ...EMPTY_SNAPSHOT,
      outcomes: [{ send: 503, outcome: { type: "failed", reason: "git error" } }],
    });
    expect(state().changes).toBeNull();
    expect(state().changesError).toBe("git error");
    await coding.requestChanges("/repo", "uncommitted");
    expect(state().changesError).toBeNull();
    emitSnapshot!({
      ...EMPTY_SNAPSHOT,
      replies: [{ type: "gitDiff", send: 504, diff: "fresh-diff", truncated: false, files: [{ path: "fresh.ts", status: "modified", added: 1, removed: 0 }] }],
      outcomes: [{ send: 504, outcome: { type: "ok" } }],
    });
    expect(state().changes).toEqual({
      cwd: "/repo",
      scope: "uncommitted",
      diff: "fresh-diff",
      truncated: false,
      files: [{ path: "fresh.ts", status: "modified", added: 1, removed: 0 }],
    });
    expect(state().changesError).toBeNull();
  });

  it("drops the changes, lastCommit, and checkpoints when the server is forgotten", async () => {
    const { store, coding, state } = await connected();
    await store.openThread("s-docs");
    await coding.requestChanges("/home/dev/helyx", "uncommitted");
    await coding.requestCheckpoints("s-docs");
    await settle(400);
    expect(state().changes).not.toBeNull();
    expect(state().checkpoints["s-docs"]?.length).toBeGreaterThan(0);
    await store.openThread("s-hero");
    expect(state().changes).toBeNull();

    await coding.requestChanges("/home/dev/helyx", "uncommitted");
    await settle(400);
    const committed = coding.commit("/home/dev/helyx", "Msg", ["clients/rust/net/src/pair.rs"]);
    await settle(400);
    expect(await committed).toBe(true);
    expect(state().lastCommit).toBe("c0ffee1d");

    await store.forget();
    expect(state().changes).toBeNull();
    expect(state().lastCommit).toBeNull();
    expect(state().checkpoints).toEqual({});
  });

  it("sets the permission mode of a session", async () => {
    const { bridge, coding } = await connected();
    const spy = vi.spyOn(bridge, "setMode");
    await coding.setPermission("s-docs", "autoAcceptEdits");
    expect(spy).toHaveBeenCalledWith("s-docs", "autoAcceptEdits", null);
  });

  it("aligns CODING_OP_TIMEOUT_MS with server_deadline + 15_000 in test/fixtures/wire/bounds.json", () => {
    const bounds = JSON.parse(
      readFileSync(resolve(__dirname, "../../../../test/fixtures/wire/bounds.json"), "utf8"),
    ) as { deadlines_ms: Record<string, number> };

    for (const [op, timeoutMs] of Object.entries(CODING_OP_TIMEOUT_MS)) {
      expect(bounds.deadlines_ms[op]).toBeTypeOf("number");
      expect(timeoutMs).toBe(bounds.deadlines_ms[op] + CODING_OP_TIMEOUT_MARGIN_MS);
    }
  });

  it("waits the full server-aligned git.commit timeout before timing out", async () => {
    const { bridge, store, coding } = await connected();
    vi.spyOn(bridge, "gitCommit").mockImplementation(async () => 999);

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
});
