// @vitest-environment happy-dom
// Behavioral tests for `useWorktreeSync`: bounded concurrency, folder growth
// without stalling, reconnect refresh, busy retry backoff, and paired-server
// remote-address matching.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Bridge } from "../../../../../clients/desktop/src/lib/bridge";
import { invokeError } from "../../../../../clients/desktop/src/lib/invoke";
import type { DesktopState } from "../../../../../clients/desktop/src/lib/types";
import { state, thread } from "../../../../../clients/desktop/src/__tests__/fixtures";
import { applyStrip, createRegistry } from "../../../../../clients/desktop/src/shell/regions";
import { codingAgent } from "../index";
import { clearWorktreeCache, projectIsGit, useWorktreeSync, workspaceOf } from "../workspace";

function Harness({ bridge, snap, onNotify }: { bridge: Bridge; snap: DesktopState; onNotify: () => void }) {
  useWorktreeSync(bridge, snap, onNotify);
  return null;
}

describe("useWorktreeSync", () => {
  let host: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    clearWorktreeCache();
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
    clearWorktreeCache();
    vi.useRealTimers();
  });

  it("never stalls when folders grow while probes are in flight and refreshes on reconnect", async () => {
    const pending = new Map<string, (list: unknown[]) => void>();
    let inFlight = 0;
    let maxInFlight = 0;
    const calls: string[] = [];
    const bridge = {
      invoke: vi.fn((op: string, params: Record<string, unknown> = {}) => {
        expect(op).toBe("worktrees.list");
        const cwd = String(params.cwd);
        calls.push(cwd);
        inFlight += 1;
        maxInFlight = Math.max(maxInFlight, inFlight);
        return new Promise((resolve) => {
          pending.set(cwd, (worktrees) => {
            inFlight -= 1;
            pending.delete(cwd);
            resolve({ worktrees });
          });
        });
      }),
    } as unknown as Bridge;

    const notify = vi.fn();
    const renderSnap = (snap: DesktopState) =>
      act(async () => {
        root.render(<Harness bridge={bridge} snap={snap} onNotify={notify} />);
      });

    // Start with 2 folders -> fills the concurrency cap of 2.
    const snap1 = state({ folders: { "/a": "/a", "/b": "/b" }, initial_project: "/a" });
    await renderSnap(snap1);
    expect(calls).toEqual(["/a", "/b"]);
    expect(maxInFlight).toBe(2);

    // Folders grow to 4 while /a and /b are still in flight.
    const snap2 = state({
      folders: { "/a": "/a", "/b": "/b", "/c": "/c", "/d": "/d" },
      threads: [thread({ session: "s1", cwd: "/c" })],
    });
    await renderSnap(snap2);
    expect(calls).toEqual(["/a", "/b"]);

    // Resolve /a and /b -> /c and /d MUST be pumped automatically without stalling.
    await act(async () => {
      pending.get("/a")!([{ path: "/a", branch: "main", head: "1", dirty: 0, ahead: 0, behind: 0 }]);
      pending.get("/b")!([{ path: "/b", branch: "main", head: "2", dirty: 0, ahead: 0, behind: 0 }]);
    });
    expect(calls).toEqual(["/a", "/b", "/c", "/d"]);
    expect(maxInFlight).toBe(2);

    await act(async () => {
      pending.get("/c")!([{ path: "/c", branch: "feat/x", head: "3", dirty: 1, ahead: 0, behind: 0 }]);
      pending.get("/d")!([{ path: "/d", branch: "main", head: "4", dirty: 0, ahead: 0, behind: 0 }]);
    });
    expect(workspaceOf(snap2, snap2.threads[0])).toEqual({ cwd: "/c", branch: "feat/x", worktree: false, dirty: 1 });

    // Disconnect and reconnect -> refreshes worktree facts, and clears stale facts when a repo becomes non-Git.
    await renderSnap({ ...snap2, server: { kind: "reconnecting" } });
    calls.length = 0;
    await renderSnap({ ...snap2, server: { kind: "connected", remote: null } });
    expect(calls).toEqual(["/a", "/b"]);
    await act(async () => {
      pending.get("/a")!([]);
      pending.get("/b")!([]);
    });
    await act(async () => {
      pending.get("/c")!([]);
      pending.get("/d")!([]);
    });
    expect(workspaceOf(snap2, snap2.threads[0])).toEqual({ cwd: "/c", branch: null, worktree: false, dirty: 0 });
    expect(projectIsGit(snap2, "/c")).toBe(false);
    // Non-Git folder omits `worktree` even when `tree: "worktree"` is selected by default.
    const req = applyStrip(
      createRegistry([codingAgent]),
      { state: snap2, values: { project: "/c", base: "", tree: "worktree", interaction: "default", permission: "auto" }, pref: () => "" as never },
      { prompt: "Hi", model: "kestrel/large-4", effort: null },
    );
    expect(req.cwd).toBe("/c");
    expect(req.extra).toBeUndefined();
  });

  it("requires exact paired remote address match and retries busy with bounded backoff without retrying timeout", async () => {
    vi.useFakeTimers();
    const attempts = new Map<string, number>();
    const bridge = {
      invoke: vi.fn(async (_op: string, params: Record<string, unknown> = {}) => {
        const cwd = String(params.cwd);
        attempts.set(cwd, (attempts.get(cwd) ?? 0) + 1);
        if (cwd === "/busy") throw invokeError("busy: overloaded");
        if (cwd === "/slow") throw invokeError("timeout: timed out");
        return { worktrees: [{ path: cwd, branch: "remote-main", head: "a1", dirty: 0, ahead: 0, behind: 0 }] };
      }),
    } as unknown as Bridge;

    const notify = vi.fn();
    const serverA = { kind: "paired" as const, name: "server-a", address: "[fd7a::1]:4443" };

    // Mismatched remote address (still connected to server B) must NOT probe or cache under server A.
    const mismatched = state({
      active_server: serverA,
      server: { kind: "connected", remote: "100.64.0.99:4443" },
      folders: { "/repo": "/repo" },
      threads: [thread({ session: "r1", cwd: "/repo" })],
    });
    await act(async () => {
      root.render(<Harness bridge={bridge} snap={mismatched} onNotify={notify} />);
    });
    expect(attempts.size).toBe(0);
    expect(workspaceOf(mismatched, mismatched.threads[0])?.branch).toBeNull();

    // Matching remote address (unbracketed IPv6 matches bracketed address) probes cleanly.
    const matched = {
      ...mismatched,
      server: { kind: "connected" as const, remote: "fd7a::1:4443" },
      folders: { "/repo": "/repo", "/busy": "/busy", "/slow": "/slow" },
    };
    await act(async () => {
      root.render(<Harness bridge={bridge} snap={matched} onNotify={notify} />);
    });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(10_000);
    });
    expect(workspaceOf(matched, matched.threads[0])?.branch).toBe("remote-main");
    expect(attempts.get("/slow")).toBe(1);
    expect(attempts.get("/busy")).toBe(4); // 1 initial + 3 bounded retries
  });
});
