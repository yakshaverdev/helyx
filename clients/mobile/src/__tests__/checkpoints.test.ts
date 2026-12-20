// The checkpoints of Helyx Code on the phone. The bare shell and safe mode
// have no product: they ask for no checkpoint and a footer has no fact. With
// the product, a thread asks when it opens and when a turn ends, and a reply
// goes to the session that asked.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MOCK_LINK, MockServer } from "../lib/mock";
import type { KeyValue } from "../lib/ota";
import { Store } from "../lib/store";
import type { TurnSummary } from "../lib/transcript";
import { checkpointOf } from "../products/coding_agent/checkpoints";
import { codingOf, codingState } from "../products/coding_agent/codingStore";
import { threadContributions } from "../products/coding_agent/thread";
import { followTurnEnds, type Product, type ShellContext } from "../shell/contributions";

const NOW_MS = 1_800_000_000_000;
const CODE: Product[] = [{ id: "coding_agent", word: "Code", ...threadContributions }];
const BARE: Product[] = [];
const DOCS = ["turn-docs-2", "turn-docs-1"];

const settle = (ms = 200) => vi.advanceTimersByTimeAsync(ms);
const turn = (key: string, extra: Partial<TurnSummary> = {}): TurnSummary => ({ index: 1, key, open: false, tools: 0, paths: [], ms: null, ...extra });

async function connected() {
  const bridge = new MockServer({ now: () => Math.floor(Date.now() / 1000), pace: 1 });
  const data = new Map<string, string>();
  const storage: KeyValue = { get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
  const store = new Store({ bridge, storage });
  await store.boot();
  const paired = store.pair(MOCK_LINK);
  await settle();
  await paired;
  return { bridge, store, list: vi.spyOn(bridge, "checkpointsList"), restore: vi.spyOn(bridge, "checkpointsRestore") };
}

const contextOf = (store: Store, id: string): ShellContext => ({ store, state: store.getState(), thread: store.threads().find((t) => t.id === id) ?? null });

/** What the thread screen does when a thread opens: the store follows it, and each product hears of it. */
async function open(store: Store, products: Product[], id: string) {
  await store.openThread(id);
  products.forEach((p) => p.onOpenThread?.(contextOf(store, id)));
}

const factsOf = (store: Store, products: Product[], id: string, summary: TurnSummary) => products.flatMap((p) => p.turnFacts?.(summary, contextOf(store, id)) ?? []);
const kept = (store: Store) => codingState(store.getState()).checkpoints;
const idsOf = (store: Store, id: string) => kept(store)[id]?.map((c) => c.turnId);

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW_MS);
});
afterEach(() => vi.useRealTimers());

describe("the bare shell", () => {
  it("asks for no checkpoint when a thread opens and when a turn ends", async () => {
    const { store, list } = await connected();
    const stop = followTurnEnds(store, BARE);
    const ended = vi.fn();
    store.onTurnEnd(ended);
    await open(store, BARE, "s-docs");
    await settle();
    await open(store, BARE, "s-hero");
    await settle();
    await store.send("s-hero", "Again", false);
    await settle(4_000);
    expect(ended).toHaveBeenCalledWith("s-hero");
    expect(list).not.toHaveBeenCalled();
    expect(kept(store)).toEqual({});
    stop();
  });

  it("gives the footer of a turn no fact", async () => {
    const { store } = await connected();
    await open(store, BARE, "s-docs");
    await codingOf(store).requestCheckpoints("s-docs");
    await settle();
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
    expect(factsOf(store, BARE, "s-docs", turn("turn-docs-1", { paths: ["a.md"] }))).toEqual([]);
  });
});

describe("Helyx Code", () => {
  it("asks for the checkpoints when a thread opens", async () => {
    const { store, list } = await connected();
    await open(store, CODE, "s-docs");
    await settle();
    expect(list.mock.calls).toEqual([["s-docs"]]);
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
  });

  it("asks again when a turn of the followed thread ends, and stops with the shell", async () => {
    const { store, list } = await connected();
    const stop = followTurnEnds(store, CODE);
    await open(store, CODE, "s-hero");
    await settle();
    expect(list.mock.calls).toEqual([["s-hero"]]);
    expect(idsOf(store, "s-hero")).toEqual([]);

    await store.send("s-hero", "Again", false);
    await settle(4_000);
    expect(list.mock.calls).toEqual([["s-hero"], ["s-hero"]]);
    expect(idsOf(store, "s-hero")).toHaveLength(1);

    stop();
    await store.send("s-hero", "Once more", false);
    await settle(4_000);
    expect(list).toHaveBeenCalledTimes(2);
  });

  it("gives a finished turn its Restore, and restores the files from its menu", async () => {
    const { store, restore } = await connected();
    await open(store, CODE, "s-docs");
    await settle();
    const facts = factsOf(store, CODE, "s-docs", turn("turn-docs-1", { paths: ["a.md", "b.md"] }));
    expect(facts.map((f) => [f.key, f.text])).toEqual([
      ["files", "2 files changed"],
      ["restore", "Restore 4be01c2"],
    ]);
    expect(facts[0].opens).toEqual({ inspector: "changes", focus: "turn:turn-docs-1" });
    expect(facts[1].menu).toMatchObject({ title: "Restore 4be01c2", items: [{ title: "Files" }] });

    facts[1].menu!.items[0].onPress();
    await settle();
    expect(restore.mock.calls).toEqual([["s-docs", "turn-docs-1"]]);
    expect(store.getState().toast).toMatchObject({ text: "Files restored", undo: true });
    store.undo();
    expect(restore).toHaveBeenLastCalledWith("s-docs", "turn-docs-2");
  });

  it("gives an open turn and a turn with no checkpoint no Restore", async () => {
    const { store } = await connected();
    await open(store, CODE, "s-docs");
    await settle();
    expect(factsOf(store, CODE, "s-docs", turn("turn-docs-2", { open: true }))).toEqual([]);
    expect(factsOf(store, CODE, "s-docs", turn("other", { paths: ["a.md"] }))).toEqual([{ key: "files", text: "1 file changed", opens: { inspector: "changes", focus: "turn" } }]);
    const [newest] = kept(store)["s-docs"];
    expect(checkpointOf(turn("unknown"), [newest])).toBeNull();
  });
});

describe("the reply of a checkpoint list", () => {
  it("goes to the session that asked, when a second thread opens before it arrives", async () => {
    const { store } = await connected();
    await open(store, BARE, "s-docs");
    await settle();
    void codingOf(store).requestCheckpoints("s-docs");
    await store.openThread("s-hero");
    await settle(60);
    expect(store.getState().snapshot.followed).toBe("s-hero");
    expect(kept(store)).toEqual({});

    await settle();
    expect(store.getState().snapshot.followed).toBe("s-hero");
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
    expect(idsOf(store, "s-hero")).toBeUndefined();
  });

  it("keeps each list with its session when two threads ask one after the other", async () => {
    const { store } = await connected();
    await open(store, CODE, "s-docs");
    await open(store, CODE, "s-hero");
    await settle();
    expect(store.getState().snapshot.followed).toBe("s-hero");
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
    expect(idsOf(store, "s-hero")).toEqual([]);
  });

  it("goes to its session when it arrives before the number of its send", async () => {
    const { store, bridge, list } = await connected();
    const send = (id: string) => MockServer.prototype.checkpointsList.call(bridge, id);
    list.mockImplementation((id) => send(id).then((n) => new Promise<number>((done) => setTimeout(() => done(n), 500))));
    void codingOf(store).requestCheckpoints("s-docs");
    await store.openThread("s-hero");
    await settle(300);
    expect(kept(store)).toEqual({});
    await settle(400);
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
    expect(idsOf(store, "s-hero")).toBeUndefined();
  });

  it("drops a reply that no request of this connection asked for", async () => {
    const { store, bridge } = await connected();
    codingOf(store);
    await bridge.checkpointsList("s-docs");
    await settle();
    expect(kept(store)).toEqual({});
  });

  it("ignores an older reply for the same session that arrives after a newer one", async () => {
    const { store, bridge } = await connected();
    const baseAdd = bridge.addSnapshotListener.bind(bridge);
    let current = store.getState().snapshot;
    const unsub = baseAdd((s) => {
      current = s;
    });
    const emit = (send: number, turnIds: string[]) => {
      const checkpoints = turnIds.map((turnId, i) => ({
        turnId,
        refName: `refs/helyx/checkpoints/s-docs/${turnId}`,
        sha: `aaa000${i}`,
        createdAt: (i + 1) * 1000,
      }));
      (store as unknown as { onSnapshot: (s: typeof current) => void }).onSnapshot({
        ...current,
        replies: [{ type: "checkpointsList", send, checkpoints }],
        outcomes: [{ send, outcome: { type: "ok" } }],
      });
    };
    const spy = vi.spyOn(bridge, "checkpointsList");
    spy.mockResolvedValueOnce(901).mockResolvedValueOnce(902);
    await codingOf(store).requestCheckpoints("s-docs");
    await codingOf(store).requestCheckpoints("s-docs");
    // Newer request (902) completes first, then older (901) arrives late.
    emit(902, ["turn-docs-3", "turn-docs-2", "turn-docs-1"]);
    expect(idsOf(store, "s-docs")).toEqual(["turn-docs-3", "turn-docs-2", "turn-docs-1"]);
    emit(901, ["turn-docs-1"]);
    expect(idsOf(store, "s-docs")).toEqual(["turn-docs-3", "turn-docs-2", "turn-docs-1"]);
    unsub();
  });

  it("keeps the checkpoints that it has when a request fails", async () => {
    const { store, bridge } = await connected();
    await codingOf(store).requestCheckpoints("s-docs");
    await settle();
    vi.spyOn(bridge, "checkpointsList").mockRejectedValueOnce(new Error("the connection is not open"));
    await codingOf(store).requestCheckpoints("s-docs");
    await settle();
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
  });
});
