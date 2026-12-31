// The checkpoints of Helyx Code on the phone. The bare shell and safe mode
// have no product: they ask for no checkpoint and a footer has no fact. With
// the product, a thread asks when it opens and when a turn ends, and a reply
// goes to the session that asked.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MOCK_LINK, createFakeMobileBridge } from "../../../../../clients/mobile/src/__tests__/fakeTransport";
import type { KeyValue } from "../../../../../clients/mobile/src/lib/secureStorage";
import { Store } from "../../../../../clients/mobile/src/lib/store";
import type { TurnSummary } from "../../../../../clients/mobile/src/lib/transcript";
import { checkpointOf } from "../checkpoints";
import { codingOf, codingState } from "../codingStore";
import { threadContributions } from "../thread";
import { createShellContext, followTurnEnds, type Product, type ShellContext } from "../../../../../clients/mobile/src/shell/contributions";

const NOW_MS = 1_800_000_000_000;
const CODE: Product[] = [{ id: "coding_agent", word: "Code", ...threadContributions }];
const BARE: Product[] = [];
const DOCS = ["turn-docs-2", "turn-docs-1"];

const settle = (ms = 200) => vi.advanceTimersByTimeAsync(ms);
const turn = (key: string, extra: Partial<TurnSummary> = {}): TurnSummary => ({ index: 1, key, open: false, tools: 0, paths: [], ms: null, ...extra });

async function connected() {
  const bridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
  const data = new Map<string, string>();
  const storage: KeyValue = { get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
  const store = new Store({ bridge, storage });
  await store.boot();
  const paired = store.pair(MOCK_LINK);
  await settle();
  await paired;
  const origInvokeOp = bridge.invokeOp.bind(bridge);
  const invoke = vi.spyOn(bridge, "invokeOp");
  const opCalls = (op: string) =>
    invoke.mock.calls.filter(([called]) => called === op).map(([, params]) => JSON.parse(params) as Record<string, unknown>);
  return { bridge, store, origInvokeOp, invoke, opCalls };
}

const contextOf = (store: Store, id: string): ShellContext =>
  createShellContext(store, store.getState(), store.threads().find((t) => t.id === id) ?? null);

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
  it("asks for no checkpoint on open or turn end and gives turn footers no facts", async () => {
    const { store, opCalls } = await connected();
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
    expect(opCalls("checkpoints.list")).toEqual([]);
    expect(kept(store)).toEqual({});
    stop();

    await open(store, BARE, "s-docs");
    await codingOf(store).requestCheckpoints("s-docs");
    await settle();
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
    expect(factsOf(store, BARE, "s-docs", turn("turn-docs-1", { paths: ["a.md"] }))).toEqual([]);
  });
});

describe("Helyx Code", () => {
  it("loads checkpoints on open, exposes Restore only for finished checkpointed turns, and restores with Undo", async () => {
    const { store, opCalls } = await connected();
    await open(store, CODE, "s-docs");
    await settle();
    expect(opCalls("checkpoints.list")).toEqual([{ session: "s-docs" }]);
    expect(idsOf(store, "s-docs")).toEqual(DOCS);

    // Open and uncheckpointed turns receive no Restore menu.
    expect(factsOf(store, CODE, "s-docs", turn("turn-docs-2", { open: true }))).toEqual([]);
    expect(factsOf(store, CODE, "s-docs", turn("other", { paths: ["a.md"] }))).toEqual([{ key: "files", text: "1 file changed", opens: { inspector: "changes", focus: "turn" } }]);
    const [newest] = kept(store)["s-docs"];
    expect(checkpointOf(turn("unknown"), [newest])).toBeNull();

    // Finished checkpointed turn exposes files + Restore menu with Undo.
    const facts = factsOf(store, CODE, "s-docs", turn("turn-docs-1", { paths: ["a.md", "b.md"] }));
    expect(facts.map((f) => [f.key, f.text])).toEqual([["files", "2 files changed"], ["restore", "Restore 4be01c2"]]);
    expect(facts[0].opens).toEqual({ inspector: "changes", focus: "turn:turn-docs-1" });
    expect(facts[1].menu).toMatchObject({ title: "Restore 4be01c2", items: [{ title: "Files" }] });

    facts[1].menu!.items[0].onPress();
    await settle();
    expect(opCalls("checkpoints.restore")).toEqual([{ session: "s-docs", turn_id: "turn-docs-1" }]);
    expect(store.getState().toast).toMatchObject({ text: "Files restored", undo: true });
    store.undo();
    expect(opCalls("checkpoints.restore").at(-1)).toEqual({ session: "s-docs", turn_id: "turn-docs-2" });
  });

  it("asks again when a turn of the followed thread ends, and stops with the shell", async () => {
    const { store, opCalls } = await connected();
    const stop = followTurnEnds(store, CODE);
    await open(store, CODE, "s-hero");
    await settle();
    expect(opCalls("checkpoints.list")).toEqual([{ session: "s-hero" }]);
    expect(idsOf(store, "s-hero")).toEqual([]);

    await store.send("s-hero", "Again", false);
    await settle(4_000);
    expect(opCalls("checkpoints.list")).toEqual([{ session: "s-hero" }, { session: "s-hero" }]);
    expect(idsOf(store, "s-hero")).toHaveLength(1);

    stop();
    await store.send("s-hero", "Once more", false);
    await settle(4_000);
    expect(opCalls("checkpoints.list")).toHaveLength(2);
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
    const { store, origInvokeOp, invoke } = await connected();
    invoke.mockImplementation((op, params) =>
      origInvokeOp(op, params).then((n) => new Promise<number>((done) => setTimeout(() => done(n), 500))),
    );
    void codingOf(store).requestCheckpoints("s-docs");
    await store.openThread("s-hero");
    await settle(300);
    expect(kept(store)).toEqual({});
    await settle(400);
    expect(idsOf(store, "s-docs")).toEqual(DOCS);
    expect(idsOf(store, "s-hero")).toBeUndefined();
  });

  it("drops unsolicited replies, keeps checkpoints on failure, and ignores older out-of-order replies", async () => {
    const { store, bridge, invoke } = await connected();
    codingOf(store);
    await bridge.invokeOp("checkpoints.list", JSON.stringify({ session: "s-docs" }));
    await settle();
    expect(kept(store), "unsolicited reply dropped").toEqual({});

    // Failed refresh retains previously loaded checkpoints.
    await codingOf(store).requestCheckpoints("s-docs");
    await settle();
    invoke.mockRejectedValueOnce(new Error("the connection is not open"));
    await codingOf(store).requestCheckpoints("s-docs");
    await settle();
    expect(idsOf(store, "s-docs"), "kept after failure").toEqual(DOCS);

    // Newer request (902) completes first, then older (901) arrives late and is ignored.
    const base = store.getState().snapshot;
    const emit = (send: number, turnIds: string[]) => {
      const checkpoints = turnIds.map((turnId, i) => ({ turn_id: turnId, ref: `refs/helyx/checkpoints/s-docs/${turnId}`, sha: `aaa000${i}`, created_at: (i + 1) * 1000 }));
      (store as unknown as { onSnapshot: (s: typeof base) => void }).onSnapshot({
        ...base,
        replies: [{ type: "custom", send, op: "checkpoints.list", json: JSON.stringify({ checkpoints }) }],
        outcomes: [{ send, outcome: { type: "ok" } }],
      });
    };
    invoke.mockResolvedValueOnce(901).mockResolvedValueOnce(902);
    await codingOf(store).requestCheckpoints("s-docs");
    await codingOf(store).requestCheckpoints("s-docs");
    emit(902, ["turn-docs-3", "turn-docs-2", "turn-docs-1"]);
    expect(idsOf(store, "s-docs")).toEqual(["turn-docs-3", "turn-docs-2", "turn-docs-1"]);
    emit(901, ["turn-docs-1"]);
    expect(idsOf(store, "s-docs"), "older reply ignored").toEqual(["turn-docs-3", "turn-docs-2", "turn-docs-1"]);
  });
});
