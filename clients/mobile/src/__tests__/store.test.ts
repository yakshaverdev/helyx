import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MOCK_LINK, createFakeMobileBridge } from "./fakeTransport";
import { OtaController } from "../lib/ota";
import type { KeyValue } from "../lib/secureStorage";
import {
  MAX_SAVED_SERVERS,
  Store,
  UNDO_MS,
  pairingStorageIdOf,
  serverDisplayName,
  serverKeyOf,
  type ServerConfig,
} from "../lib/store";

const b64url = (s: string) => btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const makeLink = (fields: { a: string; t: string; p: string; n: string; r?: string[] }) =>
  `helyx-pair:1:${b64url(JSON.stringify({ k: "client", ...fields }))}`;

const NOW_MS = 1_800_000_000_000;
const SAVED_SERVER = JSON.stringify({ kind: "paired", name: "studio", routes: [{ host: "192.168.1.20", port: 7878 }], pairedAt: 1 });

function memory(seed: { [k: string]: string } = {}): KeyValue & { data: Map<string, string> } {
  const data = new Map(Object.entries(seed));
  return { data, get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
}

async function setup(seed?: { [k: string]: string }) {
  const bridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
  const storage = memory(seed);
  const store = new Store({ bridge, storage });
  await store.boot();
  return { bridge, storage, store };
}

const settle = (ms = 200) => vi.advanceTimersByTimeAsync(ms);

async function connected() {
  const ctx = await setup();
  const paired = ctx.store.pair(MOCK_LINK);
  await settle();
  await paired;
  return ctx;
}

async function open(store: Store, id: string) {
  await store.openThread(id);
  await settle();
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW_MS);
});
afterEach(() => vi.useRealTimers());

describe("connect", () => {
  it("starts unpaired, rejects bad links before native calls, and pairs with a link", async () => {
    const { store, storage, bridge } = await setup();
    expect(store.getState().phase).toBe("unpaired");

    const connectPair = vi.spyOn(bridge, "connectPair");
    expect(await store.pair("helyx-pair:1:nope")).toBe(false);
    expect(connectPair).not.toHaveBeenCalled();
    expect(store.getState().connectError).toMatch(/damaged/);

    const paired = store.pair(`helyx://pair?link=${encodeURIComponent(MOCK_LINK)}`);
    await settle();
    expect(await paired).toBe(true);
    expect(connectPair).toHaveBeenCalledWith(MOCK_LINK, []);
    const state = store.getState();
    expect(state.phase).toBe("ready");
    expect(state.server).toMatchObject({ kind: "paired", name: "studio", routes: [{ host: "192.168.1.20" }, { host: "100.101.7.3" }], routesPersisted: true });
    expect(JSON.parse(storage.data.get("helyx.servers")!).servers[0].name).toBe("studio");
    expect(store.threads().length).toBeGreaterThan(3);

    // Native link rejection on replacement pairing keeps the active connection intact.
    const pairingName = vi.spyOn(bridge, "pairingName").mockRejectedValueOnce(new Error("the link host is not valid"));
    connectPair.mockClear();
    expect(await store.pair(MOCK_LINK)).toBe(false);
    expect(pairingName).toHaveBeenCalledTimes(1);
    expect(connectPair).not.toHaveBeenCalled();
    expect(store.getState().phase).toBe("ready");
    expect(store.getState().server?.name).toBe("studio");
    expect(store.getState().connectError).toMatch(/not valid/);
  });

  it("reconnects to a saved server at boot and notifies the bridge on foreground", async () => {
    // Legacy saved server without routesPersisted still forwards its saved fallbacks.
    const legacySaved = JSON.stringify({
      kind: "paired",
      name: "studio",
      routes: [{ host: "192.168.1.20", port: 7878 }, { host: "100.101.7.3", port: 7878 }],
      pairedAt: 1,
    });
    const { store, bridge } = await setup({ "helyx.server": legacySaved });
    const legacyConnectPaired = vi.spyOn(bridge, "connectPaired");
    const becameActive = vi.spyOn(bridge, "becameActive");
    await store.boot();
    await settle();
    expect(legacyConnectPaired).toHaveBeenCalledWith("studio", [{ host: "100.101.7.3", port: 7878 }]);
    expect(store.getState().phase).toBe("ready");
    expect(store.getState().snapshot.recordsFeed).toBe(true);

    // New saved server with routesPersisted: true relies on native Rust State without re-passing UI routes.
    const modernSaved = JSON.stringify({
      kind: "paired",
      name: "studio",
      routes: [{ host: "192.168.1.20", port: 7878 }, { host: "backup.local", port: 443 }],
      pairedAt: 2,
      routesPersisted: true,
    });
    const modern = await setup({ "helyx.server": modernSaved });
    const connectPaired = vi.spyOn(modern.bridge, "connectPaired");
    await modern.store.boot();
    await settle();
    expect(connectPaired).toHaveBeenCalledWith("studio", []);

    store.appStateChanged("background");
    store.appStateChanged("active");
    expect(becameActive).toHaveBeenCalledTimes(1);
  });
});

describe("threads and sends", () => {
  it("defaults new repair threads to supervised permission and honors explicit overrides", async () => {
    const { store, bridge } = await connected();
    const start = vi.spyOn(bridge, "startSessionWith");
    const request = { cwd: "/repo", model: null, prompt: "Repair", effort: null };
    await store.startThread(request);
    expect(start).toHaveBeenCalledWith("/repo", null, "supervised", null, undefined);
    await store.startThread({ ...request, permission: "autoAcceptEdits" });
    expect(start).toHaveBeenLastCalledWith("/repo", null, "autoAcceptEdits", null, undefined);
    await store.startThread({ ...request, cwd: null });
    expect(start).toHaveBeenLastCalledWith(null, null, "supervised", null, undefined);
  });

  it("manages drafts, pending sends, failure recovery, and steer/follow-up routing", async () => {
    const { store, bridge } = await connected();
    await open(store, "s-docs");

    store.setDraft("s-docs", "");
    await store.send("s-docs", "please /fail", false);
    await settle();
    expect(store.getState().drafts["s-docs"]).toBe("please /fail");
    expect(store.getState().toast?.text).toMatch(/Not sent/);

    store.setDraft("s-docs", "Add a table of gestures");
    expect(await store.send("s-docs", "Add a table of gestures", false)).not.toBeNull();
    expect(store.getState().drafts["s-docs"]).toBe("");
    expect(store.getState().pending).toHaveLength(1);
    await settle();
    expect(store.getState().pending).toHaveLength(0);
    expect(store.getState().snapshot.session?.running).toBe(true);

    await open(store, "s-ffi");
    const steer = vi.spyOn(bridge, "steer");
    const followUp = vi.spyOn(bridge, "followUp");
    await store.send("s-ffi", "Also run clippy", false);
    await store.send("s-ffi", "Then update the doc", true);
    expect(steer).toHaveBeenCalledWith("s-ffi", "Also run clippy");
    expect(followUp).toHaveBeenCalledWith("s-ffi", "Then update the doc");
  });

  it("times a turn from start to end and notifies onTurnEnd subscribers until unsubscribed", async () => {
    const { store } = await connected();
    await open(store, "s-hero");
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

describe("asks and triage", () => {
  it("handles approval, form, and secret-cancel asks", async () => {
    const { store, bridge } = await connected();
    const answerSpy = vi.spyOn(bridge, "answer");

    await open(store, "s-pairing");
    expect(store.getState().snapshot.session?.answering).toBe("ask-approval");
    await store.answer("s-pairing", "ask-approval", { type: "approval", allow: true });
    await settle();
    expect(store.getState().snapshot.session?.asks).toEqual([]);
    expect(store.threads().find((t) => t.id === "s-pairing")?.status).toBe("running");

    await open(store, "s-store");
    await store.answer("s-store", "ask-form", { type: "form", items: [{ selected: ["The Hub database"], other: null }] });
    await settle();
    expect(answerSpy).toHaveBeenCalledWith("s-store", "ask-form", { type: "form", items: [{ selected: ["The Hub database"], other: null }] });
    expect(store.getState().snapshot.session?.asks).toEqual([]);

    await open(store, "s-preview");
    expect(store.getState().snapshot.session?.asks[0].request.type).toBe("secret");
    await store.answer("s-preview", "ask-secret", { type: "cancel" });
    await settle();
    expect(store.getState().snapshot.session?.outcome).toEqual({ type: "aborted" });
  });

  it("applies optimistic triage, supports 5s undo, expires undo, and replaces the toast on a new action", async () => {
    const { store, bridge } = await connected();
    const organizeSpy = vi.spyOn(bridge, "organizeSession");

    await store.organize("s-hero", { type: "settle" }, "Thread settled");
    expect(store.threads().find((t) => t.id === "s-hero")?.inbox.state).toBe("settled");
    expect(store.getState().toast).toMatchObject({ text: "Thread settled", undo: true });
    await settle();
    expect(store.undo()).toBe(true);
    expect(organizeSpy).toHaveBeenLastCalledWith("s-hero", { type: "reopen" });
    await settle();
    expect(store.threads().find((t) => t.id === "s-hero")?.inbox.state).toBe("active");

    await store.organize("s-hero", { type: "pin" }, "Thread pinned");
    await settle(UNDO_MS + 10);
    expect(store.getState().toast).toBeNull();
    expect(store.undo()).toBe(false);

    await store.organize("s-hero", { type: "pin" }, "Thread pinned");
    await store.organize("s-docs", { type: "snooze", until: 1 }, "Thread snoozed");
    expect(store.getState().toast?.text).toBe("Thread snoozed");
    store.undo();
    expect(organizeSpy).toHaveBeenLastCalledWith("s-docs", { type: "unsnooze" });
  });
});

describe("replies and lifecycle", () => {
  it("stores search hits", async () => {
    const { store } = await connected();
    await store.search("pairing");
    await settle();
    expect(store.getState().searchHits?.map((h) => h.id)).toEqual(["s-pairing"]);
  });

  it("unregisters push on forget, surfacing a warning if unregister fails", async () => {
    const ok = await connected();
    await ok.storage.set("helyx.push.device", "ios-dev-1");
    const unregister = vi.spyOn(ok.bridge, "pushUnregister");
    const forgot = ok.store.forget();
    await settle(400);
    await forgot;
    expect(unregister).toHaveBeenCalledWith("ios-dev-1");
    expect(ok.store.getState().connectError).toBeNull();

    const fail = await connected();
    await fail.storage.set("helyx.push.device", "ios-dev-1");
    vi.spyOn(fail.bridge, "pushUnregister").mockRejectedValueOnce(new Error("offline"));
    await fail.store.forget();
    expect(fail.store.getState().phase).toBe("unpaired");
    expect(fail.store.getState().connectError).toContain("could not unregister push notifications");

    // Missing pairing credentials at boot leaves no open client; forget() must still recover cleanly.
    const broken = await setup({ "helyx.server": SAVED_SERVER, "helyx.push.device": "ios-dev-2" });
    await broken.bridge.disconnect();
    await broken.store.forget();
    expect(broken.store.getState().phase).toBe("unpaired");
    expect(broken.storage.data.get("helyx.server")).toBe("");
  });

  it("restores draft and clears optimistic triage when sending while disconnected, busy, or failing Undo", async () => {
    const { store, bridge } = await connected();
    await open(store, "s-docs");

    // 1. Saturate MAX_IN_FLIGHT (16) so the next send fails immediately with `busy`:
    // deferred outcome must still settle after Store.send registers `pending`, restoring the draft.
    for (let i = 0; i < 16; i++) void bridge.invokeOp("product.ping", "{}");
    store.setDraft("s-docs", "busy draft");
    const busySend = await store.send("s-docs", "busy draft", false);
    expect(busySend).not.toBeNull();
    await settle(10);
    expect(store.getState().drafts["s-docs"]).toBe("busy draft");
    expect(store.getState().pending).toEqual([]);
    await settle(200);

    // 2. Pin then trigger Undo (`organizeQuietly`) while disconnected: optimistic unpin must clear.
    await store.organize("s-docs", { type: "pin" }, "Pinned");
    await settle();
    await bridge.disconnect();
    expect(store.undo()).toBe(true);
    await settle(0);
    expect(store.getState().optimistic["s-docs"]).toBeUndefined();

    // 3. Sending or organizing while disconnected rejects cleanly and restores draft/optimistic mark.
    store.setDraft("s-docs", "important unsent draft");
    expect(await store.send("s-docs", "important unsent draft", false)).toBeNull();
    expect(store.getState().drafts["s-docs"]).toBe("important unsent draft");
    expect(store.getState().pending).toEqual([]);

    await store.organize("s-docs", { type: "archive" }, "Archived");
    expect(store.getState().optimistic["s-docs"]).toBeUndefined();
  });

  it("awaitSend resolves on terminal ok even when a snapshot carries pending and ok for the same send", async () => {
    const { store, bridge } = await connected();
    let emit!: (s: ReturnType<typeof store.getState>["snapshot"]) => void;
    const orig = bridge.addSnapshotListener.bind(bridge);
    const customBridge = Object.create(bridge) as typeof bridge;
    customBridge.addSnapshotListener = (listener) => {
      emit = listener;
      return orig(listener);
    };
    const customStore = new Store({ bridge: customBridge, storage: memory() });
    await customStore.boot();

    const result = customStore.awaitSend(async () => 42, 5_000);
    await Promise.resolve();
    emit({
      ...customStore.getState().snapshot,
      outcomes: [
        { send: 42, outcome: { type: "pending" } },
        { send: 42, outcome: { type: "ok" } },
      ],
    });
    await expect(result).resolves.toEqual({ ok: true });
  });

  it("loads slash commands via custom op, ignores stale replies, and degrades silently on unknown_op", async () => {
    const { store, bridge } = await connected();
    // Default mock server answers unknown_op; loadCommands must not pop a toast.
    await store.loadCommands("/repo", "claude-code");
    await settle();
    expect(store.getState().commands).toEqual([]);
    expect(store.getState().toast).toBeNull();

    // Inject custom replies and verify latest-send wins and thread switch clears stale commands.
    let emit!: (s: ReturnType<typeof store.getState>["snapshot"]) => void;
    const orig = bridge.addSnapshotListener.bind(bridge);
    const customBridge = Object.create(bridge) as typeof bridge;
    customBridge.addSnapshotListener = (listener) => {
      emit = listener;
      return orig(listener);
    };
    let nextSend = 100;
    customBridge.invokeOp = vi.fn(async () => ++nextSend);
    const customStore = new Store({ bridge: customBridge, storage: memory({ "helyx.server": SAVED_SERVER }) });
    await customStore.boot();
    await settle();

    await customStore.loadCommands("/repo-a", "claude-code"); // send 101
    await customStore.loadCommands("/repo-b", "codex"); // send 102
    emit({
      ...customStore.getState().snapshot,
      replies: [
        { type: "custom", send: 101, op: "commands.list", json: JSON.stringify({ commands: [{ name: "stale", description: "", source: "command" }] }) },
        { type: "custom", send: 102, op: "commands.list", json: JSON.stringify({ commands: [{ name: "review", description: "Review diff", hint: "<branch>", source: "command" }] }) },
      ],
    });
    expect(customStore.getState().commands).toEqual([
      { name: "review", description: "Review diff", hint: "<branch>", source: "command" },
    ]);

    await customStore.openThread("s-hero");
    expect(customStore.getState().commands).toEqual([]);

    // Early terminal failure before invokeOp resolves must not pop a toast for commands.list,
    // while an unrelated failed send during the same window still shows its toast.
    let resolveInvoke!: (send: number) => void;
    customBridge.invokeOp = vi.fn(() => new Promise<number>((r) => { resolveInvoke = r; }));
    const loading = customStore.loadCommands("/repo-c", "claude-code");
    emit({
      ...customStore.getState().snapshot,
      outcomes: [
        { send: 201, outcome: { type: "failed", reason: "unknown_op" } },
        { send: 202, outcome: { type: "failed", reason: "unrelated failure" } },
      ],
    });
    expect(customStore.getState().toast).toBeNull();
    resolveInvoke(201);
    await loading;
    expect(customStore.getState().toast?.text).toBe("unrelated failure");
  });

  it("handles mobile.manifest / mobile.health via invokeOp without spurious toasts and clears pinned OTA key on forget", async () => {
    const base = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    let emit!: (s: ReturnType<Store["getState"]>["snapshot"]) => void;
    const orig = base.addSnapshotListener.bind(base);
    const customBridge = Object.create(base) as typeof base;
    customBridge.addSnapshotListener = (listener) => {
      emit = listener;
      return orig(listener);
    };
    let nextSend = 300;
    customBridge.invokeOp = vi.fn(async () => ++nextSend);
    const storage = memory({
      "helyx.server": SAVED_SERVER,
      "helyx.ota.signingKey.paired_3a_studio": "pub",
      "helyx.ota.signingKey": "pub",
    });
    const store = new Store({ bridge: customBridge, storage });
    await store.boot();
    await settle();

    const manifestJson = JSON.stringify({
      version: "0.3.1",
      runtimeVersion: "0.3.0",
      platform: "ios",
      sha256: "ab".repeat(32),
      signature: "sig",
      publicKey: "pub",
    });
    const req1 = store.mobileRequest("ios"); // send 301
    await Promise.resolve();
    emit({
      ...store.getState().snapshot,
      outcomes: [{ send: 301, outcome: { type: "ok" } }],
      replies: [{ type: "custom", send: 301, op: "mobile.manifest", json: manifestJson }],
    });
    expect(await req1).toMatchObject({ version: "0.3.1", platform: "ios" });

    const req2 = store.mobileRequest("ios", { version: "0.3.1", status: "healthy" }); // send 302
    await Promise.resolve();
    emit({
      ...store.getState().snapshot,
      outcomes: [{ send: 302, outcome: { type: "ok" } }],
    });
    await expect(req2).resolves.toBeUndefined();

    const req3 = store.mobileRequest("ios"); // send 303 fails silently (no toast)
    await Promise.resolve();
    emit({
      ...store.getState().snapshot,
      outcomes: [{ send: 303, outcome: { type: "failed", reason: "no bundle for this platform" } }],
    });
    await expect(req3).rejects.toThrow("no bundle for this platform");
    expect(store.getState().toast).toBeNull();

    // A timed-out mobileRequest that later fails still suppresses spurious toasts.
    const req4 = store.mobileRequest("ios"); // send 304
    const req4Caught = req4.catch((e: Error) => e.message);
    await vi.advanceTimersByTimeAsync(12_000);
    expect(await req4Caught).toBe("Mobile request timed out.");
    emit({
      ...store.getState().snapshot,
      outcomes: [{ send: 304, outcome: { type: "failed", reason: "late mobile failure" } }],
    });
    expect(store.getState().toast).toBeNull();

    // Pairing a replacement server clears any old pinned OTA key even with the same client name.
    await storage.set("helyx.ota.signingKey.paired_3a_studio", "old-pub");
    await storage.set("helyx.ota.signingKey", "old-pub");
    const paired = store.pair(MOCK_LINK);
    await settle();
    await paired;
    expect(await storage.get("helyx.ota.signingKey.paired_3a_studio")).toBe("");
    expect(await storage.get("helyx.ota.signingKey")).toBe("");

    await storage.set("helyx.ota.signingKey.paired_3a_studio", "pub");
    await storage.set("helyx.ota.signingKey", "pub");
    await store.forget();
    expect(await storage.get("helyx.ota.signingKey.paired_3a_studio")).toBe("");
    expect(await storage.get("helyx.ota.signingKey")).toBe("");
  });

  it("shares a single changes.wait loop across subscribers and stays active after connectLocal", async () => {
    const base = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    let emit!: (s: ReturnType<Store["getState"]>["snapshot"]) => void;
    const orig = base.addSnapshotListener.bind(base);
    const customBridge = Object.create(base) as typeof base;
    customBridge.addSnapshotListener = (listener) => {
      emit = listener;
      return orig(listener);
    };
    const origConnectLocal = base.connectLocal.bind(base);
    let genDuringConnect = -1;
    let serverDuringConnect: unknown = "unset";
    customBridge.connectLocal = async (address, port, token, fallbacks) => {
      genDuringConnect = store.getState().serverGen;
      serverDuringConnect = store.getState().server;
      await origConnectLocal(address, port, token, fallbacks);
      emit({ ...store.getState().snapshot, connected: true, epoch: 1, extensions: ["changes"] });
    };

    const calls: Array<{ op: string; params: Record<string, unknown> | undefined }> = [];
    let releaseWait: ((reply: unknown) => void) | null = null;
    customBridge.invoke = vi.fn((op: string, params?: Record<string, unknown>) => {
      calls.push({ op, params });
      if (op === "changes.wait" && !params?.after) {
        return Promise.resolve({ boot: "b1", revs: { notes: 1, tasks: 1 } });
      }
      if (op === "changes.wait") {
        return new Promise((resolve) => {
          releaseWait = resolve;
        });
      }
      return Promise.resolve({});
    }) as typeof customBridge.invoke;

    const store = new Store({ bridge: customBridge, storage: memory() });
    const noteEvents: Array<{ topics: string[]; bootChanged: boolean }> = [];
    const taskEvents: Array<{ topics: string[]; bootChanged: boolean }> = [];
    // Subscribing before connection (cold start) marks subscribers for catch-up on connect.
    const offNotes = store.subscribeChanges(["notes"], (ev) =>
      noteEvents.push({ topics: [...ev.changedTopics], bootChanged: ev.bootChanged }),
    );
    const offTasks = store.subscribeChanges(["tasks"], (ev) =>
      taskEvents.push({ topics: [...ev.changedTopics], bootChanged: ev.bootChanged }),
    );

    // Disconnected store never polls changes.wait.
    expect(calls).toHaveLength(0);

    const ok = await store.connectLocal("127.0.0.1", 4000, "tok");
    expect(ok).toBe(true);
    // serverGen bumps and old server clears BEFORE connectLocal opens the replacement tunnel.
    expect(genDuringConnect).toBe(1);
    expect(serverDuringConnect).toBeNull();
    expect(store.getState().serverGen).toBe(1);

    // Both subscribers share ONE initial snapshot and ONE in-flight wait call, and get cold-start catch-up.
    const cursor = await store.ensureChangesCursor();
    expect(cursor).toEqual({ boot: "b1", revs: { notes: 1, tasks: 1 } });
    await vi.waitFor(() => expect(releaseWait).not.toBeNull());
    expect(calls.filter((c) => c.op === "changes.wait")).toHaveLength(2);
    expect(noteEvents).toHaveLength(1);
    expect(noteEvents[0].bootChanged).toBe(true);
    expect(taskEvents).toHaveLength(1);
    expect(taskEvents[0].bootChanged).toBe(true);

    // Bumping `notes` only notifies the `notes` subscriber.
    const wake = releaseWait!;
    releaseWait = null;
    wake({ boot: "b1", revs: { notes: 2, tasks: 1 } });
    await vi.waitFor(() => expect(noteEvents).toHaveLength(2));
    expect(noteEvents[1]).toEqual({ topics: ["notes"], bootChanged: false });
    expect(taskEvents).toHaveLength(1);

    // Disconnect -> topic rev advances while offline -> reconnect catches up existing subscribers.
    let reconnectRev = 3;
    let reconnectBoot = "b1";
    customBridge.invoke = vi.fn((op: string, params?: Record<string, unknown>) => {
      calls.push({ op, params });
      if (op === "changes.wait" && !params?.after) {
        return Promise.resolve({ boot: reconnectBoot, revs: { notes: reconnectRev, tasks: 1 } });
      }
      if (op === "changes.wait") {
        return new Promise((resolve) => {
          releaseWait = resolve;
        });
      }
      return Promise.resolve({});
    }) as typeof customBridge.invoke;

    emit({ ...store.getState().snapshot, connected: false, epoch: 1 });
    emit({ ...store.getState().snapshot, connected: true, epoch: 2, extensions: ["changes"] });
    await vi.waitFor(() => expect(noteEvents).toHaveLength(3));
    expect(noteEvents[2]).toEqual({ topics: ["notes"], bootChanged: false });
    expect(taskEvents).toHaveLength(1);

    // Reconnecting with identical boot and revs does not emit a spurious refresh for synced subscribers,
    // while a brand-new subscriber that joined during the outage still catches up.
    emit({ ...store.getState().snapshot, connected: false, epoch: 2 });
    const outageEvents: boolean[] = [];
    const offOutage = store.subscribeChanges(["tasks"], (ev) => outageEvents.push(ev.bootChanged));
    emit({ ...store.getState().snapshot, connected: true, epoch: 3, extensions: ["changes"] });
    await vi.waitFor(() => expect(outageEvents).toEqual([true]));
    expect(noteEvents).toHaveLength(3);
    expect(taskEvents).toHaveLength(1);
    offOutage();

    // Server restart (boot changed) notifies all existing subscribers.
    reconnectBoot = "b2";
    emit({ ...store.getState().snapshot, connected: false, epoch: 3 });
    emit({ ...store.getState().snapshot, connected: true, epoch: 4, extensions: ["changes"] });
    await vi.waitFor(() => expect(taskEvents).toHaveLength(2));

    // Replacing server increments serverGen; ordinary reconnect preserves it.
    const genAfterConnect = store.getState().serverGen;
    expect(genAfterConnect).toBe(1);

    // Forgetting the server pauses polling and increments serverGen.
    await store.forget();
    expect(store.getState().serverGen).toBe(genAfterConnect + 1);
    const countAfterForget = calls.length;
    await vi.advanceTimersByTimeAsync(5_000);
    expect(calls.length).toBe(countAfterForget);

    offNotes();
    offTasks();
  });

  it("supports multiple saved servers, Home launcher, switching, concurrency, failure recovery, and selective forget", async () => {
    const serverA: ServerConfig = {
      kind: "paired",
      name: "alpha",
      routes: [{ host: "192.168.1.10", port: 7878 }],
      pairedAt: 10,
      routesPersisted: true,
    };
    const serverB: ServerConfig = {
      kind: "paired",
      name: "beta",
      routes: [{ host: "100.64.0.20", port: 7878 }],
      pairedAt: 20,
      routesPersisted: true,
    };
    const seeded = JSON.stringify({
      version: 1,
      activeKey: serverKeyOf(serverA),
      servers: [serverA, serverB],
    });

    // 1. Cold boot with 2+ servers opens Home launcher while connecting the active server; skipLauncher suppresses it.
    const { store, bridge, storage } = await setup({
      "helyx.servers": seeded,
      "helyx.ota.signingKey.paired_3a_alpha": "pub-a",
      "helyx.ota.signingKey.paired_3a_beta": "pub-b",
    });
    await settle();
    expect(store.getState().servers).toHaveLength(2);
    expect(store.getState().server?.name).toBe("alpha");
    expect(store.getState().launcherOpen).toBe(true);

    const skipped = await setup({ "helyx.servers": seeded });
    await skipped.store.boot({ skipLauncher: true });
    await settle();
    expect(skipped.store.getState().launcherOpen).toBe(false);

    // 2. Selecting the already-active ready server closes the launcher without bumping serverGen or reconnecting.
    const connectPaired = vi.spyOn(bridge, "connectPaired");
    const genBefore = store.getState().serverGen;
    expect(await store.selectServer(serverKeyOf(serverA))).toBe(true);
    expect(store.getState().launcherOpen).toBe(false);
    expect(store.getState().serverGen).toBe(genBefore);
    expect(connectPaired).not.toHaveBeenCalled();

    // 3. Switching to beta bumps serverGen, isolates alpha drafts (restored when switching back), and persists activeKey.
    store.setDraft("s-alpha", "alpha secret draft");
    const switched = store.selectServer(serverKeyOf(serverB));
    await settle();
    expect(await switched).toBe(true);
    expect(store.getState().server?.name).toBe("beta");
    expect(store.getState().serverGen).toBe(genBefore + 1);
    expect(store.getState().drafts).toEqual({});
    expect(JSON.parse(storage.data.get("helyx.servers")!).activeKey).toBe(serverKeyOf(serverB));

    // Switching back to alpha restores its saved draft, and tapping a dead/disconnected active server retries connect.
    const backToA = store.selectServer(serverKeyOf(serverA));
    await settle();
    expect(await backToA).toBe(true);
    expect(store.getState().drafts).toEqual({ "s-alpha": "alpha secret draft" });
    const switchBackToB = store.selectServer(serverKeyOf(serverB));
    await settle();
    expect(await switchBackToB).toBe(true);

    // 4. Stale concurrent switch paused inside connectPaired (not before disconnect) is superseded cleanly.
    let resolveAlpha!: () => void;
    let alphaEnteredConnect!: () => void;
    const alphaInConnect = new Promise<void>((r) => { alphaEnteredConnect = r; });
    connectPaired.mockImplementationOnce(
      () =>
        new Promise<void>((r) => {
          alphaEnteredConnect();
          resolveAlpha = r;
        }),
    );
    const slowA = store.selectServer(serverKeyOf(serverA));
    await alphaInConnect;
    const fastB = store.selectServer(serverKeyOf(serverB));
    await settle();
    resolveAlpha();
    expect(await slowA).toBe(false);
    expect(await fastB).toBe(true);
    expect(store.getState().server?.name).toBe("beta");

    // 5. Pairing a 3rd server keeps alpha and beta and preserves their OTA pinned keys.
    store.setAddServerOpen(true);
    const paired3 = store.pair(MOCK_LINK);
    await settle();
    expect(await paired3).toBe(true);
    expect(store.getState().servers.map((s) => s.name)).toEqual(["alpha", "beta", "studio"]);
    expect(store.getState().server?.name).toBe("studio");
    expect(store.getState().addServerOpen).toBe(false);
    expect(await storage.get("helyx.ota.signingKey.paired_3a_alpha")).toBe("pub-a");
    expect(await storage.get("helyx.ota.signingKey.paired_3a_beta")).toBe("pub-b");

    // 6. A failed pair while already paired restores the active server instead of stranding at unpaired,
    //    and closing AddServerModal clears pairError without erasing unrelated connectError.
    vi.spyOn(bridge, "connectPair").mockRejectedValueOnce(new Error("token expired"));
    expect(await store.pair(MOCK_LINK)).toBe(false);
    await settle();
    expect(store.getState().phase).toBe("ready");
    expect(store.getState().server?.name).toBe("studio");
    expect(store.getState().pairError).toMatch(/token expired/);
    expect(store.getState().connectError).toMatch(/token expired/);
    store.setAddServerOpen(false);
    expect(store.getState().pairError).toBeNull();
    expect(store.getState().connectError).toMatch(/token expired/);
    store.clearConnectError();
    expect(store.getState().connectError).toBeNull();

    // 7. Forgetting an inactive server preserves the active connection, serverGen, and clears its draft + OTA pin.
    const forgetPairing = vi.spyOn(bridge, "forgetPairing");
    const disconnect = vi.spyOn(bridge, "disconnect");
    const genActive = store.getState().serverGen;
    await store.forgetServer(serverKeyOf(serverA));
    expect(forgetPairing).toHaveBeenCalledWith("alpha");
    expect(disconnect).not.toHaveBeenCalled();
    expect(store.getState().serverGen).toBe(genActive);
    expect(store.getState().servers.map((s) => s.name)).toEqual(["beta", "studio"]);
    expect(await storage.get("helyx.ota.signingKey.paired_3a_alpha")).toBe("");
    expect(await storage.get("helyx.ota.signingKey.paired_3a_beta")).toBe("pub-b");

    // 8. Forgetting the active server switches cleanly to the remaining server (1 left -> launcher stays closed).
    const forgotActive = store.forget();
    await settle();
    await forgotActive;
    expect(store.getState().phase).toBe("ready");
    expect(store.getState().server?.name).toBe("beta");
    expect(store.getState().servers.map((s) => s.name)).toEqual(["beta"]);
    expect(store.getState().launcherOpen).toBe(false);

    // 9. Forgetting the last remaining server writes an authoritative empty list and returns to unpaired.
    await store.forget();
    expect(store.getState().phase).toBe("unpaired");
    expect(store.getState().servers).toEqual([]);
    expect(JSON.parse(storage.data.get("helyx.servers")!)).toEqual({
      version: 1,
      activeKey: null,
      servers: [],
    });
    expect(storage.data.get("helyx.server")).toBe("");

    // 10. Capacity cap rejects adding beyond MAX_SAVED_SERVERS without dropping the active server.
    const fullList: ServerConfig[] = Array.from({ length: MAX_SAVED_SERVERS }, (_, i) => ({
      kind: "paired",
      name: `srv-${i}`,
      routes: [{ host: `10.0.0.${i + 1}`, port: 7878 }],
      pairedAt: i + 1,
      routesPersisted: true,
    }));
    const full = await setup({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(fullList[0]), servers: fullList }),
    });
    await settle();
    expect(await full.store.pair(MOCK_LINK)).toBe(false);
    expect(full.store.getState().connectError).toMatch(/Maximum of 32/);
    expect(full.store.getState().server?.name).toBe("srv-0");
  });

  function createObservedStore(initial: Record<string, string> = {}) {
    const base = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    let emit!: (s: ReturnType<Store["getState"]>["snapshot"]) => void;
    const origListen = base.addSnapshotListener.bind(base);
    const bridge = Object.create(base) as typeof base;
    bridge.addSnapshotListener = (listener) => {
      emit = listener;
      return origListen(listener);
    };
    const storage = memory(initial);
    const store = new Store({ bridge, storage });
    return { store, bridge, storage, emit: (s: ReturnType<Store["getState"]>["snapshot"]) => emit(s) };
  }

  function makeTestOta(opts: {
    storage: ReturnType<typeof memory>;
    serverKey: () => string;
    legacyServerKey?: () => string | null;
    manifestUrl: string;
    publicKey: string;
  }) {
    return new OtaController({
      storage: opts.storage,
      updates: {
        currentVersion: () => "0.4.0",
        runtimeVersion: () => "0.4.0",
        isEnabled: () => true,
        isEmbedded: () => true,
        fetchUpdate: async () => true,
        reload: async () => {},
        prepareRollback: async () => true,
      },
      serverKey: opts.serverKey,
      legacyServerKey: opts.legacyServerKey ?? (() => null),
      manifestUrl: () => opts.manifestUrl,
      fetchJson: async () => ({
        version: "0.4.1",
        runtimeVersion: "0.4.0",
        platform: "ios",
        sha256: "ab".repeat(32),
        signature: "sig",
        publicKey: opts.publicKey,
      }),
      verifySignature: () => true,
      setTimer: (fn, ms) => setTimeout(fn, ms),
      clearTimer: (t) => clearTimeout(t as ReturnType<typeof setTimeout>),
    });
  }

  it("pairs pin-keyed servers side-by-side, preserves labels and drafts, and handles cold-start queries", async () => {
    const pinA = "A".repeat(43);
    const pinB = "B".repeat(43);
    const linkA = makeLink({ a: "10.0.0.1:7878", t: "tok-a", p: pinA, n: "iphone" });
    const linkB = makeLink({ a: "10.0.0.2:7878", t: "tok-b", p: pinB, n: "iphone" });

    // Two distinct servers both using default device name "iphone" pair side-by-side under pin-keyed slots.
    const { store, bridge, storage, emit } = createObservedStore();
    await store.boot();

    const pA = store.pair(linkA, [], "Fieldnotes");
    await settle();
    expect(await pA).toBe(true);
    const pB = store.pair(linkB);
    await settle();
    expect(await pB).toBe(true);

    expect(store.getState().servers).toHaveLength(2);
    const [srvA, srvB] = store.getState().servers;
    expect(serverKeyOf(srvA)).toBe(`paired:pin:${pinA}`);
    expect(serverKeyOf(srvB)).toBe(`paired:pin:${pinB}`);
    expect(srvA.kind === "paired" && pairingStorageIdOf(srvA)).toBe(`pin.${pinA}`);
    expect(srvB.kind === "paired" && pairingStorageIdOf(srvB)).toBe(`pin.${pinB}`);
    expect(serverDisplayName(srvA)).toBe("Fieldnotes");
    expect(serverDisplayName(srvB)).toBe("iphone");

    // Auto-labeling from ui.screens title sets unset label without overwriting user-provided label,
    // and does NOT abort an in-flight mobileRequest (which compares serverKeyOf, not object identity).
    let nextReqSend = 500;
    const origInvokeOp = bridge.invokeOp.bind(bridge);
    bridge.invokeOp = vi.fn(async () => ++nextReqSend);
    const inFlightOta = store.mobileRequest("ios");
    await Promise.resolve();
    await store.setServerLabel(serverKeyOf(srvA), "Overwritten", { onlyIfUnset: true });
    await store.setServerLabel(serverKeyOf(srvB), "Finance", { onlyIfUnset: true });
    emit({
      ...store.getState().snapshot,
      outcomes: [{ send: nextReqSend, outcome: { type: "ok" } }],
      replies: [{ type: "custom", send: nextReqSend, op: "mobile.manifest", json: JSON.stringify({ version: "0.4.1" }) }],
    });
    await expect(inFlightOta).resolves.toMatchObject({ version: "0.4.1" });
    bridge.invokeOp = origInvokeOp;
    expect(serverDisplayName(store.getState().servers[0])).toBe("Fieldnotes");
    expect(serverDisplayName(store.getState().servers[1])).toBe("Finance");

    // waitForStarted cancels immediately (null) when switching servers mid-start,
    // and selecting the already-connected server during a label write does not reconnect.
    const startIdForSwitch = await store.startThread({ cwd: "/repo", model: null, prompt: "Switch", effort: null });
    expect(startIdForSwitch).not.toBeNull();
    const waiting = store.waitForStarted(startIdForSwitch!, 10_000);
    const connectPaired = vi.spyOn(bridge, "connectPaired");
    const swToA = store.selectServer(serverKeyOf(srvA));
    await settle();
    expect(await swToA).toBe(true);
    expect(await waiting).toBeNull();
    expect(connectPaired).toHaveBeenCalledWith(`pin.${pinA}`, []);

    connectPaired.mockClear();
    const labelWrite = store.setServerLabel(serverKeyOf(srvA), "Fieldnotes Renamed");
    const tapActiveDuringLabel = store.selectServer(serverKeyOf(srvA));
    await Promise.all([labelWrite, tapActiveDuringLabel]);
    expect(await tapActiveDuringLabel).toBe(true);
    expect(connectPaired).not.toHaveBeenCalled();
    await store.setServerLabel(serverKeyOf(srvA), "Fieldnotes");

    // Tapping an active server whose connection dropped retries connectPaired AND preserves unsent drafts.
    connectPaired.mockClear();
    store.setDraft("s-hero", "important unsent draft");
    emit({ ...store.getState().snapshot, connected: false, line: "reconnecting" });
    const retryA = store.selectServer(serverKeyOf(srvA));
    await settle();
    expect(await retryA).toBe(true);
    expect(connectPaired).toHaveBeenCalledTimes(1);
    expect(store.getState().drafts["s-hero"]).toBe("important unsent draft");

    // Terminal handshake failure after connectPair returns false, restores active server, and persists no phantom server.
    const badLink = makeLink({ a: "10.0.0.3:7878", t: "bad-tok", p: "C".repeat(43), n: "iphone" });
    vi.spyOn(bridge, "connectPair").mockImplementationOnce(async () => {
      setTimeout(() => {
        emit({ ...store.getState().snapshot, connected: false, line: "error", terminalError: "bad token" });
      }, 10);
      return "iphone";
    });
    const failedPair = store.pair(badLink);
    await settle();
    expect(await failedPair).toBe(false);
    expect(store.getState().servers).toHaveLength(2);
    expect(store.getState().server ? serverKeyOf(store.getState().server!) : null).toBe(serverKeyOf(srvA));
    expect(store.getState().pairError).toBe("bad token");
    store.clearConnectError();

    // Re-pairing the first server keeps its position in place AND removes any duplicate entry for the same pin
    // (e.g. a pinless legacy entry whose native pin resolves on boot to the same pin as an existing entry).
    const legacyPinlessA: ServerConfig = {
      kind: "paired",
      name: "iphone-old",
      routes: [{ host: "10.0.0.1", port: 7878 }],
      pairedAt: 1,
    };
    const dupBridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    vi.spyOn(dupBridge, "pairingPin").mockImplementation(async (id) => (id === "iphone-old" ? pinA : null));
    const dupStorage = memory({
      "helyx.servers": JSON.stringify({
        version: 1,
        activeKey: serverKeyOf(legacyPinlessA),
        servers: [legacyPinlessA, srvB, { ...srvA, name: "iphone-dup" }],
      }),
    });
    const dupStore = new Store({ bridge: dupBridge, storage: dupStorage });
    await dupStore.boot({ skipLauncher: true });
    await settle();
    expect(dupStore.getState().servers).toHaveLength(3);
    const rePairA = dupStore.pair(linkA);
    await settle();
    expect(await rePairA).toBe(true);
    expect(dupStore.getState().servers.map(serverKeyOf)).toEqual([serverKeyOf(srvA), serverKeyOf(srvB)]);
    expect(JSON.parse(dupStorage.data.get("helyx.servers")!).servers.map(serverKeyOf)).toEqual([
      serverKeyOf(srvA),
      serverKeyOf(srvB),
    ]);

    // Cold-start boot({ initialServerQuery }) connects directly to the queried server with launcher closed.
    const coldBridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    const coldConnect = vi.spyOn(coldBridge, "connectPaired");
    const coldStore = new Store({
      bridge: coldBridge,
      storage: memory({ "helyx.servers": storage.data.get("helyx.servers")! }),
    });
    await coldStore.boot({ initialServerQuery: "Finance" });
    await settle();
    expect(coldStore.getState().launcherOpen).toBe(false);
    expect(coldStore.getState().server ? serverDisplayName(coldStore.getState().server!) : null).toBe("Finance");
    expect(coldConnect).toHaveBeenCalledTimes(1);
    expect(coldConnect).toHaveBeenCalledWith(`pin.${pinB}`, []);
  });

  it("serializes concurrent switches, pairs, forgets, storage failures, and tunnelDirty recovery without losing drafts", async () => {
    const pinA = "A".repeat(43);
    const pinB = "B".repeat(43);
    const srvA: ServerConfig = { kind: "paired", name: "iphone", label: "Fieldnotes", pin: pinA, routes: [{ host: "10.0.0.1", port: 7878 }], pairedAt: 1, routesPersisted: true };
    const srvB: ServerConfig = { kind: "paired", name: "iphone", label: "Finance", pin: pinB, routes: [{ host: "10.0.0.2", port: 7878 }], pairedAt: 2, routesPersisted: true };
    const badLink = makeLink({ a: "10.0.0.3:7878", t: "bad-tok", p: "C".repeat(43), n: "iphone" });

    const installedRec = JSON.stringify({ v: "1.2.0", s: serverKeyOf(srvB) });
    const failureRec = JSON.stringify({ v: "1.1.0", s: serverKeyOf(srvB) });
    const { store, bridge, storage, emit } = createObservedStore({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(srvA), servers: [srvA, srvB] }),
      "helyx.ota.installedVersion": installedRec,
      "helyx.ota.pendingFailure": failureRec,
    });
    await store.boot({ skipLauncher: true });
    await settle();

    // Delayed pairingName cannot override a newer selectServer.
    let resolveName!: (name: string) => void;
    vi.spyOn(bridge, "pairingName").mockImplementationOnce(() => new Promise((r) => { resolveName = r; }));
    const slowPair = store.pair(badLink);
    const swToB = store.selectServer(serverKeyOf(srvB));
    await settle();
    resolveName("iphone");
    expect(await slowPair).toBe(false);
    expect(await swToB).toBe(true);
    expect(store.getState().server ? serverKeyOf(store.getState().server!) : null).toBe(serverKeyOf(srvB));

    // Old server snapshots/searchHits emitted while switch awaits persistence must not leak into target.
    let releasePersist!: () => void;
    let markEnteredPersist!: () => void;
    const enteredPersist = new Promise<void>((r) => { markEnteredPersist = r; });
    const origSet = storage.set.bind(storage);
    storage.set = async (k, v) => {
      if (k === "helyx.servers") {
        markEnteredPersist();
        await new Promise<void>((r) => { releasePersist = r; });
      }
      return origSet(k, v);
    };
    const swLeak = store.selectServer(serverKeyOf(srvA));
    await enteredPersist;
    emit({
      ...store.getState().snapshot,
      replies: [{ type: "sessionsSearch", hits: [{ id: "leaked", cwd: "/", model: "m", mtime: 1, snippet: "from B" }] }],
    });
    expect(store.getState().searchHits).toBeNull();
    storage.set = origSet;
    releasePersist();
    await settle();
    expect(await swLeak).toBe(true);

    // Storage write failure during selectServer recovers to previous server instead of stranding at connecting.
    storage.set = async (k, v) => {
      if (k === "helyx.servers") throw new Error("disk full");
      return origSet(k, v);
    };
    const failedSwitch = store.selectServer(serverKeyOf(srvB));
    await settle();
    expect(await failedSwitch).toBe(false);
    expect(store.getState().phase).toBe("ready");
    expect(store.getState().server ? serverKeyOf(store.getState().server!) : null).toBe(serverKeyOf(srvA));
    expect(store.getState().connectError).toMatch(/Could not save/);
    storage.set = origSet;
    store.clearConnectError();

    // Mirror write failure after authoritative `helyx.servers` succeeds keeps switch durable.
    storage.set = async (k, v) => {
      if (k === "helyx.server") throw new Error("mirror failed");
      return origSet(k, v);
    };
    const swMirrorFail = store.selectServer(serverKeyOf(srvB));
    await settle();
    expect(await swMirrorFail).toBe(true);
    expect(JSON.parse(storage.data.get("helyx.servers")!).activeKey).toBe(serverKeyOf(srvB));
    storage.set = origSet;
    const backToA = store.selectServer(serverKeyOf(srvA));
    await settle();
    expect(await backToA).toBe(true);

    // Concurrent pair(Studio) persist + selectServer(srvB): BOTH memory and disk retain Studio with Beta active.
    const pinStudio = "D".repeat(43);
    const linkStudio = makeLink({ a: "10.0.0.4:7878", t: "tok-s", p: pinStudio, n: "studio" });
    let releaseStudioPersist!: () => void;
    let markStudioPersist!: () => void;
    const studioInPersist = new Promise<void>((r) => { markStudioPersist = r; });
    storage.set = async (k, v) => {
      if (k === "helyx.servers" && v.includes(pinStudio)) {
        markStudioPersist();
        await new Promise<void>((r) => { releaseStudioPersist = r; });
      }
      return origSet(k, v);
    };
    const pairingStudio = store.pair(linkStudio, [], "Studio");
    await settle();
    await studioInPersist;
    const racingSelectB = store.selectServer(serverKeyOf(srvB));
    storage.set = origSet;
    releaseStudioPersist();
    await settle();
    expect(await pairingStudio).toBe(false);
    expect(await racingSelectB).toBe(true);
    expect(store.getState().servers.map(serverKeyOf)).toContain(`paired:pin:${pinStudio}`);
    expect(JSON.parse(storage.data.get("helyx.servers")!).servers.map(serverKeyOf)).toContain(`paired:pin:${pinStudio}`);
    expect(JSON.parse(storage.data.get("helyx.servers")!).activeKey).toBe(serverKeyOf(srvB));

    // Failed forgetServer does NOT delete native credentials; retry deletes them.
    const forgetGuardSpy = vi.spyOn(bridge, "forgetPairing");
    storage.set = async (k, v) => {
      if (k === "helyx.servers") throw new Error("disk full");
      return origSet(k, v);
    };
    await store.forgetServer(`paired:pin:${pinStudio}`);
    expect(forgetGuardSpy).not.toHaveBeenCalledWith(`pin.${pinStudio}`);
    storage.set = origSet;
    await store.forgetServer(`paired:pin:${pinStudio}`);
    expect(forgetGuardSpy).toHaveBeenCalledWith(`pin.${pinStudio}`);
    // OTA history survives server switches and inactive server removal.
    expect(await storage.get("helyx.ota.installedVersion")).toBe(installedRec);
    expect(await storage.get("helyx.ota.pendingFailure")).toBe(failureRec);
    const backToA2 = store.selectServer(serverKeyOf(srvA));
    await settle();
    expect(await backToA2).toBe(true);

    // Overlapping forgetServer(active) + selectServer(srvB) completes removal and does not resurrect srvA.
    let resolveUnreg!: (n: number) => void;
    let markEnteredUnreg!: () => void;
    const enteredUnreg = new Promise<void>((r) => { markEnteredUnreg = r; });
    await storage.set("helyx.push.device", "dev-1");
    vi.spyOn(bridge, "pushUnregister").mockImplementationOnce(
      () => new Promise((r) => { markEnteredUnreg(); resolveUnreg = r; }),
    );
    const forgetPairingSpy = vi.spyOn(bridge, "forgetPairing");
    const forgettingA = store.forgetServer(serverKeyOf(srvA));
    await enteredUnreg;
    const racingB = store.selectServer(serverKeyOf(srvB));
    await settle();
    resolveUnreg(999);
    await forgettingA;
    expect(await racingB).toBe(true);
    expect(forgetPairingSpy).toHaveBeenCalledWith(`pin.${pinA}`);
    expect(store.getState().servers.map(serverKeyOf)).toEqual([serverKeyOf(srvB)]);
    expect(store.getState().server ? serverKeyOf(store.getState().server!) : null).toBe(serverKeyOf(srvB));
    // OTA history also survives active server removal while another server remains.
    expect(await storage.get("helyx.ota.installedVersion")).toBe(installedRec);
    expect(await storage.get("helyx.ota.pendingFailure")).toBe(failureRec);

    // Overlapping active forget(A) + inactive forget(B) leaves only C in memory & disk; re-pairing active C preserves drafts.
    const srvC1: ServerConfig = { kind: "paired", name: "a", pin: "1".repeat(43), routes: [{ host: "10.0.1.1", port: 7878 }], pairedAt: 1, routesPersisted: true };
    const srvC2: ServerConfig = { kind: "paired", name: "b", pin: "2".repeat(43), routes: [{ host: "10.0.1.2", port: 7878 }], pairedAt: 2, routesPersisted: true };
    const srvC3: ServerConfig = { kind: "paired", name: "c", pin: "3".repeat(43), routes: [{ host: "10.0.1.3", port: 7878 }], pairedAt: 3, routesPersisted: true };
    const overlapCtx = await setup({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(srvC1), servers: [srvC1, srvC2, srvC3] }),
    });
    await settle();
    const f1 = overlapCtx.store.forgetServer(serverKeyOf(srvC1));
    const f2 = overlapCtx.store.forgetServer(serverKeyOf(srvC2));
    await settle();
    await Promise.all([f1, f2]);
    expect(overlapCtx.store.getState().servers.map(serverKeyOf)).toEqual([serverKeyOf(srvC3)]);
    expect(overlapCtx.store.getState().server ? serverKeyOf(overlapCtx.store.getState().server!) : null).toBe(serverKeyOf(srvC3));
    expect(JSON.parse(overlapCtx.storage.data.get("helyx.servers")!).servers.map(serverKeyOf)).toEqual([serverKeyOf(srvC3)]);

    overlapCtx.store.setDraft("s-hero", "keep this draft across re-pair");
    const repairC = overlapCtx.store.pair(makeLink({ a: "10.0.1.3:7878", t: "tok-c", p: "3".repeat(43), n: "c" }));
    await settle();
    expect(await repairC).toBe(true);
    expect(overlapCtx.store.getState().drafts["s-hero"]).toBe("keep this draft across re-pair");

    // Double forget (1 server), forget + select same server (2 servers), and failed active forget preserving mid-save draft edits.
    const dbl1 = await setup({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(srvC1), servers: [srvC1] }),
      "helyx.push.device": "dev-dbl",
    });
    await settle();
    const df1a = dbl1.store.forget();
    const df1b = dbl1.store.forget();
    await settle();
    await Promise.all([df1a, df1b]);
    expect(dbl1.store.getState().phase).toBe("unpaired");
    expect(dbl1.store.getState().server).toBeNull();
    expect(dbl1.store.getState().snapshot.records).toEqual([]);

    const dbl2 = await setup({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(srvC1), servers: [srvC1, srvC2] }),
      "helyx.push.device": "dev-dbl",
    });
    await settle();
    const df2a = dbl2.store.forgetServer(serverKeyOf(srvC1));
    const selRemoved = dbl2.store.selectServer(serverKeyOf(srvC1));
    await settle();
    await Promise.all([df2a, selRemoved]);
    expect(dbl2.store.getState().phase).toBe("ready");
    expect(dbl2.store.getState().server ? serverKeyOf(dbl2.store.getState().server!) : null).toBe(serverKeyOf(srvC2));
    expect(dbl2.store.getState().servers.map(serverKeyOf)).toEqual([serverKeyOf(srvC2)]);

    dbl2.store.setDraft("s-hero", "draft before forget");
    const origDbl2Set = dbl2.storage.set.bind(dbl2.storage);
    let releaseForgetFail!: () => void;
    let enteredForgetSave!: () => void;
    const forgetSaveStarted = new Promise<void>((r) => { enteredForgetSave = r; });
    dbl2.storage.set = async (k, v) => {
      if (k === "helyx.servers") {
        enteredForgetSave();
        await new Promise<void>((r) => { releaseForgetFail = r; });
        throw new Error("disk full");
      }
      return origDbl2Set(k, v);
    };
    const failedForget = dbl2.store.forget();
    await settle();
    await forgetSaveStarted;
    dbl2.store.setDraft("s-hero", "latest edit during failed forget");
    releaseForgetFail();
    await settle();
    await failedForget;
    expect(dbl2.store.getState().drafts["s-hero"]).toBe("latest edit during failed forget");

    // Interrupted switches during pushUnregister, delayed disconnect, and 32-server cap error
    // always reconnect instead of leaving a closed tunnel marked connected.
    const tdCtx = await setup({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(srvC1), servers: [srvC1, srvC2] }),
      "helyx.push.device": "dev-td",
    });
    await settle();
    const tdConnect = vi.spyOn(tdCtx.bridge, "connectPaired");

    // (a) Switch B -> switch back to A during pushUnregister reconnects A so push re-registers.
    let resolveUnregTd!: (n: number) => void;
    let enteredUnregTd!: () => void;
    const unregTdStarted = new Promise<void>((r) => { enteredUnregTd = r; });
    vi.spyOn(tdCtx.bridge, "pushUnregister").mockImplementationOnce(
      () => new Promise<number>((r) => { enteredUnregTd(); resolveUnregTd = r; }),
    );
    tdConnect.mockClear();
    const swB1 = tdCtx.store.selectServer(serverKeyOf(srvC2));
    await unregTdStarted;
    const swBackA1 = tdCtx.store.selectServer(serverKeyOf(srvC1));
    resolveUnregTd(77);
    await settle();
    expect(await swB1).toBe(false);
    expect(await swBackA1).toBe(true);
    expect(tdConnect).toHaveBeenCalledWith(`pin.${"1".repeat(43)}`, []);

    // (b) Switch B -> switch back to A during delayed disconnect reconnects A (bridge stays open).
    let releaseDisc!: () => void;
    let enteredDisc!: () => void;
    const discStarted = new Promise<void>((r) => { enteredDisc = r; });
    const origDisc = tdCtx.bridge.disconnect.bind(tdCtx.bridge);
    vi.spyOn(tdCtx.bridge, "disconnect").mockImplementationOnce(async () => {
      await origDisc();
      await new Promise<void>((r) => { releaseDisc = r; enteredDisc(); });
    });
    tdConnect.mockClear();
    const swB2 = tdCtx.store.selectServer(serverKeyOf(srvC2));
    await settle();
    await discStarted;
    const swBackA2 = tdCtx.store.selectServer(serverKeyOf(srvC1));
    releaseDisc();
    await settle();
    expect(await swB2).toBe(false);
    expect(await swBackA2).toBe(true);
    expect(tdConnect).toHaveBeenCalledWith(`pin.${"1".repeat(43)}`, []);
    await expect(tdCtx.bridge.follow("s-hero")).resolves.toBeUndefined();

    // (c) 32-server cap error interrupting a switch during delayed disconnect restores the active tunnel and drafts.
    const capServers: ServerConfig[] = Array.from({ length: MAX_SAVED_SERVERS }, (_, i) => ({
      kind: "paired",
      name: `cap-${i}`,
      pin: String(i).padStart(43, "0"),
      routes: [{ host: `10.0.2.${i + 1}`, port: 7878 }],
      pairedAt: i + 1,
      routesPersisted: true,
    }));
    const capCtx = await setup({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(capServers[0]), servers: capServers }),
    });
    await settle();
    let releaseCapDisc!: () => void;
    let enteredCapDisc!: () => void;
    const capDiscStarted = new Promise<void>((r) => { enteredCapDisc = r; });
    const origCapDisc = capCtx.bridge.disconnect.bind(capCtx.bridge);
    vi.spyOn(capCtx.bridge, "disconnect").mockImplementationOnce(async () => {
      await origCapDisc();
      await new Promise<void>((r) => { releaseCapDisc = r; enteredCapDisc(); });
    });
    const capConnect = vi.spyOn(capCtx.bridge, "connectPaired");
    capCtx.store.setDraft("s-hero", "draft kept across cap recovery");
    const capSw = capCtx.store.selectServer(serverKeyOf(capServers[1]));
    await capDiscStarted;
    const capPair = capCtx.store.pair(MOCK_LINK);
    releaseCapDisc();
    await settle();
    expect(await capSw).toBe(false);
    expect(await capPair).toBe(false);
    expect(capConnect).toHaveBeenCalledWith(`pin.${"0".padStart(43, "0")}`, []);
    expect(capCtx.store.getState().drafts["s-hero"]).toBe("draft kept across cap recovery");
    await expect(capCtx.bridge.follow("s-hero")).resolves.toBeUndefined();
  });

  it("isolates OTA signing keys across servers, migrates legacy keys fail-closed, and aborts on mid-check switches", async () => {
    // Two local servers on the same host & different ports get isolated OTA pins and preserve OTA history keys.
    const portCtx = await setup();
    const installedRec = JSON.stringify({ v: "1.2.0", s: "local:127.0.0.1:7878" });
    const failureRec = JSON.stringify({ v: "1.1.0", s: "local:127.0.0.1:7878" });
    await portCtx.storage.set("helyx.ota.installedVersion", installedRec);
    await portCtx.storage.set("helyx.ota.pendingFailure", failureRec);

    const l1 = portCtx.store.connectLocal("127.0.0.1", 7878, "tok1", [], "Local One");
    await settle();
    expect(await l1).toBe(true);
    const l2 = portCtx.store.connectLocal("127.0.0.1", 7879, "tok2", [], "Local Two");
    await settle();
    expect(await l2).toBe(true);
    await portCtx.storage.set("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7878", "pin-7878");
    await portCtx.storage.set("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7879", "pin-7879");
    const forgotL2 = portCtx.store.forgetServer("local:127.0.0.1:7879");
    await settle();
    await forgotL2;
    expect(await portCtx.storage.get("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7878")).toBe("pin-7878");
    expect(await portCtx.storage.get("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7879")).toBe("");
    expect(await portCtx.storage.get("helyx.ota.installedVersion")).toBe(installedRec);
    expect(await portCtx.storage.get("helyx.ota.pendingFailure")).toBe(failureRec);

    // Failed local boot migration fails closed while write fails; a newly added port :7879 NEVER steals :7878's
    // legacy pin; once storage recovers, :7878 migrates, deletes the old key, and rejects a mismatched signing key.
    const failMigStorage = memory({
      "helyx.server": JSON.stringify({
        kind: "local",
        name: "127.0.0.1",
        routes: [{ host: "127.0.0.1", port: 7878 }],
        token: "tok",
      }),
      "helyx.ota.signingKey.local_3a_127.0.0.1": "pinned-legacy-pub",
    });
    const origFailMigSet = failMigStorage.set.bind(failMigStorage);
    failMigStorage.set = async (k, v) => {
      if (k === "helyx.ota.signingKey.local_3a_127.0.0.1_3a_7878") throw new Error("transient write failure");
      return origFailMigSet(k, v);
    };
    const failMigStore = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: failMigStorage,
    });
    await failMigStore.boot();
    await settle();
    const failClosedOta = makeTestOta({
      storage: failMigStorage,
      serverKey: () => serverKeyOf(failMigStore.getState().server!),
      legacyServerKey: () => failMigStore.getState().server?.legacyOtaScope ?? null,
      manifestUrl: "https://127.0.0.1:7878/ota/manifest",
      publicKey: "attacker-pub",
    });
    expect(await failClosedOta.checkForUpdate()).toEqual({
      state: "error",
      reason: "Could not migrate legacy OTA signing key.",
    });
    const addPeer7879 = failMigStore.connectLocal("127.0.0.1", 7879, "tok-7879");
    await settle();
    expect(await addPeer7879).toBe(true);
    expect(failMigStore.getState().server?.legacyOtaScope).toBeUndefined();
    const ota7879 = makeTestOta({
      storage: failMigStorage,
      serverKey: () => serverKeyOf(failMigStore.getState().server!),
      legacyServerKey: () => failMigStore.getState().server?.legacyOtaScope ?? null,
      manifestUrl: "https://127.0.0.1:7879/ota/manifest",
      publicKey: "port-7879-pub",
    });
    expect((await ota7879.checkForUpdate()).state).toBe("available");
    expect(await failMigStorage.get("helyx.ota.signingKey.local_3a_127.0.0.1")).toBe("pinned-legacy-pub");
    const back7878 = failMigStore.selectServer("local:127.0.0.1:7878");
    await settle();
    expect(await back7878).toBe(true);
    failMigStorage.set = origFailMigSet;
    expect(await failClosedOta.checkForUpdate()).toEqual({
      state: "error",
      reason: "The server's signing key does not match the pinned key.",
    });
    expect(await failMigStorage.get("helyx.ota.signingKey.local_3a_127.0.0.1")).toBe("");

    // Failed paired OTA migration retains legacyOtaScope across restart, completes on recovery, and rejects attacker key.
    const pairedMigStorage = memory({
      "helyx.server": SAVED_SERVER,
      "helyx.ota.signingKey.paired_3a_studio": "pinned-paired-pub",
    });
    const origPairedSet = pairedMigStorage.set.bind(pairedMigStorage);
    pairedMigStorage.set = async (k, v) => {
      if (k.includes("paired_3a_pin_3a_")) throw new Error("transient write failure");
      return origPairedSet(k, v);
    };
    const pmStore1 = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: pairedMigStorage,
    });
    await pmStore1.boot();
    await settle();
    expect(pmStore1.getState().server?.legacyOtaScope).toBe("paired:studio");
    pairedMigStorage.set = origPairedSet;
    const pmStore2 = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: pairedMigStorage,
    });
    await pmStore2.boot();
    await settle();
    expect(pmStore2.getState().server?.legacyOtaScope).toBeUndefined();
    expect(await pairedMigStorage.get("helyx.ota.signingKey.paired_3a_studio")).toBe("");
    const pmOta = makeTestOta({
      storage: pairedMigStorage,
      serverKey: () => serverKeyOf(pmStore2.getState().server!),
      legacyServerKey: () => pmStore2.getState().server?.legacyOtaScope ?? null,
      manifestUrl: "https://192.168.1.20:7878/ota/manifest",
      publicKey: "attacker-pub",
    });
    expect(await pmOta.checkForUpdate()).toEqual({
      state: "error",
      reason: "The server's signing key does not match the pinned key.",
    });

    // Normal single-use local migration deletes old key so adding :7879, forgetting :7878, and restarting
    // never transfers :7878's pin to :7879.
    const legacyLocalStorage = memory({
      "helyx.server": JSON.stringify({
        kind: "local",
        name: "127.0.0.1",
        routes: [{ host: "127.0.0.1", port: 7878 }],
        token: "tok",
      }),
      "helyx.ota.signingKey.local_3a_127.0.0.1": "pinned-legacy-pub",
      "helyx.ota.installedVersion": JSON.stringify({ v: "0.3.1", s: "local:127.0.0.1" }),
    });
    const localStore = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: legacyLocalStorage,
    });
    await localStore.boot();
    await settle();
    expect(await legacyLocalStorage.get("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7878")).toBe("pinned-legacy-pub");
    expect(await legacyLocalStorage.get("helyx.ota.signingKey.local_3a_127.0.0.1")).toBe("");
    expect(await legacyLocalStorage.get("helyx.ota.installedVersion")).toBe(
      JSON.stringify({ v: "0.3.1", s: "local:127.0.0.1:7878" }),
    );
    const add7879 = localStore.connectLocal("127.0.0.1", 7879, "tok2");
    await settle();
    expect(await add7879).toBe(true);
    await localStore.forgetServer("local:127.0.0.1:7878");
    const restartedLocal = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: legacyLocalStorage,
    });
    await restartedLocal.boot();
    await settle();
    expect(await legacyLocalStorage.get("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7879")).toBe("");

    // Mid-read server switch during checkForUpdate never copies another server's legacy pin.
    const isoStorage = memory({ "helyx.ota.signingKey.local_3a_127.0.0.1": "pin-of-7878" });
    let currentOtaScope = "local:127.0.0.1:7879";
    let currentLegacyScope: string | null = null;
    let releaseRead!: () => void;
    let readStarted!: () => void;
    const waitRead = new Promise<void>((r) => { readStarted = r; });
    const origIsoGet = isoStorage.get.bind(isoStorage);
    isoStorage.get = async (k) => {
      if (k === "helyx.ota.signingKey.local_3a_127.0.0.1_3a_7879") {
        readStarted();
        await new Promise<void>((r) => { releaseRead = r; });
      }
      return origIsoGet(k);
    };
    const isoOta = makeTestOta({
      storage: isoStorage,
      serverKey: () => currentOtaScope,
      legacyServerKey: () => currentLegacyScope,
      manifestUrl: "https://127.0.0.1:7879/ota/manifest",
      publicKey: "pub-7879",
    });
    const checkingIso = isoOta.checkForUpdate();
    await waitRead;
    currentOtaScope = "local:127.0.0.1:7878";
    currentLegacyScope = "local:127.0.0.1";
    releaseRead();
    expect(await checkingIso).toEqual({
      state: "error",
      reason: "The paired server changed during update check.",
    });
    expect(await origIsoGet("helyx.ota.signingKey.local_3a_127.0.0.1")).toBe("pin-of-7878");
    expect(await origIsoGet("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7879")).toBeNull();

    // Switching servers during the pre-enrollment SERVER_GEN check (anchored after the signing-key read)
    // aborts without enrolling the old server's pin.
    const genRaceStorage = memory();
    const origGenGet = genRaceStorage.get.bind(genRaceStorage);
    const targetPinKey = "helyx.ota.signingKey.local_3a_127.0.0.1_3a_7879";
    let sawPinnedKeyRead = false;
    let postKeyGenReads = 0;
    let genRaceScope = "local:127.0.0.1:7879";
    let releasePreEnrollGen!: () => void;
    let preEnrollGenStarted!: () => void;
    const waitPreEnrollGen = new Promise<void>((r) => { preEnrollGenStarted = r; });
    genRaceStorage.get = async (k) => {
      if (k === targetPinKey) {
        sawPinnedKeyRead = true;
      } else if (sawPinnedKeyRead && k === "helyx.ota.serverGen") {
        postKeyGenReads += 1;
        // 1: post-read identity check, 2: pre-enrollment check immediately before writing the new pin.
        if (postKeyGenReads === 2) {
          await new Promise<void>((r) => {
            releasePreEnrollGen = r;
            preEnrollGenStarted();
          });
        }
      }
      return origGenGet(k);
    };
    const genRaceOta = makeTestOta({
      storage: genRaceStorage,
      serverKey: () => genRaceScope,
      manifestUrl: "https://127.0.0.1:7879/ota/manifest",
      publicKey: "pub-7879",
    });
    const checkingGenRace = genRaceOta.checkForUpdate();
    await waitPreEnrollGen;
    genRaceScope = "local:127.0.0.1:7878";
    releasePreEnrollGen();
    expect(await checkingGenRace).toEqual({
      state: "error",
      reason: "The paired server changed during update check.",
    });
    expect(postKeyGenReads).toBe(2);
    expect(await origGenGet(targetPinKey)).toBeNull();

    // Even if legacy key deletion failed when :7878 was forgotten, next boot never gives it to :7879.
    const orphanStorage = memory({
      "helyx.servers": JSON.stringify({
        version: 1,
        activeKey: "local:127.0.0.1:7879",
        servers: [
          { kind: "local", name: "127.0.0.1", routes: [{ host: "127.0.0.1", port: 7879 }], token: "tok2" },
        ],
      }),
      "helyx.ota.signingKey.local_3a_127.0.0.1": "orphan-7878-pin",
    });
    const orphanStore = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: orphanStorage,
    });
    await orphanStore.boot();
    await settle();
    expect(await orphanStorage.get("helyx.ota.signingKey.local_3a_127.0.0.1_3a_7879")).toBeNull();
    expect(orphanStore.getState().server?.legacyOtaScope).toBeUndefined();
  });

  it("protects legacy pairings, prevents mirror resurrection, and matches waitForStarted by request ID", async () => {
    // Stale legacy `helyx.server` mirror never resurrects a forgotten server when authoritative `helyx.servers` exists.
    const pinB = "B".repeat(43);
    const srvB: ServerConfig = { kind: "paired", name: "iphone", label: "Finance", pin: pinB, routes: [{ host: "10.0.0.2", port: 7878 }], pairedAt: 2, routesPersisted: true };
    const staleLegacy = JSON.stringify({
      kind: "paired",
      name: "iphone",
      routes: [{ host: "10.0.0.99", port: 7878 }],
      pairedAt: 99,
    });
    const staleCtx = await setup({
      "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(srvB), servers: [srvB] }),
      "helyx.server": staleLegacy,
    });
    await settle();
    expect(staleCtx.store.getState().servers.some((s) => s.routes[0]?.host === "10.0.0.99")).toBe(false);

    // Failing `helyx.server` mirror cleanup when forgetting the last local server never resurrects it on restart.
    const lastLocalStorage = memory({
      "helyx.servers": JSON.stringify({
        version: 1,
        activeKey: "local:127.0.0.1:7879",
        servers: [{ kind: "local", name: "127.0.0.1", routes: [{ host: "127.0.0.1", port: 7879 }], token: "secret-tok" }],
      }),
      "helyx.server": JSON.stringify({
        kind: "local",
        name: "127.0.0.1",
        routes: [{ host: "127.0.0.1", port: 7879 }],
        token: "secret-tok",
      }),
    });
    const lastLocalStore = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: lastLocalStorage,
    });
    await lastLocalStore.boot();
    await settle();
    const origLastSet = lastLocalStorage.set.bind(lastLocalStorage);
    lastLocalStorage.set = async (k, v) => {
      if (k === "helyx.server") throw new Error("mirror delete failed");
      return origLastSet(k, v);
    };
    const forgotLastLocal = lastLocalStore.forget();
    await settle();
    await forgotLastLocal;
    lastLocalStorage.set = origLastSet;
    const afterRestart = new Store({
      bridge: createFakeMobileBridge(() => Math.floor(Date.now() / 1000)),
      storage: lastLocalStorage,
    });
    await afterRestart.boot();
    expect(afterRestart.getState().phase).toBe("unpaired");
    expect(afterRestart.getState().servers).toEqual([]);

    // Different-pin server on same LAN IP & peer name does NOT delete or overwrite a legacy entry.
    const legCtx = await setup({ "helyx.server": SAVED_SERVER });
    await settle();
    const legForget = vi.spyOn(legCtx.bridge, "forgetPairing");
    const diffPinSameLan = makeLink({ a: "192.168.1.20:7878", t: "t2", p: "E".repeat(43), n: "studio" });
    const pairedDiff = legCtx.store.pair(diffPinSameLan);
    await settle();
    expect(await pairedDiff).toBe(true);
    expect(legCtx.store.getState().servers).toHaveLength(2);
    expect(legForget).not.toHaveBeenCalled();

    // Storage write failure during matching-pin legacy upgrade preserves the legacy native slot and active server.
    const legFailCtx = await setup({ "helyx.server": SAVED_SERVER });
    await settle();
    const legFailForget = vi.spyOn(legFailCtx.bridge, "forgetPairing");
    const legOrigSet = legFailCtx.storage.set.bind(legFailCtx.storage);
    legFailCtx.storage.set = async (k, v) => {
      if (k === "helyx.servers") throw new Error("disk full");
      return legOrigSet(k, v);
    };
    const failedUpgrade = legFailCtx.store.pair(MOCK_LINK);
    await settle();
    expect(await failedUpgrade).toBe(false);
    expect(legFailForget).not.toHaveBeenCalled();
    expect(legFailCtx.store.getState().server?.name).toBe("studio");

    // waitForStarted ignores a warm deep link opening another thread mid-start and returns the new thread ID.
    const startSend = await legCtx.store.startThread({ cwd: "/repo", model: null, prompt: "New", effort: null });
    expect(startSend).not.toBeNull();
    const startedPromise = legCtx.store.waitForStarted(startSend!);
    void legCtx.store.openThread("s-hero");
    await settle();
    const startedId = await startedPromise;
    expect(startedId).toMatch(/^s-new-/);
    expect(startedId).not.toBe("s-hero");
  });
});
