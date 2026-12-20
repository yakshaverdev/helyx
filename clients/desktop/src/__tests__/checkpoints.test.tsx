// @vitest-environment happy-dom
// The checkpoints of Helyx Code. The bare shell asks for none and draws no
// `Restore`. With the product, one request gives the checkpoints of all turns
// of the thread, and it runs again after each turn that ends.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Bridge } from "../lib/bridge";
import { createMockBridge } from "../lib/mock";
import { foldTurns } from "../lib/turns";
import type { Checkpoint, DesktopState, Message } from "../lib/types";
import { codingAgent } from "../products/coding_agent";
import { assignCheckpoints } from "../products/coding_agent/checkpoints";
import type { Product } from "../shell/regions";
import { Frame } from "../shell/Shell";
import { NOW, call, result, state, text, thread, user, view } from "./fixtures";

const NONE = new Set<string>();
const checkpoint = (n: number): Checkpoint => ({ turn_id: `u${n}`, ref_name: `refs/helyx/checkpoints/s1/turn-${n}`, sha: `abc000${n}`, created_at: n * 1000 });

const MESSAGES = [
  user("u1", "First"),
  call("a1", "read", { path: "a.ex" }),
  result("r1", "a1-c", "read", "ok"),
  call("a2", "bash", { command: "mix test" }),
  result("r2", "a2-c", "bash", "ok"),
  text("a3", "Done."),
  user("u2", "Second"),
  text("a4", "Working on it"),
];

describe("assignCheckpoints", () => {
  it("gives each finished turn its checkpoint and the one before", () => {
    const turns = foldTurns(MESSAGES, NONE, false);
    const map = assignCheckpoints(turns, [checkpoint(2), checkpoint(1)]);
    expect(map.get("u1")).toEqual({ checkpoint: checkpoint(1), previous: null });
    expect(map.get("u2")).toEqual({ checkpoint: checkpoint(2), previous: checkpoint(1) });
  });

  it("gives an open turn no checkpoint", () => {
    const turns = foldTurns(MESSAGES, NONE, true);
    const map = assignCheckpoints(turns, [checkpoint(1)]);
    expect(map.get("u1")?.checkpoint.turn_id).toBe("u1");
    expect(map.has("u2")).toBe(false);
  });

  it("does not attach an unrelated checkpoint to a failed turn", () => {
    const turns = foldTurns(MESSAGES, NONE, false);
    const map = assignCheckpoints(turns, [checkpoint(7)]);
    expect(map.has("u1")).toBe(false);
    expect(map.has("u2")).toBe(false);
  });

  it("shows no Restore for a thread with no checkpoint", () => {
    expect(assignCheckpoints(foldTurns(MESSAGES, NONE, false), []).size).toBe(0);
  });

  it("preserves the previous checkpoint across a pre-steer prompt with no checkpoint", () => {
    const steered = [
      user("u1", "First"),
      text("a1", "Done."),
      user("u2", "Second"),
      text("a2", "Halfway"),
      user("u3", "Steer"),
      text("a3", "Finished steered turn."),
    ];
    const turns = foldTurns(steered, NONE, false);
    const map = assignCheckpoints(turns, [checkpoint(3), checkpoint(1)]);
    expect(map.get("u1")).toEqual({ checkpoint: checkpoint(1), previous: null });
    expect(map.has("u2")).toBe(false);
    expect(map.get("u3")).toEqual({ checkpoint: checkpoint(3), previous: checkpoint(1) });
  });
});

describe("the checkpoints in the frame", () => {
  const THREADS = [thread({ session: "s1", title: "One" }), thread({ session: "s2", title: "Two" })];
  const snapshot = (session: string, messages: Message[], running = false): DesktopState =>
    state({ threads: THREADS, followed: view(messages, { session, turn: running ? { id: "t", elapsed_ms: 0, partial: null } : null }) }, { s1: {}, s2: {} });
  const TWO_TURNS = [user("u1", "First"), text("a1", "Done."), user("u2", "Second"), text("a2", "Done again.")];

  let host: HTMLDivElement;
  let root: Root;
  let list: ReturnType<typeof vi.fn<Bridge["checkpointsList"]>>;
  let restore: ReturnType<typeof vi.fn<Bridge["checkpointsRestore"]>>;
  let bridge: Bridge;

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    list = vi.fn<Bridge["checkpointsList"]>(async () => [checkpoint(2), checkpoint(1)]);
    restore = vi.fn<Bridge["checkpointsRestore"]>(async () => {});
    bridge = { ...createMockBridge(), checkpointsList: list, checkpointsRestore: restore };
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
    window.location.hash = "";
  });

  /** Draws the frame with the thread of the hash on the stage, and lets the requests end. */
  async function draw(products: Product[], snap: DesktopState, selected = "s1") {
    window.location.hash = `#thread=${selected}`;
    await act(async () => root.render(<Frame bridge={bridge} products={products} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />));
    await act(async () => {});
  }

  const feet = () => [...host.querySelectorAll(".turn-foot")].map((el) => el.textContent);
  const buttons = (label: string) => [...host.querySelectorAll<HTMLButtonElement>(".turn-foot button")].filter((b) => b.textContent?.startsWith(label));

  it("asks for no checkpoint and draws no Restore in the bare shell", async () => {
    await draw([], snapshot("s1", TWO_TURNS));
    expect(feet()).toEqual(["Turn 1", "Turn 2"]);
    await draw([], snapshot("s1", [...TWO_TURNS, user("u3", "Third")], true));
    await draw([], snapshot("s1", [...TWO_TURNS, user("u3", "Third"), text("a3", "Done.")]));
    expect(feet()).toHaveLength(3);
    expect(list).not.toHaveBeenCalled();
    expect(host.innerHTML).not.toMatch(/restore/i);
    expect(host.innerHTML).not.toContain("abc000");
  });

  it("asks one time for the checkpoints of all turns when a thread opens", async () => {
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    expect(list.mock.calls).toEqual([["s1"]]);
    expect(feet()).toEqual(["Turn 1Restore abc0001", "Turn 2Restore abc0002"]);
  });

  it("waits for the followed view before fetching checkpoints", async () => {
    await draw([codingAgent], state({ threads: THREADS, followed: null }, { s1: {}, s2: {} }));
    expect(list).not.toHaveBeenCalled();
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    expect(list.mock.calls).toEqual([["s1"]]);
    expect(feet()).toEqual(["Turn 1Restore abc0001", "Turn 2Restore abc0002"]);
  });

  it("asks again when a turn ends, and not while it streams", async () => {
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    const third = [...TWO_TURNS, user("u3", "Third")];
    await draw([codingAgent], snapshot("s1", third, true));
    await draw([codingAgent], snapshot("s1", [...third, text("a3", "Half")], true));
    expect(list).toHaveBeenCalledTimes(1);

    list.mockResolvedValue([checkpoint(3), checkpoint(2), checkpoint(1)]);
    await draw([codingAgent], snapshot("s1", [...third, text("a3", "Done.")]));
    expect(list.mock.calls).toEqual([["s1"], ["s1"]]);
    expect(feet()).toEqual(["Turn 1Restore abc0001", "Turn 2Restore abc0002", "Turn 3Restore abc0003"]);
  });

  it("gives an open turn and a turn with no checkpoint no Restore", async () => {
    list.mockResolvedValue([checkpoint(1)]);
    await draw([codingAgent], snapshot("s1", [...TWO_TURNS, user("u3", "Third")], true));
    expect(feet()).toEqual(["Turn 1Restore abc0001", "Turn 2"]);
  });

  it("restores the files of a turn from the menu of its Restore", async () => {
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    await act(async () => buttons("Restore")[0].click());
    const menu = host.querySelector('.turn-foot [role="menu"]');
    expect(menu?.textContent).toBe("Restore to the end of turn 1FilesThe files go back to this checkpoint. The conversation stays as it is.");
    expect(restore).not.toHaveBeenCalled();

    await act(async () => menu!.querySelector<HTMLElement>('[role="menuitemradio"]')!.click());
    expect(host.querySelector('.turn-foot [role="menu"]')).toBeNull();
    expect(restore.mock.calls).toEqual([["s1", "u1"]]);
    expect(buttons("Restored").map((b) => [b.textContent, b.disabled])).toEqual([["Restored abc0001", true]]);
    expect(buttons("Restore ").map((b) => b.textContent)).toEqual(["Restore abc0002"]);
    expect(host.textContent).toContain("Restored the files to the end of turn 1");
    expect(list).toHaveBeenCalledTimes(1);
  });

  it("says why a restore failed, and marks no turn", async () => {
    restore.mockRejectedValue(new Error("turn_open: a turn runs"));
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    await act(async () => buttons("Restore")[1].click());
    await act(async () => host.querySelector<HTMLElement>('.turn-foot [role="menuitemradio"]')!.click());
    expect(restore.mock.calls).toEqual([["s1", "u2"]]);
    expect(host.textContent).toContain("turn_open: a turn runs");
    expect(buttons("Restored")).toEqual([]);
  });

  it("draws no Restore while the server is not connected", async () => {
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    expect(buttons("Restore")).toHaveLength(2);
    await draw([codingAgent], { ...snapshot("s1", TWO_TURNS), server: { kind: "starting" } });
    expect(buttons("Restore")).toEqual([]);
  });
});
