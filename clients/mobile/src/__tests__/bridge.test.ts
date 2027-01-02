import { describe, expect, it, vi } from "vitest";
import type { JsonObject, TunnelEvent } from "../../../shared/wire";
import { InvokeError } from "../../../shared/invoke";
import { createWireMobileBridge, encodeAskAnswer, mapUiBlock, type MobileTunnelTransport } from "../lib/bridge";
import type { Snapshot } from "../lib/types";

describe("mapUiBlock & encodeAskAnswer", () => {
  it("decodes raw wire diff blocks with a 200-line display cap, WeakMap caching, and fallback on invalid blocks", () => {
    const lines = Array.from({ length: 250 }, (_, i) => `+line ${i + 1}`);
    const raw: JsonObject = {
      kind: "diff",
      text: "fallback diff text",
      path: "lib/app.ex",
      added: 250,
      removed: 0,
      cut: true,
      hunks: [{ old_start: 1, old_lines: 0, new_start: 1, new_lines: 250, lines }],
    };
    const first = mapUiBlock(raw);
    const second = mapUiBlock(raw);
    expect(second).toBe(first); // cached by object identity
    expect(first).toMatchObject({
      type: "diff",
      path: "lib/app.ex",
      added: 250,
      removed: 0,
      omittedLines: 50,
      cut: true,
    });
    if (first.type === "diff") {
      expect(first.hunks[0].lines).toHaveLength(200);
      expect(first.hunks[0].lines[0]).toEqual({ kind: "added", text: "line 1", old: null, new: 1 });
      expect(first.hunks[0].lines[199]).toEqual({ kind: "added", text: "line 200", old: null, new: 200 });
    }

    // Malformed diff block falls back to plain text block.
    const invalid: JsonObject = {
      kind: "diff",
      text: "raw fallback",
      path: "",
      added: 1,
      removed: 0,
      hunks: [{ old_start: 1, old_lines: 0, new_start: 1, new_lines: 1, lines: ["+a"] }],
    };
    expect(mapUiBlock(invalid)).toEqual({ type: "text", kind: "diff", text: "raw fallback" });
  });

  it("decodes approval, form, secret, html, and unknown blocks and encodes AskAnswer payloads", () => {
    expect(
      mapUiBlock({
        kind: "approval",
        text: "Run ls",
        tool: "bash",
        provider: "claude",
        arguments: '{"command":"ls"}',
      }),
    ).toEqual({
      type: "approval",
      text: "Run ls",
      tool: "bash",
      provider: "claude",
      arguments: '{"command":"ls"}',
    });

    expect(
      mapUiBlock({
        kind: "form",
        text: "Pick one",
        questions: [
          {
            question: "Env?",
            header: "Env",
            options: [
              { label: "Prod", description: "Live" },
              { label: "Stage", description: "Staging" },
            ],
            multi_select: true,
          },
        ],
      }),
    ).toEqual({
      type: "form",
      text: "Pick one",
      questions: [
        {
          question: "Env?",
          header: "Env",
          options: [
            { label: "Prod", description: "Live" },
            { label: "Stage", description: "Staging" },
          ],
          multiSelect: true,
        },
      ],
    });

    // Malformed form/approval blocks degrade to plain text fallback.
    expect(
      mapUiBlock({
        kind: "form",
        text: "1 question",
        questions: [{ question: "Only one?", header: "One", options: [{ label: "A", description: "" }], multi_select: false }],
      }),
    ).toEqual({ type: "text", kind: "form", text: "1 question" });
    expect(
      mapUiBlock({
        kind: "form",
        text: "dup",
        questions: [
          {
            question: "Dup?",
            header: "Dup",
            options: [
              { label: "Same", description: "" },
              { label: "Same", description: "" },
            ],
            multi_select: false,
          },
        ],
      }),
    ).toEqual({ type: "text", kind: "form", text: "dup" });
    // Absent `multi_select` defaults to false; `null` or non-boolean degrades to text fallback.
    expect(
      mapUiBlock({
        kind: "form",
        text: "no-ms",
        questions: [
          {
            question: "Pick?",
            header: "Pick",
            options: [
              { label: "A", description: "" },
              { label: "B", description: "" },
            ],
          },
        ],
      }),
    ).toMatchObject({ type: "form", questions: [{ multiSelect: false }] });
    expect(
      mapUiBlock({
        kind: "form",
        text: "bad-ms",
        questions: [
          {
            question: "Bool?",
            header: "Bool",
            options: [
              { label: "A", description: "" },
              { label: "B", description: "" },
            ],
            multi_select: "yes",
          },
        ],
      }),
    ).toEqual({ type: "text", kind: "form", text: "bad-ms" });
    expect(
      mapUiBlock({ kind: "approval", text: "allow bash?", tool: "bash", provider: 42, arguments: "{}" }),
    ).toEqual({ type: "text", kind: "approval", text: "allow bash?" });

    // Large text blocks retain up to MAX_UI_BLOCK_BYTES (65,536 bytes).
    const bigText = "a".repeat(60_000);
    expect(mapUiBlock({ kind: "note", text: bigText })).toEqual({ type: "text", kind: "note", text: bigText });

    // HTML defaults missing title/height, and 0-hunk valid diffs retain their header.
    expect(mapUiBlock({ kind: "html", text: "Fallback", html: "<p>Hi</p>" })).toEqual({
      type: "html",
      text: "Fallback",
      title: "Fallback",
      html: "<p>Hi</p>",
      height: 360,
      cut: false,
    });
    expect(mapUiBlock({ kind: "diff", text: "newline only", path: "a.ex", added: 0, removed: 0, hunks: [] })).toEqual({
      type: "diff",
      text: "newline only",
      path: "a.ex",
      added: 0,
      removed: 0,
      hunks: [],
      omittedLines: 0,
      cut: false,
    });

    expect(mapUiBlock({ kind: "secret", text: "API_KEY", label: "API_KEY", hint: "From dashboard" })).toEqual({
      type: "secret",
      text: "API_KEY",
      label: "API_KEY",
      hint: "From dashboard",
      delivery: "file",
    });
    // Oversized secret label (>120 bytes) degrades to text fallback.
    expect(mapUiBlock({ kind: "secret", text: "fallback", label: "x".repeat(121) })).toEqual({
      type: "text",
      kind: "secret",
      text: "fallback",
    });

    expect(mapUiBlock({ kind: "html", text: "Chart", title: "Metrics", html: "<h1>Hi</h1>", height: 240, cut: false })).toEqual({
      type: "html",
      text: "Chart",
      title: "Metrics",
      html: "<h1>Hi</h1>",
      height: 240,
      cut: false,
    });

    expect(
      mapUiBlock({
        kind: "code_trace",
        text: "2 calls · 50 ms",
        duration_ms: 50,
        total: 2,
        failed: 0,
        calls: [{ name: "read", count: 2, ok: 2, error: 0, ms: 50 }],
      }),
    ).toEqual({
      type: "code_trace",
      text: "2 calls · 50 ms",
      durationMs: 50,
      total: 2,
      failed: 0,
      calls: [{ name: "read", count: 2, ok: 2, error: 0, ms: 50 }],
      cut: false,
    });
    expect(mapUiBlock({ kind: "code_trace", text: "trimmed", calls: [], cut: true })).toEqual({
      type: "text",
      kind: "code_trace",
      text: "trimmed",
    });

    expect(encodeAskAnswer({ type: "approval", allow: true })).toEqual({ decision: "allow" });
    expect(encodeAskAnswer({ type: "approval", allow: false })).toEqual({ decision: "deny" });
    expect(encodeAskAnswer({ type: "form", items: [{ selected: ["A"], other: null }, { selected: [], other: "custom" }] })).toEqual({
      answers: [{ selected: ["A"] }, { other: "custom" }],
    });
    expect(encodeAskAnswer({ type: "secret", value: "shh" })).toEqual({ value: "shh" });
    expect(encodeAskAnswer({ type: "cancel" })).toEqual({ cancelled: true });
  });
});

describe("createWireMobileBridge", () => {
  it("isolates connIds, falls back to sessions.live on unknown_op, validates inputs, and surfaces send failures", async () => {
    const listeners = new Set<(connId: number, ev: TunnelEvent) => void>();
    const emit = (connId: number, ev: TunnelEvent) => {
      for (const l of listeners) l(connId, ev);
    };
    let sendImpl: (connId: number, epoch: number, frames: string[]) => Promise<void> | void = (connId, epoch, frames) => {
      const replies: string[] = [];
      for (const raw of frames) {
        const req = JSON.parse(raw) as { id: string; op: string };
        if (req.op === "records.subscribe") {
          replies.push(JSON.stringify({ type: "res", id: req.id, ok: false, error: { code: "unknown_op", text: "no hub" } }));
        } else if (req.op === "sessions.live") {
          replies.push(
            JSON.stringify({
              type: "res",
              id: req.id,
              ok: true,
              result: { sessions: [{ id: "live-1", instance_id: "i1", cwd: "/r", model: "m", status: "running" }] },
            }),
          );
        } else if (req.op === "providers.list") {
          replies.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { providers: [] } }));
        } else if (req.op === "sessions.saved") {
          replies.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { items: [], next: null } }));
        }
      }
      if (replies.length > 0) queueMicrotask(() => emit(connId, { kind: "frames", epoch, frames: replies }));
    };

    const transport: MobileTunnelTransport = {
      connectLocal: async (connId) => {
        emit(connId, { kind: "status", epoch: 1, status: { kind: "connected", extensions: [], remote: null } });
      },
      connectPair: async () => "phone",
      connectPaired: async () => {},
      disconnect: async () => {},
      forgetPairing: async () => {},
      pairingName: async () => "phone",
      send: (connId, epoch, frames) => sendImpl(connId, epoch, frames),
      breakConnection: () => {},
      becameActive: async () => {},
      addEventListener: (l) => {
        listeners.add(l);
        return () => listeners.delete(l);
      },
    };

    const bridge = createWireMobileBridge(transport);
    let latest: Snapshot | null = null;
    bridge.addSnapshotListener((s) => {
      latest = s;
    });

    await bridge.connectLocal("127.0.0.1", 4000, "tok", []);
    await vi.waitFor(() => expect(latest?.live.map((s) => s.id)).toEqual(["live-1"]));
    expect(latest!.recordsFeed).toBe(false);

    // Input validation before sending on the wire.
    await expect(bridge.setMode("live-1", null, null)).rejects.toThrow(/permission mode/);
    await expect(bridge.invokeOp("bad op", "{}")).rejects.toThrow();
    await expect(bridge.invokeOp("subscribe", "{}")).rejects.toThrow();
    await expect(bridge.invokeOp("todo.add", "[1]")).rejects.toThrow(/JSON object/);

    // Reconnecting starts connId 2; stale events on connId 1 must be ignored.
    await bridge.connectLocal("127.0.0.1", 4000, "tok", []);
    await vi.waitFor(() => expect(latest?.line).toBe("connected"));
    emit(1, { kind: "status", epoch: 99, status: { kind: "error", reason: "stale conn 1" } });
    expect(latest!.line).toBe("connected");

    // Transport IPC send rejection surfaces error outcome instead of leaving request pending.
    sendImpl = () => Promise.reject(new Error("native send failed"));
    const outcomes: Snapshot["outcomes"] = [];
    bridge.addSnapshotListener((s) => outcomes.push(...s.outcomes));
    const sendId = await bridge.invokeOp("product.ping", "{}");
    await vi.waitFor(() =>
      expect(outcomes.some((o) => o.send === sendId && o.outcome.type === "failed")).toBe(true),
    );
    expect(latest!.line).toBe("native send failed");
  });

  it("resumes stopped sessions with followSeq guard, sends compact text, resets on reconnect failure, and forgets old sessions", async () => {
    const listeners = new Set<(connId: number, ev: TunnelEvent) => void>();
    const emit = (connId: number, ev: TunnelEvent) => {
      for (const l of listeners) l(connId, ev);
    };
    const sent: { connId: number; op: string; params: JsonObject }[] = [];
    const disconnected: (number | null)[] = [];
    let failConnect = false;
    let resolveStoppedResume: (() => void) | null = null;

    const makeSnap = (id: string): JsonObject => ({
      instance_id: `inst-${id}`,
      seq: 1,
      messages: [{ id: `u-${id}`, role: "user", content: [{ type: "text", text: id }] }],
      older: 0,
      turn: null,
      model: "m",
      permission_mode: "supervised",
      interaction_mode: "default",
      queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
      persisting: true,
      asks: [],
      activated: [],
      usage: { input: 0, output: 0, cache_read: 0, cache_write: 0, cost: 0, unknown: false, list: false },
      context: { tokens: 10, window: 1000, model: "m", bytes: 0 },
    });

    const transport: MobileTunnelTransport = {
      connectLocal: async (connId) => {
        if (failConnect) throw new Error("connect failed");
        emit(connId, { kind: "status", epoch: 1, status: { kind: "connected", extensions: [], remote: null } });
      },
      connectPair: async () => "phone",
      connectPaired: async () => {},
      disconnect: async (connId) => {
        disconnected.push(connId);
      },
      forgetPairing: async () => {},
      pairingName: async () => "phone",
      becameActive: async () => {},
      breakConnection: () => {},
      addEventListener: (l) => {
        listeners.add(l);
        return () => listeners.delete(l);
      },
      send: (connId, epoch, frames) => {
        const out: string[] = [];
        for (const raw of frames) {
          const req = JSON.parse(raw) as { id: string; op: string; params?: JsonObject };
          sent.push({ connId, op: req.op, params: req.params ?? {} });
          if (req.op === "records.subscribe") {
            out.push(
              JSON.stringify({
                type: "res",
                id: req.id,
                ok: true,
                result: {
                  records: [
                    {
                      session: "s-stopped",
                      project: null,
                      title: "Stopped",
                      labels: [],
                      archived: false,
                      created_at: 1,
                      updated_at: 1,
                      cwd: "/r",
                      model: "m",
                      prompt: "Stopped",
                      active_at: 1,
                      parent: null,
                      status: "stopped",
                      pinned: false,
                      snoozed_until: null,
                      settled_at: null,
                      archived_at: null,
                      last_read_seq: 0,
                      inbox: "active",
                      unread: false,
                    },
                  ],
                  more: false,
                },
              }),
            );
          } else if (req.op === "providers.list") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { providers: [] } }));
          } else if (req.op === "sessions.saved") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { items: [], next: null } }));
          } else if (req.op === "resume") {
            resolveStoppedResume = () =>
              emit(connId, {
                kind: "frames",
                epoch,
                frames: [JSON.stringify({ type: "res", id: req.id, ok: true, result: { session: "s-stopped" } })],
              });
          } else if (req.op === "subscribe") {
            const sid = String(req.params?.session ?? "");
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { sub: `sub-${sid}`, snapshot: makeSnap(sid) } }));
          } else {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: {} }));
          }
        }
        if (out.length > 0) queueMicrotask(() => emit(connId, { kind: "frames", epoch, frames: out }));
      },
    };

    const bridge = createWireMobileBridge(transport);
    const snaps: Snapshot[] = [];
    bridge.addSnapshotListener((s) => snaps.push(s));

    // Disconnected bridge rejects as Promise (never throws synchronously).
    await expect(bridge.pushUnregister("dev-1")).rejects.toThrow(/not open/);

    await bridge.connectLocal("127.0.0.1", 4000, "tok", []);
    await vi.waitFor(() => expect(snaps.at(-1)?.records.map((r) => r.session)).toEqual(["s-stopped"]));

    // Compact uses `text` wire param; oversized answers (>16,384 bytes) reject before dispatch.
    await bridge.compact("s-live", "keep decisions");
    expect(sent.find((s) => s.op === "compact")?.params).toEqual({ session: "s-live", text: "keep decisions" });
    await expect(bridge.answer("s-live", "ask-1", { type: "secret", value: "x".repeat(17_000) })).rejects.toThrow(
      /16384 byte limit/,
    );
    expect(sent.some((s) => s.op === "answer")).toBe(false);

    // Request labels are bounded to 40 bytes.
    await bridge.prompt("s-live", "a".repeat(200));
    expect(snaps.at(-1)?.requests.at(-1)?.label.length).toBeLessThanOrEqual(40);

    // Following a stopped session resumes it; switching to s-live before resume finishes cancels it.
    const slowFollow = bridge.follow("s-stopped");
    await vi.waitFor(() => expect(resolveStoppedResume).not.toBeNull());
    await bridge.follow("s-live");
    await vi.waitFor(() => expect(snaps.at(-1)?.session?.instanceId).toBe("inst-s-live"));
    resolveStoppedResume!();
    await slowFollow;
    expect(snaps.at(-1)?.followed).toBe("s-live");
    expect(sent.filter((s) => s.op === "subscribe").map((s) => s.params.session)).toEqual(["s-live"]);

    // Switching away from s-live unsubscribes and forgets s-live once unsubscribe completes,
    // so re-following s-live later sends a fresh subscribe (no stale `after`).
    await bridge.follow("s-other");
    await vi.waitFor(() => expect(sent.some((s) => s.op === "unsubscribe")).toBe(true));
    await bridge.follow("s-live");
    const lastSub = sent.filter((s) => s.op === "subscribe" && s.params.session === "s-live").at(-1);
    expect(lastSub?.params.after).toBeUndefined();

    // Failed replacement connection immediately resets snapshot and disconnects the previous tunnel.
    failConnect = true;
    await expect(bridge.connectLocal("127.0.0.1", 4001, "tok", [])).rejects.toThrow(/connect failed/);
    expect(snaps.at(-1)?.records).toEqual([]);
    expect(disconnected).toContain(1);
  });

  it("supports awaitable Bridge.invoke, projects welcome extensions, and decodes ui blocks with safe fallback", async () => {
    const listeners = new Set<(connId: number, ev: TunnelEvent) => void>();
    const emit = (connId: number, ev: TunnelEvent) => {
      for (const l of listeners) l(connId, ev);
    };

    const transport: MobileTunnelTransport = {
      connectLocal: async (connId) => {
        emit(connId, {
          kind: "status",
          epoch: 7,
          status: { kind: "connected", extensions: ["ui", "changes"], remote: null },
        });
      },
      connectPair: async () => "phone",
      connectPaired: async () => {},
      disconnect: async () => {},
      forgetPairing: async () => {},
      pairingName: async () => "phone",
      becameActive: async () => {},
      breakConnection: () => {},
      addEventListener: (l) => {
        listeners.add(l);
        return () => listeners.delete(l);
      },
      send: (connId, epoch, frames) => {
        const out: string[] = [];
        for (const raw of frames) {
          const req = JSON.parse(raw) as { id: string; op: string; params?: JsonObject };
          if (req.op === "records.subscribe") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { records: [], more: false } }));
          } else if (req.op === "providers.list") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { providers: [] } }));
          } else if (req.op === "sessions.saved") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { items: [], next: null } }));
          } else if (req.op === "ui.screens") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { version: 1, screens: [] } }));
          } else if (req.op === "ui.fail") {
            out.push(
              JSON.stringify({
                type: "res",
                id: req.id,
                ok: false,
                error: { code: "not_found", text: "screen missing" },
              }),
            );
          } else {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { ok: true } }));
          }
        }
        queueMicrotask(() => emit(connId, { kind: "frames", epoch, frames: out }));
      },
    };

    const bridge = createWireMobileBridge(transport);
    let latest: Snapshot | null = null;
    bridge.addSnapshotListener((s) => {
      latest = s;
    });

    // Disconnected invoke rejects with InvokeError("not_connected").
    await expect(bridge.invoke("ui.screens", {})).rejects.toMatchObject({
      name: "InvokeError",
      code: "not_connected",
    });

    await bridge.connectLocal("127.0.0.1", 4000, "tok", []);
    await vi.waitFor(() => expect(latest?.connected).toBe(true));
    expect(latest!.epoch).toBe(7);
    expect(latest!.extensions).toEqual(["ui", "changes"]);

    // Successful awaitable invoke resolves result directly.
    const res = await bridge.invoke<{ version: number; screens: unknown[] }>("ui.screens", {});
    expect(res).toEqual({ version: 1, screens: [] });

    // Wire error rejects with typed InvokeError preserving error code.
    await expect(bridge.invoke("ui.fail", {})).rejects.toSatisfy(
      (err: unknown) => err instanceof InvokeError && err.code === "not_found" && err.message === "screen missing",
    );

    // Invalid ops/params reject before going on the wire.
    await expect(bridge.invoke("bad op", {})).rejects.toMatchObject({ name: "InvokeError", code: "bad_params" });
    await expect(bridge.invoke("subscribe", {})).rejects.toMatchObject({ name: "InvokeError", code: "bad_params" });

    // UIBlock kind: "ui" decodes valid payloads and degrades malformed ones to plain text.
    expect(
      mapUiBlock({
        kind: "ui",
        version: 1,
        text: "Total: 12",
        block: { type: "stat", label: "Total", value: "12" },
      }),
    ).toEqual({
      type: "ui",
      version: 1,
      text: "Total: 12",
      block: { type: "stat", label: "Total", value: "12" },
    });

    expect(
      mapUiBlock({
        kind: "ui",
        version: 0,
        text: "Fallback text",
        block: { type: "stat" },
      }),
    ).toEqual({
      type: "text",
      kind: "ui",
      text: "Fallback text",
    });

    expect(
      mapUiBlock({
        kind: "ui",
        version: 1,
        cut: true,
        text: "Cut fallback",
        block: { type: "badge", label: "Should not decode" },
      }),
    ).toEqual({
      type: "text",
      kind: "ui",
      text: "Cut fallback",
    });

    // Malformed ui block with empty text still produces a visible fallback instead of dropping.
    expect(
      mapUiBlock({
        kind: "ui",
        version: 0,
        text: "",
        block: { type: "stat", title: "Metric" },
      }),
    ).toEqual({
      type: "text",
      kind: "ui",
      text: "Metric",
    });
  });

  it("maps data, image, and file_ref blocks through subscribe snapshots without degrading to unknown", async () => {
    const listeners = new Set<(connId: number, ev: TunnelEvent) => void>();
    const emit = (connId: number, ev: TunnelEvent) => {
      for (const l of listeners) l(connId, ev);
    };
    const transport: MobileTunnelTransport = {
      connectLocal: async (connId) => {
        emit(connId, {
          kind: "status",
          epoch: 1,
          status: { kind: "connected", extensions: [], remote: null },
        });
      },
      connectPair: async () => "phone",
      connectPaired: async () => {},
      disconnect: async () => {},
      forgetPairing: async () => {},
      pairingName: async () => "phone",
      becameActive: async () => {},
      breakConnection: () => {},
      addEventListener: (listener) => {
        listeners.add(listener);
        return () => listeners.delete(listener);
      },
      send: (connId, epoch, frames) => {
        const out: string[] = [];
        for (const raw of frames) {
          const req = JSON.parse(raw) as { id: string; op: string };
          if (req.op === "records.subscribe") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { records: [], more: false } }));
          } else if (req.op === "providers.list") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { providers: [] } }));
          } else if (req.op === "sessions.saved") {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { items: [], next: null } }));
          } else if (req.op === "subscribe") {
            out.push(
              JSON.stringify({
                type: "res",
                id: req.id,
                ok: true,
                result: {
                  sub: "sub-s1",
                  snapshot: {
                    instance_id: "i1",
                    seq: 1,
                    model: "openai/gpt-4o",
                    queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
                    persisting: true,
                    asks: [],
                    activated: [],
                    turn: null,
                    older: 0,
                    messages: [
                      {
                        id: "m1",
                        role: "tool_result",
                        tool_call_id: "c1",
                        tool_name: "inspect",
                        is_error: false,
                        content: [
                          { type: "text", text: "ok" },
                          { type: "data", content_type: "application/json", data: { rev: "r1" }, id: "d1", revision: "r1" },
                          { type: "image", content_type: "image/png", data: "iVBORw==", size: 4, alt: "shot" },
                          { type: "file_ref", id: "blob://1", content_type: "application/pdf", size: 123, revision: "r1", name: "doc.pdf" },
                        ],
                      },
                    ],
                    usage: { input: 0, output: 0, cache_read: 0, cache_write: 0, cost: null, unknown: false, list: false },
                    context: null,
                  },
                },
              }),
            );
          } else {
            out.push(JSON.stringify({ type: "res", id: req.id, ok: true, result: { ok: true } }));
          }
        }
        if (out.length > 0) queueMicrotask(() => emit(connId, { kind: "frames", epoch, frames: out }));
      },
    };

    const bridge = createWireMobileBridge(transport);
    let latest: Snapshot | null = null;
    bridge.addSnapshotListener((s) => {
      latest = s;
    });
    await bridge.connectLocal("127.0.0.1", 4000, "tok", []);
    await vi.waitFor(() => expect(latest?.connected).toBe(true));
    await bridge.follow("s1");
    await vi.waitFor(() => expect(latest?.session?.rows).toHaveLength(1));

    const row = latest!.session!.rows[0];
    expect(row.type).toBe("orphan");
    const blocks = row.type === "orphan" ? row.message.content : [];
    expect(blocks).toEqual([
      { type: "text", text: "ok" },
      { type: "data", contentType: "application/json", data: { rev: "r1" }, id: "d1", revision: "r1" },
      { type: "image", contentType: "image/png", data: "iVBORw==", size: 4, id: null, revision: null, alt: "shot" },
      { type: "fileRef", id: "blob://1", contentType: "application/pdf", size: 123, revision: "r1", name: "doc.pdf" },
    ]);

    // Live tool_execution_update attaches ephemeral progress to a running call row and clears on tool_execution_end.
    emit(1, {
      kind: "frames",
      epoch: 1,
      frames: [
        JSON.stringify({
          type: "event",
          sub: "sub-s1",
          event: {
            type: "message_end",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 2,
            data: {
              message: {
                id: "a1",
                role: "assistant",
                model: "openai/gpt-4o",
                stop_reason: "tool_use",
                content: [{ type: "tool_call", id: "c_live", name: "bash", arguments: { command: "make" } }],
              },
            },
          },
        }),
        JSON.stringify({
          type: "event",
          sub: "sub-s1",
          event: {
            type: "tool_execution_update",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 3,
            data: {
              call_id: "c_live",
              tool: "bash",
              text: "compiling...",
              ui_blocks: [{ kind: "note", text: "running" }],
            },
          },
        }),
      ],
    });

    await vi.waitFor(() => {
      const callRow = latest?.session?.rows.find((r) => r.type === "call" && r.call.type === "toolCall" && r.call.id === "c_live");
      expect(callRow && callRow.type === "call" ? callRow.progress?.text : null).toBe("compiling...");
    });

    emit(1, {
      kind: "frames",
      epoch: 1,
      frames: [
        JSON.stringify({
          type: "event",
          sub: "sub-s1",
          event: {
            type: "tool_execution_end",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 4,
            data: {
              message: {
                id: "r_live",
                role: "tool_result",
                tool_call_id: "c_live",
                tool_name: "bash",
                is_error: false,
                content: [{ type: "text", text: "done" }],
              },
            },
          },
        }),
      ],
    });

    await vi.waitFor(() => {
      const callRow = latest?.session?.rows.find((r) => r.type === "call" && r.call.type === "toolCall" && r.call.id === "c_live");
      expect(callRow && callRow.type === "call" ? callRow.result?.id : null).toBe("r_live");
      expect(callRow && callRow.type === "call" ? callRow.progress : undefined).toBeUndefined();
    });

    // Unresolved call with prototype-property id ("constructor") does not crash bridge projection.
    emit(1, {
      kind: "frames",
      epoch: 1,
      frames: [
        JSON.stringify({
          type: "event",
          sub: "sub-s1",
          event: {
            type: "message_end",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 5,
            data: {
              message: {
                id: "a2",
                role: "assistant",
                model: "openai/gpt-4o",
                stop_reason: "tool_use",
                content: [{ type: "tool_call", id: "constructor", name: "bash", arguments: { command: "pwd" } }],
              },
            },
          },
        }),
      ],
    });

    await vi.waitFor(() => {
      const ctorRow = latest?.session?.rows.find((r) => r.type === "call" && r.call.type === "toolCall" && r.call.id === "constructor");
      expect(ctorRow && ctorRow.type === "call" ? ctorRow.progress : "missing").toBeUndefined();
    });

    // Nested child progress (parent_call_id === "constructor") surfaces on the parent call row.
    emit(1, {
      kind: "frames",
      epoch: 1,
      frames: [
        JSON.stringify({
          type: "event",
          sub: "sub-s1",
          event: {
            type: "tool_execution_update",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 6,
            data: {
              call_id: "nested_bash",
              parent_call_id: "constructor",
              tool: "bash",
              text: "nested live output",
            },
          },
        }),
      ],
    });

    await vi.waitFor(() => {
      const ctorRow = latest?.session?.rows.find((r) => r.type === "call" && r.call.type === "toolCall" && r.call.id === "constructor");
      expect(ctorRow && ctorRow.type === "call" ? ctorRow.progress?.text : null).toBe("nested live output");
    });
  });
});
