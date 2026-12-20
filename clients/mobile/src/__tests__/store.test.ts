import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MOCK_LINK, MockServer } from "../lib/mock";
import { pinnedKeyFor, type KeyValue } from "../lib/ota";
import { Store, UNDO_MS } from "../lib/store";
import { EMPTY_SNAPSHOT, type Snapshot } from "../lib/types";

const NOW_MS = 1_800_000_000_000;

function memory(seed: { [k: string]: string } = {}): KeyValue & { data: Map<string, string> } {
  const data = new Map(Object.entries(seed));
  return { data, get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
}

async function setup(seed?: { [k: string]: string }) {
  const bridge = new MockServer({ now: () => Math.floor(Date.now() / 1000), pace: 1 });
  const storage = memory(seed);
  const store = new Store({ bridge, storage });
  await store.boot();
  return { bridge, storage, store };
}

const settle = (ms = 200) => vi.advanceTimersByTimeAsync(ms);

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW_MS);
});
afterEach(() => vi.useRealTimers());

describe("connect", () => {
  it("shows the gate with no saved server", async () => {
    const { store } = await setup();
    expect(store.getState().phase).toBe("unpaired");
  });

  it("pairs with a link, saves the server, and receives the threads", async () => {
    const { store, storage } = await setup();
    const paired = store.pair(`helyx://pair?link=${encodeURIComponent(MOCK_LINK)}`);
    await settle();
    expect(await paired).toBe(true);
    const state = store.getState();
    expect(state.phase).toBe("ready");
    expect(state.server).toMatchObject({ kind: "paired", name: "studio", routes: [{ host: "192.168.1.20" }, { host: "100.101.7.3" }] });
    expect(JSON.parse(storage.data.get("helyx.server")!).name).toBe("studio");
    expect(store.threads().length).toBeGreaterThan(3);
  });

  it("refuses a bad link before any native call", async () => {
    const { store, bridge } = await setup();
    const spy = vi.spyOn(bridge, "connectPair");
    expect(await store.pair("helyx-pair:1:nope")).toBe(false);
    expect(spy).not.toHaveBeenCalled();
    expect(store.getState().connectError).toMatch(/damaged/);
  });

  it("connects again to the saved server at boot", async () => {
    const server = JSON.stringify({ kind: "paired", name: "studio", routes: [{ host: "192.168.1.20", port: 7878 }], pairedAt: 1 });
    const { store } = await setup({ "helyx.server": server });
    await settle();
    expect(store.getState().phase).toBe("ready");
    expect(store.getState().snapshot.recordsFeed).toBe(true);
  });

  it("tells the bridge when the app comes to the foreground", async () => {
    const server = JSON.stringify({ kind: "paired", name: "studio", routes: [{ host: "h", port: 1 }], pairedAt: 1 });
    const { store, bridge } = await setup({ "helyx.server": server });
    const spy = vi.spyOn(bridge, "becameActive");
    store.appStateChanged("background");
    store.appStateChanged("active");
    expect(spy).toHaveBeenCalledTimes(1);
  });
});

async function connected() {
  const ctx = await setup();
  const paired = ctx.store.pair(MOCK_LINK);
  await settle();
  await paired;
  return ctx;
}

describe("new thread permissions", () => {
  it("uses supervision for a repair chat without product fields", async () => {
    const { store, bridge } = await connected();
    const start = vi.spyOn(bridge, "startSessionWith");
    const request = { cwd: "/repo", model: null, prompt: "Repair", effort: null };
    await store.startThread(request);
    expect(start).toHaveBeenCalledWith("/repo", null, null, "supervised", null);
    await store.startThread({ ...request, permission: "autoAcceptEdits" });
    expect(start).toHaveBeenLastCalledWith("/repo", null, null, "autoAcceptEdits", null);
  });
});

describe("send", () => {
  it("clears the draft, keeps the send pending, and drops it at its outcome", async () => {
    const { store } = await connected();
    await store.openThread("s-docs");
    await settle();
    store.setDraft("s-docs", "Add a table of gestures");
    const send = await store.send("s-docs", "Add a table of gestures", false);
    expect(send).not.toBeNull();
    expect(store.getState().drafts["s-docs"]).toBe("");
    expect(store.getState().pending).toHaveLength(1);
    await settle();
    expect(store.getState().pending).toHaveLength(0);
    expect(store.getState().snapshot.session?.running).toBe(true);
  });

  it("restores the draft when the server refuses the send", async () => {
    const { store } = await connected();
    await store.openThread("s-docs");
    await settle();
    store.setDraft("s-docs", "");
    await store.send("s-docs", "please /fail", false);
    await settle();
    expect(store.getState().drafts["s-docs"]).toBe("please /fail");
    expect(store.getState().toast?.text).toMatch(/Not sent/);
  });

  it("steers while a turn runs, or queues a follow-up", async () => {
    const { store, bridge } = await connected();
    await store.openThread("s-ffi");
    await settle();
    const steer = vi.spyOn(bridge, "steer");
    const followUp = vi.spyOn(bridge, "followUp");
    await store.send("s-ffi", "Also run clippy", false);
    await store.send("s-ffi", "Then update the doc", true);
    expect(steer).toHaveBeenCalledWith("s-ffi", "Also run clippy");
    expect(followUp).toHaveBeenCalledWith("s-ffi", "Then update the doc");
  });

  it("times a turn from start to end and tells who listens that it ended", async () => {
    const { store } = await connected();
    await store.openThread("s-hero");
    await settle();
    const ended = vi.fn();
    const stop = store.onTurnEnd(ended);
    await store.send("s-hero", "Again", false);
    await settle(4_000);
    const durations = Object.values(store.getState().durations);
    expect(durations).toHaveLength(1);
    expect(durations[0]).toBeGreaterThan(2_000);
    expect(ended.mock.calls).toEqual([["s-hero"]]);

    stop();
    await store.send("s-hero", "Once more", false);
    await settle(4_000);
    expect(ended).toHaveBeenCalledTimes(1);
  });
});

describe("asks", () => {
  it("approves an approval and the thread leaves Needs you", async () => {
    const { store } = await connected();
    await store.openThread("s-pairing");
    await settle();
    expect(store.getState().snapshot.session?.answering).toBe("ask-approval");
    await store.answer("s-pairing", "ask-approval", { type: "approval", allow: true });
    await settle();
    expect(store.getState().snapshot.session?.asks).toEqual([]);
    expect(store.threads().find((t) => t.id === "s-pairing")?.status).toBe("running");
  });

  it("answers a form with a pick and an Other line", async () => {
    const { store, bridge } = await connected();
    const spy = vi.spyOn(bridge, "answer");
    await store.openThread("s-store");
    await settle();
    await store.answer("s-store", "ask-form", { type: "form", items: [{ selected: ["The Hub database"], other: null }] });
    await settle();
    expect(spy).toHaveBeenCalledWith("s-store", "ask-form", { type: "form", items: [{ selected: ["The Hub database"], other: null }] });
    expect(store.getState().snapshot.session?.asks).toEqual([]);
  });

  it("submits a secret, and a cancel ends the turn", async () => {
    const { store } = await connected();
    await store.openThread("s-preview");
    await settle();
    expect(store.getState().snapshot.session?.asks[0].request.type).toBe("secret");
    await store.answer("s-preview", "ask-secret", { type: "cancel" });
    await settle();
    expect(store.getState().snapshot.session?.outcome).toEqual({ type: "aborted" });
  });
});

describe("triage", () => {
  it("settles at once, offers Undo for 5 seconds, and Undo reopens", async () => {
    const { store, bridge } = await connected();
    const spy = vi.spyOn(bridge, "organizeSession");
    await store.organize("s-hero", { type: "settle" }, "Thread settled");
    expect(store.threads().find((t) => t.id === "s-hero")?.inbox.state).toBe("settled");
    expect(store.getState().toast).toMatchObject({ text: "Thread settled", undo: true });
    await settle();
    expect(store.undo()).toBe(true);
    expect(spy).toHaveBeenLastCalledWith("s-hero", { type: "reopen" });
    await settle();
    expect(store.threads().find((t) => t.id === "s-hero")?.inbox.state).toBe("active");
  });

  it("drops the Undo after 5 seconds", async () => {
    const { store } = await connected();
    await store.organize("s-hero", { type: "pin" }, "Thread pinned");
    await settle(UNDO_MS + 10);
    expect(store.getState().toast).toBeNull();
    expect(store.undo()).toBe(false);
  });

  it("replaces the toast with a new triage action", async () => {
    const { store, bridge } = await connected();
    const spy = vi.spyOn(bridge, "organizeSession");
    await store.organize("s-hero", { type: "pin" }, "Thread pinned");
    await store.organize("s-docs", { type: "snooze", until: 1 }, "Thread snoozed");
    expect(store.getState().toast?.text).toBe("Thread snoozed");
    store.undo();
    expect(spy).toHaveBeenLastCalledWith("s-docs", { type: "unsnooze" });
  });

  it("restores a checkpoint and Undo restores the newest one", async () => {
    const { store, bridge } = await connected();
    await store.openThread("s-docs");
    void store.requestCheckpoints("s-docs");
    await settle();
    expect(store.getState().checkpoints["s-docs"].map((c) => c.turnId)).toEqual(["turn-docs-2", "turn-docs-1"]);
    const spy = vi.spyOn(bridge, "checkpointsRestore");
    await store.restore("s-docs", "turn-docs-1");
    expect(store.getState().toast).toMatchObject({ text: "Files restored", undo: true });
    store.undo();
    expect(spy).toHaveBeenLastCalledWith("s-docs", "turn-docs-2");
  });
});

describe("replies", () => {
  it("puts a voice transcript into the draft of the composer", async () => {
    const { store } = await connected();
    store.setDraft("s-docs", "Then");
    await store.transcribe("s-docs", "AAAA", "audio/mp4");
    await settle(800);
    expect(store.getState().drafts["s-docs"]).toBe("Then Run the tests again and fix the failure.");
    expect(store.getState().dictating).toBeNull();
  });

  it("keeps the changes of a diff scoped, then awaits the commit outcome with explicit paths", async () => {
    const { store, bridge } = await connected();
    const spy = vi.spyOn(bridge, "gitCommit");
    await store.requestChanges("/home/dev/helyx", "uncommitted");
    expect(store.getState().changes).toBeNull();
    await settle(400);
    expect(store.getState().changes?.cwd).toBe("/home/dev/helyx");
    expect(store.getState().changes?.scope).toBe("uncommitted");
    expect(store.getState().changes?.files.map((f) => f.path)).toEqual(["clients/rust/net/src/pair.rs", "clients/rust/net/tests/pair.rs"]);
    expect(await store.commit("/home/dev/helyx", "Guard the reconnect", [])).toBe(false);
    expect(spy).not.toHaveBeenCalled();
    const committed = store.commit("/home/dev/helyx", "Guard the reconnect", ["clients/rust/net/src/pair.rs"]);
    await settle(400);
    expect(await committed).toBe(true);
    expect(spy).toHaveBeenCalledWith("/home/dev/helyx", "Guard the reconnect", ["clients/rust/net/src/pair.rs"]);
    expect(store.getState().lastCommit).toBe("c0ffee1d");
  });

  it("unregisters push notifications and clears scoped signing keys when forgetting the server", async () => {
    const { store, bridge, storage } = await connected();
    await storage.set("helyx.push.device", "ios-dev-1");
    await storage.set("helyx.ota.signingKey", "pinned-key");
    const server = store.getState().server!;
    const scopedKey = pinnedKeyFor(`${server.kind}:${server.name}`);
    await storage.set(scopedKey, "scoped-key");
    const spy = vi.spyOn(bridge, "pushUnregister");
    const forgot = store.forget();
    await settle(400);
    await forgot;
    expect(spy).toHaveBeenCalledWith("ios-dev-1");
    expect(await storage.get("helyx.ota.signingKey")).toBe("");
    expect(await storage.get(scopedKey)).toBe("");
    expect(store.getState().connectError).toBeNull();
  });

  it("surfaces a visible warning on the pairing screen when push unregister fails during forget", async () => {
    const { store, bridge, storage } = await connected();
    await storage.set("helyx.push.device", "ios-dev-1");
    vi.spyOn(bridge, "pushUnregister").mockRejectedValueOnce(new Error("offline"));
    await store.forget();
    expect(store.getState().phase).toBe("unpaired");
    expect(store.getState().connectError).toContain("could not unregister push notifications");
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
    await store.boot();
    const paired = store.pair(MOCK_LINK);
    await settle();
    expect(await paired).toBe(true);

    let nextSend = 500;
    vi.spyOn(bridge, "gitDiff").mockImplementation(async () => ++nextSend);

    // 1. Out-of-order: Branch (501) requested first, Uncommitted (502) requested second.
    // Uncommitted (502) arrives first, then Branch (501) arrives late and must be ignored.
    await store.requestChanges("/repo", "branch");
    await store.requestChanges("/repo", "uncommitted");
    emitSnapshot!({
      ...EMPTY_SNAPSHOT,
      replies: [{ type: "gitDiff", send: 502, diff: "uncommitted-diff", truncated: false, files: [{ path: "u.ts", status: "modified", added: 1, removed: 0 }] }],
      outcomes: [{ send: 502, outcome: { type: "ok" } }],
    });
    expect(store.getState().changes).toEqual({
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
    expect(store.getState().changes?.scope).toBe("uncommitted");
    expect(store.getState().changes?.files.map((f) => f.path)).toEqual(["u.ts"]);

    // 2. Server refusal (503 fails with no reply): records changesError and must not block subsequent diff (504).
    await store.requestChanges("/repo", "branch");
    emitSnapshot!({
      ...EMPTY_SNAPSHOT,
      outcomes: [{ send: 503, outcome: { type: "failed", reason: "git error" } }],
    });
    expect(store.getState().changes).toBeNull();
    expect(store.getState().changesError).toBe("git error");
    await store.requestChanges("/repo", "uncommitted");
    expect(store.getState().changesError).toBeNull();
    emitSnapshot!({
      ...EMPTY_SNAPSHOT,
      replies: [{ type: "gitDiff", send: 504, diff: "fresh-diff", truncated: false, files: [{ path: "fresh.ts", status: "modified", added: 1, removed: 0 }] }],
      outcomes: [{ send: 504, outcome: { type: "ok" } }],
    });
    expect(store.getState().changes).toEqual({
      cwd: "/repo",
      scope: "uncommitted",
      diff: "fresh-diff",
      truncated: false,
      files: [{ path: "fresh.ts", status: "modified", added: 1, removed: 0 }],
    });
    expect(store.getState().changesError).toBeNull();
  });

  it("keeps the hits of a search", async () => {
    const { store } = await connected();
    await store.search("pairing");
    await settle();
    expect(store.getState().searchHits?.map((h) => h.id)).toEqual(["s-pairing"]);
  });
});
