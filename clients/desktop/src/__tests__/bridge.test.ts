import { describe, expect, it } from "vitest";
import { mapMenuId, mapSnapshot, type RawAppSnapshot } from "../lib/bridge";

describe("bridge adapter", () => {
  it("maps native src-tauri menu IDs to frontend MenuIds", () => {
    expect(mapMenuId("file.new_thread")).toBe("new_thread");
    expect(mapMenuId("app.settings")).toBe("settings");
    expect(mapMenuId("view.diff_drawer")).toBe("diff_drawer");
    expect(mapMenuId("thread.settle")).toBe("settle");
    expect(mapMenuId("unknown.item")).toBeNull();
  });

  it("maps RawAppSnapshot to DesktopState cleanly", () => {
    const raw: RawAppSnapshot = {
      revision: 3,
      dataDir: "/tmp/helyx",
      initialCwd: "/Users/dev/helyx",
      connection: "connected",
      hasRecords: true,
      followed: "s1",
      providers: [
        { id: "claude-code", harness: true, available: true, models: ["claude-code/sonnet"] },
      ],
      records: [
        {
          session: "s1",
          project: "helyx",
          title: "Fix race",
          cwd: "/Users/dev/helyx",
          model: "claude-code/sonnet",
          prompt: "Fix race",
          activeAt: 1700000000,
          status: "waiting",
          inbox: {
            pinned: true,
            snoozedUntil: null,
            settledAt: null,
            archivedAt: null,
            unread: true,
            state: "waiting",
          },
        },
      ],
      live: [],
      saved: [],
      worktrees: [{ path: "/Users/dev/helyx", branch: "main", dirty: 3 }],
      outcomes: [],
      replies: [],
      session: {
        id: "s1",
        model: "claude-code/sonnet",
        running: true,
        asks: [],
        messages: [
          {
            id: "m1",
            role: "assistant",
            content: [
              { type: "thinking", text: "Checking state" },
              { type: "text", text: "Done." },
            ],
          },
        ],
        partial: null,
        queue: { steers: 1, followUps: 0 },
        usage: { contextTokens: 1200, contextWindow: 200000 },
      },
    };

    const state = mapSnapshot(raw, new Map());
    expect(state.server).toEqual({ kind: "connected", remote: null });
    expect(state.initial_cwd).toBe("/Users/dev/helyx");
    expect(state.threads).toHaveLength(1);
    expect(state.threads[0].branch).toBe("main");
    expect(state.threads[0].dirty).toBe(3);
    expect(state.followed?.messages[0].content[0]).toEqual({
      type: "thinking",
      thinking: "Checking state",
    });
    expect(state.followed?.queue.steers).toBe(1);
    expect(state.followed?.usage).toEqual({ context_tokens: 1200, context_window: 200000 });
  });
});
