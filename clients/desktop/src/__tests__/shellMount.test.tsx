// @vitest-environment happy-dom
// Shell state subscription retry when `bridge.onState` fails on startup.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Bridge } from "../lib/bridge";
import { createMockBridge } from "../lib/mock";
import type { DesktopState } from "../lib/types";
import { Shell } from "../shell/Shell";
import { state, thread } from "./fixtures";

describe("Shell onState subscription", () => {
  let host: HTMLDivElement;
  let root: Root;
  const tick = (ms: number) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });
  const unmount = () => act(async () => root.unmount());
  const mount = (over: Partial<Bridge>) => act(async () => { root.render(<Shell bridge={{ ...createMockBridge(), ...over }} products={[]} />); });

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    vi.useFakeTimers();
    document.body.append((host = document.createElement("div")));
    root = createRoot(host);
  });
  afterEach(async () => { await unmount(); host.remove(); vi.useRealTimers(); });

  it("retries onState after a rejection, refreshes snapshot, and receives subsequent updates", async () => {
    let listener: ((s: DesktopState) => void) | null = null;
    const unlisten = vi.fn();
    const snap = (title: string) => state({ threads: [thread({ session: "s1", title })] });
    const getSnapshot = vi.fn<Bridge["getSnapshot"]>().mockResolvedValueOnce(snap("Initial thread")).mockResolvedValueOnce(snap("Refreshed thread"));
    const onState = vi.fn<Bridge["onState"]>().mockRejectedValueOnce(new Error("listen failed")).mockImplementationOnce(async (h) => { listener = h; return unlisten; });

    await mount({ getSnapshot, onState });
    expect([onState.mock.calls.length, host.textContent]).toEqual([1, expect.stringContaining("Initial thread")]);
    await tick(1_000);
    expect([onState.mock.calls.length, getSnapshot.mock.calls.length, listener, host.textContent]).toEqual([2, 2, expect.any(Function), expect.stringContaining("Refreshed thread")]);
    await act(async () => { listener!(snap("Live update")); });
    expect(host.textContent).toContain("Live update");
    await unmount();
    expect(unlisten).toHaveBeenCalledTimes(1);
  });

  it.each([
    { name: "cancels a pending retry timer on unmount", unmountFirst: true, advanceMs: 2_000, expectedCalls: 1 },
    { name: "stops retrying after persistent onState rejections", unmountFirst: false, advanceMs: 20_000, expectedCalls: 6 },
  ])("$name", async ({ unmountFirst, advanceMs, expectedCalls }) => {
    const onState = vi.fn<Bridge["onState"]>().mockRejectedValue(new Error("listen failed"));
    await mount({ getSnapshot: vi.fn<Bridge["getSnapshot"]>().mockResolvedValue(state()), onState });
    if (unmountFirst) { expect(onState).toHaveBeenCalledTimes(1); await unmount(); }
    await tick(advanceMs);
    expect(onState).toHaveBeenCalledTimes(expectedCalls);
  });
});
