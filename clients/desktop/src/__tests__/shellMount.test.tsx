// @vitest-environment happy-dom
// Shell state subscription retry when `bridge.onState` fails on startup.

import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Bridge } from "../lib/bridge";
import { BUILTIN_SLASH_COMMANDS } from "../lib/commands";
import { createMockBridge } from "../lib/mock";
import type { DesktopState } from "../lib/types";
import { Composer } from "../shell/Composer";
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

  it("handles slash popover Escape, Shift+Tab, Tab, and exact-name Enter without leaking Escape to window", async () => {
    const onSubmit = vi.fn();
    const windowKeys: string[] = [];
    const onWindowKey = (e: globalThis.KeyboardEvent) => windowKeys.push(`${e.shiftKey ? "Shift+" : ""}${e.key}`);
    window.addEventListener("keydown", onWindowKey);

    function Harness({ initial }: { initial: string }) {
      const [draft, setDraft] = useState(initial);
      return (
        <Composer
          draft={draft}
          setDraft={setDraft}
          cites={[]}
          onCite={() => {}}
          onUncite={() => {}}
          stashed={false}
          placeholder="Ask"
          running={true}
          disabled={false}
          hero={false}
          sendKey="enter"
          model={null}
          effort={null}
          catalog={[]}
          providers={[]}
          memory={{ pinned: [] }}
          pickerOpen={false}
          setPickerOpen={() => {}}
          onModel={() => {}}
          onEffort={() => {}}
          onPin={() => {}}
          onProviders={() => {}}
          onAttach={() => {}}
          onSubmit={onSubmit}
          onStop={() => {}}
          queued={0}
          elevated={[]}
          onSaveLargePaste={async () => ""}
          commands={BUILTIN_SLASH_COMMANDS}
        />
      );
    }

    try {
      await act(async () => { root.render(<Harness initial="/h" />); });
      const area = host.querySelector("textarea")!;
      expect(host.querySelector('[role="listbox"]')).not.toBeNull();

      // Shift+Tab must NOT pick a slash command and MUST still bubble for mode cycling.
      await act(async () => { area.dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", shiftKey: true, bubbles: true, cancelable: true })); });
      expect(area.value).toBe("/h");
      expect(windowKeys).toContain("Shift+Tab");

      // Escape dismisses the popover and stops propagation so a running turn is not aborted.
      windowKeys.length = 0;
      await act(async () => { area.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true })); });
      expect(host.querySelector('[role="listbox"]')).toBeNull();
      expect(windowKeys).toEqual([]);

      // Exact command name + Enter submits directly instead of requiring Enter twice.
      await act(async () => { root.render(<Harness key="exact" initial="/handoff" />); });
      const exactArea = host.querySelector("textarea")!;
      await act(async () => { exactArea.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true })); });
      expect(onSubmit).toHaveBeenCalledWith("/handoff", false);
    } finally {
      window.removeEventListener("keydown", onWindowKey);
    }
  });
});
