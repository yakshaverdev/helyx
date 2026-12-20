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

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    vi.useFakeTimers();
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
    vi.useRealTimers();
  });

  it("retries onState after a rejection, refreshes snapshot, and receives subsequent updates", async () => {
    let listener: ((s: DesktopState) => void) | null = null;
    const unlisten = vi.fn();
    let calls = 0;

    const initial = state({ threads: [thread({ session: "s1", title: "Initial thread" })] });
    const refreshed = state({ threads: [thread({ session: "s1", title: "Refreshed thread" })] });
    const live = state({ threads: [thread({ session: "s1", title: "Live update" })] });

    const getSnapshot = vi
      .fn<Bridge["getSnapshot"]>()
      .mockResolvedValueOnce(initial)
      .mockResolvedValueOnce(refreshed);
    const onState = vi.fn<Bridge["onState"]>(async (handler) => {
      calls++;
      if (calls === 1) throw new Error("listen failed");
      listener = handler;
      return unlisten;
    });
    const bridge: Bridge = { ...createMockBridge(), getSnapshot, onState };

    await act(async () => {
      root.render(<Shell bridge={bridge} products={[]} />);
    });
    expect(onState).toHaveBeenCalledTimes(1);
    expect(host.textContent).toContain("Initial thread");

    // Advance past the retry delay; Shell subscribes and refreshes the snapshot.
    await act(async () => {
      await vi.advanceTimersByTimeAsync(1_000);
    });
    expect(onState).toHaveBeenCalledTimes(2);
    expect(getSnapshot).toHaveBeenCalledTimes(2);
    expect(listener).not.toBeNull();
    expect(host.textContent).toContain("Refreshed thread");

    // Subsequent pushed state updates render normally.
    await act(async () => {
      listener!(live);
    });
    expect(host.textContent).toContain("Live update");

    // Unmounting releases the retried subscription.
    await act(async () => root.unmount());
    expect(unlisten).toHaveBeenCalledTimes(1);
  });

  it("cancels a pending retry timer on unmount", async () => {
    const getSnapshot = vi.fn<Bridge["getSnapshot"]>().mockResolvedValue(state());
    const onState = vi.fn<Bridge["onState"]>().mockRejectedValue(new Error("listen failed"));
    const bridge: Bridge = { ...createMockBridge(), getSnapshot, onState };

    await act(async () => {
      root.render(<Shell bridge={bridge} products={[]} />);
    });
    expect(onState).toHaveBeenCalledTimes(1);

    await act(async () => root.unmount());
    await act(async () => {
      await vi.advanceTimersByTimeAsync(2_000);
    });
    expect(onState).toHaveBeenCalledTimes(1);
  });

  it("stops retrying after persistent onState rejections", async () => {
    const getSnapshot = vi.fn<Bridge["getSnapshot"]>().mockResolvedValue(state());
    const onState = vi.fn<Bridge["onState"]>().mockRejectedValue(new Error("listen failed"));
    const bridge: Bridge = { ...createMockBridge(), getSnapshot, onState };

    await act(async () => {
      root.render(<Shell bridge={bridge} products={[]} />);
    });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(20_000);
    });
    expect(onState).toHaveBeenCalledTimes(6);
  });
});
