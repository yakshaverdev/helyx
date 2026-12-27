// @vitest-environment happy-dom
// Checkpoints of Helyx Code: bare shell asks for none; with the product,
// checkpoints fetch once per thread open and on turn end, never while streaming.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Bridge } from "../../../../../clients/desktop/src/lib/bridge";
import { createMockBridge } from "../../../../../clients/desktop/src/lib/mock";
import { foldTurns } from "../../../../../clients/desktop/src/lib/turns";
import type { DesktopState, Message } from "../../../../../clients/desktop/src/lib/types";
import type { Product } from "../../../../../clients/desktop/src/shell/regions";
import { Frame } from "../../../../../clients/desktop/src/shell/Shell";
import { NOW, call, result, state, text, thread, user, view } from "../../../../../clients/desktop/src/__tests__/fixtures";
import { assignCheckpoints } from "../checkpoints";
import { codingAgent } from "../index";
import type { Checkpoint } from "../ops";
import { clearWorktreeCache } from "../workspace";

const NONE = new Set<string>();
const checkpoint = (n: number): Checkpoint => ({ turn_id: `u${n}`, ref_name: `refs/helyx/checkpoints/s1/turn-${n}`, sha: `abc000${n}`, created_at: n * 1000 });
const wireCheckpoint = (n: number) => ({ turn_id: `u${n}`, ref: `refs/helyx/checkpoints/s1/turn-${n}`, sha: `abc000${n}`, created_at: n * 1000 });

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
  it("assigns checkpoints to finished turns and skips open, unrelated, or missing ones", () => {
    const finished = foldTurns(MESSAGES, NONE, false);
    const matched = assignCheckpoints(finished, [checkpoint(2), checkpoint(1)]);
    expect(matched.get("u1")).toEqual({ checkpoint: checkpoint(1), previous: null });
    expect(matched.get("u2")).toEqual({ checkpoint: checkpoint(2), previous: checkpoint(1) });

    const open = assignCheckpoints(foldTurns(MESSAGES, NONE, true), [checkpoint(1)]);
    expect(open.get("u1")?.checkpoint.turn_id).toBe("u1");
    expect(open.has("u2")).toBe(false);

    const unrelated = assignCheckpoints(finished, [checkpoint(7)]);
    expect(unrelated.has("u1")).toBe(false);
    expect(unrelated.has("u2")).toBe(false);
    expect(assignCheckpoints(finished, []).size).toBe(0);
  });

  it("preserves the previous checkpoint across a pre-steer prompt with no checkpoint", () => {
    const steered = [user("u1", "First"), text("a1", "Done."), user("u2", "Second"), text("a2", "Halfway"), user("u3", "Steer"), text("a3", "Finished steered turn.")];
    const map = assignCheckpoints(foldTurns(steered, NONE, false), [checkpoint(3), checkpoint(1)]);
    expect(map.get("u1")).toEqual({ checkpoint: checkpoint(1), previous: null });
    expect(map.has("u2")).toBe(false);
    expect(map.get("u3")).toEqual({ checkpoint: checkpoint(3), previous: checkpoint(1) });
  });
});

describe("the checkpoints in the frame", () => {
  const THREADS = [
    thread({ session: "s1", title: "One", cwd: "/code/helyx" }),
    thread({ session: "s2", title: "Two", cwd: "/code/helyx" }),
  ];
  const snapshot = (session: string, messages: Message[], running = false): DesktopState =>
    state({ threads: THREADS, followed: view(messages, { session, turn: running ? { id: "t", elapsed_ms: 0, partial: null } : null }) });
  const TWO_TURNS = [user("u1", "First"), text("a1", "Done."), user("u2", "Second"), text("a2", "Done again.")];

  let host: HTMLDivElement;
  let root: Root;
  let listResult: ReturnType<typeof wireCheckpoint>[];
  let restoreError: Error | null;
  let listCalls: string[];
  let restoreCalls: [string, string][];
  let bridge: Bridge;

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    clearWorktreeCache();
    listResult = [wireCheckpoint(2), wireCheckpoint(1)];
    restoreError = null;
    listCalls = [];
    restoreCalls = [];
    const base = createMockBridge();
    const invokeMock = vi.fn(async (op: string, params: Record<string, unknown> = {}) => {
      if (op === "checkpoints.list") {
        listCalls.push(String(params.session));
        return { checkpoints: listResult };
      }
      if (op === "checkpoints.restore") {
        restoreCalls.push([String(params.session), String(params.turn_id)]);
        if (restoreError) throw restoreError;
        return { restored: true, turn_id: params.turn_id };
      }
      if (op === "worktrees.list") return { worktrees: [] };
      if (op === "git.diff") return { diff: "", truncated: false, files: [] };
      return base.invoke(op, params);
    });
    bridge = { ...base, invoke: invokeMock as Bridge["invoke"] };
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
    window.location.hash = "";
    clearWorktreeCache();
  });

  async function draw(products: Product[], snap: DesktopState, selected = "s1") {
    window.location.hash = `#thread=${selected}`;
    await act(async () => root.render(<Frame bridge={bridge} products={products} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />));
    await act(async () => {});
  }

  const feet = () => [...host.querySelectorAll(".turn-foot")].map((el) => el.textContent);
  const buttons = (label: string) => [...host.querySelectorAll<HTMLButtonElement>(".turn-foot button")].filter((b) => b.textContent?.startsWith(label));

  it("asks for no checkpoint and draws no Restore in a neutral thread shell", async () => {
    const neutralThreads: Product = { id: "neutral_threads", name: "Threads", workspace: "threads" };
    await draw([neutralThreads], snapshot("s1", TWO_TURNS));
    expect(feet()).toEqual(["Turn 1", "Turn 2"]);
    await draw([neutralThreads], snapshot("s1", [...TWO_TURNS, user("u3", "Third")], true));
    await draw([neutralThreads], snapshot("s1", [...TWO_TURNS, user("u3", "Third"), text("a3", "Done.")]));
    expect(feet()).toHaveLength(3);
    expect(listCalls).toEqual([]);
    expect(host.innerHTML).not.toMatch(/restore/i);
    expect(host.innerHTML).not.toContain("abc000");
  });

  it("waits for followed view, fetches on open and turn end (not streaming), and hides Restore when disconnected", async () => {
    await draw([codingAgent], state({ threads: THREADS, followed: null }));
    expect(listCalls).toEqual([]);

    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    expect(listCalls).toEqual(["s1"]);
    expect(feet()).toEqual(["Turn 1Restore abc0001", "Turn 2Restore abc0002"]);

    const third = [...TWO_TURNS, user("u3", "Third")];
    await draw([codingAgent], snapshot("s1", third, true));
    await draw([codingAgent], snapshot("s1", [...third, text("a3", "Half")], true));
    expect(listCalls).toHaveLength(1);

    listResult = [wireCheckpoint(3), wireCheckpoint(2), wireCheckpoint(1)];
    await draw([codingAgent], snapshot("s1", [...third, text("a3", "Done.")]));
    expect(listCalls).toEqual(["s1", "s1"]);
    expect(feet()).toEqual(["Turn 1Restore abc0001", "Turn 2Restore abc0002", "Turn 3Restore abc0003"]);

    await draw([codingAgent], { ...snapshot("s1", TWO_TURNS), server: { kind: "starting" } });
    expect(buttons("Restore")).toEqual([]);
  });

  it("gives an open turn and a turn with no checkpoint no Restore", async () => {
    listResult = [wireCheckpoint(1)];
    await draw([codingAgent], snapshot("s1", [...TWO_TURNS, user("u3", "Third")], true));
    expect(feet()).toEqual(["Turn 1Restore abc0001", "Turn 2"]);
  });

  it("restores the files of a turn from the menu of its Restore", async () => {
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    await act(async () => buttons("Restore")[0].click());
    const menu = host.querySelector('.turn-foot [role="menu"]');
    expect(menu?.textContent).toBe("Restore to the end of turn 1FilesThe files go back to this checkpoint. The conversation stays as it is.");
    expect(restoreCalls).toEqual([]);

    await act(async () => menu!.querySelector<HTMLElement>('[role="menuitemradio"]')!.click());
    expect(host.querySelector('.turn-foot [role="menu"]')).toBeNull();
    expect(restoreCalls).toEqual([["s1", "u1"]]);
    expect(buttons("Restored").map((b) => [b.textContent, b.disabled])).toEqual([["Restored abc0001", true]]);
    expect(buttons("Restore ").map((b) => b.textContent)).toEqual(["Restore abc0002"]);
    expect(host.textContent).toContain("Restored the files to the end of turn 1");
    expect(listCalls).toHaveLength(1);
  });

  it("says why a restore failed, and marks no turn", async () => {
    restoreError = new Error("turn_open: a turn runs");
    await draw([codingAgent], snapshot("s1", TWO_TURNS));
    await act(async () => buttons("Restore")[1].click());
    await act(async () => host.querySelector<HTMLElement>('[role="menuitemradio"]')!.click());
    expect(restoreCalls).toEqual([["s1", "u2"]]);
    expect(host.textContent).toContain("turn_open: a turn runs");
    expect(buttons("Restored")).toEqual([]);
  });
});
