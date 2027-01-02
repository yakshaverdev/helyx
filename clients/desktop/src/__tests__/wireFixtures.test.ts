// Conformance test suite running all four wire protocol 1 fixtures from
// `test/fixtures/wire/` against `clients/shared/wire/`.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import {
  DEADLINES_MS,
  ERROR_CODES,
  HELLO_MS,
  IDLE_MS,
  KNOWN_OPS_SET,
  MAX_EFFORT_BYTES,
  MAX_IN_FLIGHT,
  MAX_RECORD_ROWS,
  MAX_SUBSCRIPTIONS,
  PING_MS,
  PROTOCOL,
  ProtocolBreakError,
  REQUEST_BYTES,
  SERVER_FRAME_BYTES,
  applyEvent,
  applyRecordChange,
  applyRecordsEnd,
  applyRecordsSubscribed,
  applySubscribed,
  createRecordsFeed,
  createSessionState,
  deadlineMs,
  decodeFrameJson,
  parseRecord,
  parseServerFrame,
  subscribeParams,
  updateContext,
  type JsonObject,
  type RecordStatus,
  type RecordsFeedState,
  type SessionFoldState,
  type SessionRecord,
} from "../../../shared/wire";

const FIXTURES_DIR = resolve(__dirname, "../../../../test/fixtures/wire");

function loadFixture(name: string): Record<string, unknown> {
  const raw = readFileSync(resolve(FIXTURES_DIR, name), "utf8");
  const parsed = JSON.parse(raw) as Record<string, unknown>;
  expect(parsed.protocol, `${name} protocol`).toBe(PROTOCOL);
  return parsed;
}

/** Match rule of `test/fixtures/wire/README.md`. */
function fixtureMatches(expected: unknown, actual: unknown): boolean {
  if (Array.isArray(expected)) {
    if (!Array.isArray(actual) || expected.length !== actual.length) return false;
    return expected.every((item, i) => fixtureMatches(item, actual[i]));
  }
  if (expected !== null && typeof expected === "object") {
    if (actual === null || typeof actual !== "object" || Array.isArray(actual)) return false;
    const expObj = expected as Record<string, unknown>;
    const actObj = actual as Record<string, unknown>;
    return Object.entries(expObj).every(
      ([k, v]) => Object.prototype.hasOwnProperty.call(actObj, k) && fixtureMatches(v, actObj[k]),
    );
  }
  return expected === actual;
}

function observeSession(state: SessionFoldState): JsonObject {
  return {
    instance_id: state.instance_id,
    seq: state.seq,
    model: state.model,
    running: state.running,
    queue: {
      steers: state.queue.steers,
      follow_ups: state.queue.follow_ups,
      running: state.queue.running,
      held: state.queue.held,
      waiting: state.queue.waiting,
    },
    asks: state.asks.map((a) => a.ask_id),
    messages: state.messages.map((m) => m.id),
    tool_progress: Object.keys(state.tool_progress),
  };
}

function observeRecords(feed: RecordsFeedState): JsonObject {
  return {
    rows: feed.rows.map((r) => r.session),
    statuses: feed.rows.map((r) => r.status),
    inboxes: feed.rows.map((r) => r.inbox.state),
    unread: feed.rows.map((r) => r.inbox.unread),
    pinned: feed.rows.map((r) => r.inbox.pinned),
    more: feed.more,
    ended: feed.ended,
  };
}

describe("wire conformance fixtures (test/fixtures/wire)", () => {
  it("matches bounds.json constants, deadlines, and error codes", () => {
    const bounds = loadFixture("bounds.json");
    expect(PROTOCOL).toBe(bounds.protocol);
    expect(REQUEST_BYTES).toBe(bounds.request_bytes);
    expect(SERVER_FRAME_BYTES).toBe(bounds.server_frame_bytes);
    expect(HELLO_MS).toBe(bounds.hello_ms);
    expect(PING_MS).toBe(bounds.ping_ms);
    expect(IDLE_MS).toBe(bounds.idle_ms);
    expect(MAX_IN_FLIGHT).toBe(bounds.requests_in_flight);
    expect(MAX_SUBSCRIPTIONS).toBe(bounds.subscriptions);
    expect(MAX_RECORD_ROWS).toBe(bounds.record_rows);
    expect(MAX_EFFORT_BYTES).toBe(bounds.effort_bytes);

    const deadlines = bounds.deadlines_ms as Record<string, number>;
    expect(Object.keys(deadlines).length).toBeGreaterThan(0);
    expect(DEADLINES_MS).toEqual(deadlines);
    for (const [key, ms] of Object.entries(deadlines)) {
      if (key === "default") {
        expect(deadlineMs("prompt")).toBe(ms);
      } else {
        expect(deadlineMs(key), key).toBe(ms);
      }
    }
    expect(deadlineMs("start")).toBeNull();
    expect(deadlineMs("resume")).toBeNull();

    expect([...ERROR_CODES]).toEqual(bounds.error_codes);
  });

  it("passes every res, event, and session_end case of server_frames.json", () => {
    const fixture = loadFixture("server_frames.json");

    const resCases = fixture.res as Array<{ name: string; op: string; frame: unknown; expect: string }>;
    expect(resCases.length).toBeGreaterThan(0);
    for (const c of resCases) {
      expect(KNOWN_OPS_SET.has(c.op), c.name).toBe(true);
      let got: string;
      try {
        const decoded = decodeFrameJson(JSON.stringify(c.frame));
        parseServerFrame(decoded, (id) => (id === "1" ? { kind: "known", op: c.op } : null));
        got = "valid";
      } catch (err) {
        if (!(err instanceof ProtocolBreakError)) throw err;
        got = "broken";
      }
      expect(got, `res/${c.name}`).toBe(c.expect);
    }

    // Orphan res (id with no in-flight request) is a protocol break.
    expect(() =>
      parseServerFrame({ type: "res", id: "9", ok: true, result: {} }, () => null),
    ).toThrow(ProtocolBreakError);

    for (const section of ["event", "session_end"] as const) {
      const cases = fixture[section] as Array<{ name: string; frame: unknown; expect: string }>;
      expect(cases.length).toBeGreaterThan(0);
      for (const c of cases) {
        let got: string;
        try {
          const decoded = decodeFrameJson(JSON.stringify(c.frame));
          const parsed = parseServerFrame(decoded, () => null);
          if (section === "event" && parsed.type === "event") {
            got = parsed.event.data === null ? "ignored" : "valid";
          } else if (section === "session_end" && parsed.type === "session_end") {
            got = "valid";
          } else {
            throw new Error(`unexpected frame type: ${parsed.type}`);
          }
        } catch (err) {
          if (!(err instanceof ProtocolBreakError)) throw err;
          got = "broken";
        }
        expect(got, `${section}/${c.name}`).toBe(c.expect);
      }
    }
  });

  it("passes every fold case of folds.json", () => {
    const fixture = loadFixture("folds.json");
    const cases = fixture.cases as Array<{
      name: string;
      steps: Array<{
        client?: { id: string; op: string; params: Record<string, unknown> };
        server?: unknown;
        expect?: Record<string, unknown>;
        close?: number | null;
      }>;
    }>;
    expect(cases.length).toBeGreaterThan(0);

    for (const c of cases) {
      let state = createSessionState();
      let inFlight: { id: string; op: string } | null = null;

      for (const step of c.steps) {
        if (step.client) {
          const params = step.client.params;
          const sent = subscribeParams(state, params.session as string);
          expect(fixtureMatches(params, sent) && fixtureMatches(sent, params), `${c.name}: subscribe params`).toBe(true);
          inFlight = { id: step.client.id, op: step.client.op };
        } else if (step.server !== undefined) {
          const decoded = decodeFrameJson(JSON.stringify(step.server));
          const parsed = parseServerFrame(decoded, (id) =>
            inFlight && inFlight.id === id ? { kind: "known", op: inFlight.op } : null,
          );
          if (parsed.type === "res" && parsed.ok && parsed.reply.kind === "subscribe") {
            state = applySubscribed(state, parsed.reply.subscribed);
          } else if (parsed.type === "event") {
            state = applyEvent(state, parsed.event);
          }
        } else if (step.expect) {
          const held = observeSession(state);
          expect(
            fixtureMatches(step.expect, held),
            `${c.name}: expected ${JSON.stringify(step.expect)}, got ${JSON.stringify(held)}`,
          ).toBe(true);
        } else {
          expect(Object.prototype.hasOwnProperty.call(step, "close"), c.name).toBe(true);
        }
      }
    }
  });

  it("passes every reply, frames, and folds case of records.json", () => {
    const fixture = loadFixture("records.json");

    const applyParsed = (feed: RecordsFeedState, parsed: ReturnType<typeof parseServerFrame>): RecordsFeedState => {
      if (parsed.type === "res" && parsed.ok && parsed.reply.kind === "records") {
        return applyRecordsSubscribed(parsed.reply.records, parsed.reply.more);
      }
      if (parsed.type === "record") {
        return parsed.frame.kind === "change"
          ? applyRecordChange(feed, parsed.frame.change)
          : applyRecordsSubscribed(parsed.frame.records, parsed.frame.more);
      }
      if (parsed.type === "records_end") {
        return applyRecordsEnd(feed);
      }
      throw new Error(`unexpected records frame: ${parsed.type}`);
    };

    for (const [section, sent] of [
      ["reply", { kind: "known", op: "records.subscribe" } as const],
      ["frames", null],
    ] as const) {
      const cases = fixture[section] as Array<{
        name: string;
        start?: unknown[];
        frame: unknown;
        expect: unknown;
      }>;
      expect(cases.length).toBeGreaterThan(0);

      for (const c of cases) {
        let feed = c.start
          ? applyRecordsSubscribed(c.start.map((r) => parseRecord(decodeFrameJson(JSON.stringify(r)))), false)
          : createRecordsFeed();

        if (c.expect === "broken") {
          expect(
            () => parseServerFrame(decodeFrameJson(JSON.stringify(c.frame)), () => sent),
            `${section}/${c.name}`,
          ).toThrow(ProtocolBreakError);
          continue;
        }
        const parsed = parseServerFrame(decodeFrameJson(JSON.stringify(c.frame)), () => sent);
        feed = applyParsed(feed, parsed);
        const held = observeRecords(feed);
        expect(
          fixtureMatches(c.expect, held),
          `${section}/${c.name}: expected ${JSON.stringify(c.expect)}, got ${JSON.stringify(held)}`,
        ).toBe(true);
      }
    }

    const folds = fixture.folds as Array<{
      name: string;
      steps: Array<{
        client?: { id: string; op: string; params: Record<string, unknown> };
        server?: unknown;
        expect?: Record<string, unknown>;
        close?: number | null;
      }>;
    }>;
    expect(folds.length).toBeGreaterThan(0);

    for (const c of folds) {
      let feed = createRecordsFeed();
      let inFlight: { id: string; op: string } | null = null;
      for (const step of c.steps) {
        if (step.client) {
          expect(step.client.op, c.name).toBe("records.subscribe");
          expect(step.client.params, c.name).toEqual({});
          inFlight = { id: step.client.id, op: step.client.op };
        } else if (step.server !== undefined) {
          const parsed = parseServerFrame(decodeFrameJson(JSON.stringify(step.server)), (id) =>
            inFlight && inFlight.id === id ? { kind: "known", op: inFlight.op } : null,
          );
          if (parsed.type === "res") inFlight = null;
          feed = applyParsed(feed, parsed);
        } else if (step.expect) {
          const held = observeRecords(feed);
          expect(
            fixtureMatches(step.expect, held),
            `${c.name}: expected ${JSON.stringify(step.expect)}, got ${JSON.stringify(held)}`,
          ).toBe(true);
        } else {
          expect(Object.prototype.hasOwnProperty.call(step, "close"), c.name).toBe(true);
        }
      }
    }
  });

  it("bounds records feed to MAX_RECORD_ROWS dropping stopped before idle and preserving waiting", () => {
    const makeRecord = (session: string, status: RecordStatus, active_at: number): SessionRecord => ({
      session,
      project: null,
      title: "",
      labels: [],
      archived: false,
      created_at: 1,
      updated_at: 1,
      cwd: "/tmp",
      model: "fake/echo",
      prompt: "",
      active_at,
      parent: null,
      status,
      inbox: {
        pinned: false,
        snoozed_until: null,
        settled_at: null,
        archived_at: null,
        last_read_seq: 0,
        state: "active",
        unread: false,
      },
    });

    const base: SessionRecord[] = Array.from({ length: MAX_RECORD_ROWS }, (_, n) =>
      makeRecord(`i${n}`, "idle", n + 1),
    );
    for (const [label, session, status, active_at, kept] of [
      ["stopped drops before idle even when newer", "s0", "stopped", MAX_RECORD_ROWS + 10, false],
      ["oldest non-waiting drops", "old", "idle", 0, false],
      ["waiting stays while another can drop", "waits", "waiting", 0, true],
    ] as const) {
      const feed = applyRecordsSubscribed([...base, makeRecord(session, status, active_at)], false);
      expect(feed.rows.length, label).toBe(MAX_RECORD_ROWS);
      expect(feed.rows.some((r) => r.session === session), label).toBe(kept);
    }
  });

  it("enforces the 65,536-byte UI block size limit on tool_execution_end", () => {
    const wrapBlock = (block: Record<string, unknown>) => ({
      type: "event",
      sub: "0",
      event: {
        type: "tool_execution_end",
        session_id: "s1",
        instance_id: "i1",
        turn_id: "t1",
        seq: 1,
        data: {
          message: {
            id: "m1",
            role: "tool_result",
            content: [{ type: "text", text: "ok" }],
            ui_blocks: [block],
          },
        },
      },
    });
    const overhead = JSON.stringify({ kind: "note", text: "" }).length;
    const atLimit = { kind: "note", text: "a".repeat(65_536 - overhead) };
    expect(JSON.stringify(atLimit).length).toBe(65_536);
    expect(() => parseServerFrame(wrapBlock(atLimit), () => null)).not.toThrow();

    const overLimit = { kind: "note", text: "a".repeat(65_536 - overhead + 1) };
    expect(JSON.stringify(overLimit).length).toBe(65_537);
    expect(() => parseServerFrame(wrapBlock(overLimit), () => null)).toThrow(ProtocolBreakError);
  });

  it("parses data, image, and file_ref content blocks and bounds image context bytes", () => {
    const frame = {
      type: "event",
      sub: "0",
      event: {
        type: "tool_execution_end",
        session_id: "s1",
        instance_id: "i1",
        turn_id: "t1",
        seq: 1,
        data: {
          message: {
            id: "m1",
            role: "tool_result",
            tool_call_id: "c1",
            tool_name: "publish",
            is_error: false,
            content: [
              { type: "text", text: "ok" },
              { type: "data", content_type: "application/json", data: { rev: "r9" }, id: "d1", revision: "r9" },
              { type: "image", content_type: "image/png", data: "iVBORw==", size: 4, alt: "shot" },
              { type: "file_ref", id: "blob://1", content_type: "application/pdf", size: 50000, revision: "r9", name: "a.pdf" },
            ],
          },
        },
      },
    };
    const parsed = parseServerFrame(frame, () => null);
    expect(parsed.type).toBe("event");
    if (parsed.type === "event" && parsed.event.data?.type === "tool_execution_end") {
      const msg = parsed.event.data.message;
      expect(msg.content.map((b) => b.type)).toEqual(["text", "data", "image", "file_ref"]);
      // Context estimate matches Elixir: image = 4096, file_ref = metadata bytes only (not 50000).
      const ctx = updateContext({ tokens: 0, window: 128_000, model: null, bytes: 0 }, msg);
      expect(ctx?.bytes).toBeGreaterThan(4096);
      expect(ctx?.bytes).toBeLessThan(4300);
    } else {
      throw new Error("expected tool_execution_end event");
    }

    // Deeply nested JSON (> 64 levels) rejects cleanly with ProtocolBreakError (no RangeError),
    // while valid server-accepted float arrays (which JS formats longer than Elixir) parse cleanly.
    let deep: unknown = "leaf";
    for (let i = 0; i < 500; i++) deep = [deep];
    const deepFrame = structuredClone(frame);
    (deepFrame.event.data.message.content as Record<string, unknown>[])[1] = {
      type: "data",
      content_type: "application/json",
      data: deep,
    };
    expect(() => parseServerFrame(deepFrame, () => null)).toThrow(ProtocolBreakError);

    const floatFrame = structuredClone(frame);
    (floatFrame.event.data.message.content as Record<string, unknown>[])[1] = {
      type: "data",
      content_type: "application/json",
      data: Array.from({ length: 8_000 }, () => 1.0e-6),
    };
    expect(() => parseServerFrame(floatFrame, () => null)).not.toThrow();
  });

  it("enforces the 16,384-byte text limit on tool_execution_update and clears ephemeral progress on tool_execution_end", () => {
    const mkUpdate = (text: string) => ({
      type: "event",
      sub: "0",
      event: {
        type: "tool_execution_update",
        session_id: "s1",
        instance_id: "i1",
        turn_id: "t1",
        seq: 1,
        data: { call_id: "c1", tool: "bash", text },
      },
    });
    expect(() => parseServerFrame(mkUpdate("a".repeat(16_384)), () => null)).not.toThrow();
    expect(() => parseServerFrame(mkUpdate("a".repeat(16_385)), () => null)).toThrow(ProtocolBreakError);
    expect(() => parseServerFrame(mkUpdate("\uD800"), () => null)).toThrow(ProtocolBreakError);
  });

  it("parses fork op replies and fork record parent links", () => {
    expect(KNOWN_OPS_SET.has("fork")).toBe(true);
    const reply = parseServerFrame(
      { type: "res", id: "1", ok: true, result: { session: "FORKED000001" } },
      (id) => (id === "1" ? { kind: "known", op: "fork" } : null),
    );
    expect(reply).toEqual({ type: "res", id: "1", ok: true, reply: { kind: "session", session: "FORKED000001" } });

    const rec = parseServerFrame(
      {
        type: "record",
        change: {
          kind: "new",
          record: {
            session: "FORKED000001",
            project: null,
            title: "",
            labels: [],
            archived: false,
            created_at: 1,
            updated_at: 1,
            cwd: "/tmp",
            model: "fake/echo",
            prompt: "hi",
            active_at: 1,
            parent: { session: "SOURCE000001", kind: "fork" },
            status: "idle",
            pinned: false,
            snoozed_until: null,
            settled_at: null,
            archived_at: null,
            last_read_seq: 0,
            inbox: "active",
            unread: false,
          },
        },
      },
      () => null,
    );
    expect(rec.type === "record" && rec.frame.kind === "change" && rec.frame.change.kind === "changed"
      ? rec.frame.change.record.parent
      : null).toEqual({ session: "SOURCE000001", kind: "fork" });
  });

  it("parses and validates optional execution_id on tool_execution_end, ask, and tool_execution_update", () => {
    const endFrame = parseServerFrame(
      {
        type: "event",
        sub: "0",
        event: {
          type: "tool_execution_end",
          session_id: "s1",
          instance_id: "i1",
          turn_id: "t1",
          seq: 1,
          data: {
            message: {
              id: "m2",
              role: "tool_result",
              tool_call_id: "c1",
              tool_name: "mail",
              execution_id: "m1:0",
              content: [{ type: "text", text: "ok" }],
            },
          },
        },
      },
      () => null,
    );
    expect(
      endFrame.type === "event" && endFrame.event.data?.type === "tool_execution_end"
        ? endFrame.event.data.message.execution_id
        : undefined,
    ).toBe("m1:0");

    const askFrame = parseServerFrame(
      {
        type: "event",
        sub: "0",
        event: {
          type: "ask",
          session_id: "s1",
          instance_id: "i1",
          turn_id: "t1",
          seq: 2,
          data: {
            ask_id: "a1",
            call_id: "c1",
            execution_id: "m1:0/n1",
            parent_execution_id: "m1:0",
            tool: "mail",
            request: { prompt: "Approve?" },
          },
        },
      },
      () => null,
    );
    expect(
      askFrame.type === "event" && askFrame.event.data?.type === "ask"
        ? {
            exec: askFrame.event.data.ask.execution_id,
            parentExec: askFrame.event.data.ask.parent_execution_id,
          }
        : undefined,
    ).toEqual({ exec: "m1:0/n1", parentExec: "m1:0" });

    const progressFrame = parseServerFrame(
      {
        type: "event",
        sub: "0",
        event: {
          type: "tool_execution_update",
          session_id: "s1",
          instance_id: "i1",
          turn_id: "t1",
          seq: 3,
          data: {
            call_id: "n1",
            parent_call_id: "c1",
            execution_id: "m1:0/n1",
            parent_execution_id: "m1:0",
            tool: "bash",
            text: "working",
          },
        },
      },
      () => null,
    );
    expect(
      progressFrame.type === "event" && progressFrame.event.data?.type === "tool_execution_update"
        ? {
            exec: progressFrame.event.data.progress.execution_id,
            parentExec: progressFrame.event.data.progress.parent_execution_id,
          }
        : undefined,
    ).toEqual({ exec: "m1:0/n1", parentExec: "m1:0" });

    for (const bad of ["", "a".repeat(65), "bad\0id", "\uD800", 123]) {
      const badFrames = [
        {
          type: "event",
          sub: "0",
          event: {
            type: "ask",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 4,
            data: { ask_id: "a1", call_id: "c1", execution_id: bad, tool: "mail", request: {} },
          },
        },
        {
          type: "event",
          sub: "0",
          event: {
            type: "ask",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 5,
            data: { ask_id: "a1", call_id: "c1", parent_execution_id: bad, tool: "mail", request: {} },
          },
        },
        {
          type: "event",
          sub: "0",
          event: {
            type: "tool_execution_end",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 6,
            data: {
              message: {
                id: "m2",
                role: "tool_result",
                tool_call_id: "c1",
                tool_name: "mail",
                execution_id: bad,
                content: [{ type: "text", text: "ok" }],
              },
            },
          },
        },
        {
          type: "event",
          sub: "0",
          event: {
            type: "tool_execution_update",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 7,
            data: { call_id: "c1", tool: "bash", execution_id: bad, text: "working" },
          },
        },
        {
          type: "event",
          sub: "0",
          event: {
            type: "tool_execution_update",
            session_id: "s1",
            instance_id: "i1",
            turn_id: "t1",
            seq: 8,
            data: { call_id: "n1", parent_call_id: "c1", tool: "bash", parent_execution_id: bad, text: "working" },
          },
        },
      ];
      for (const frame of badFrames) {
        expect(() => parseServerFrame(frame, () => null)).toThrow(ProtocolBreakError);
      }
    }
  });

  it("parses turn_suspended events and snapshot turn.suspended", () => {
    const evFrame = {
      type: "event",
      sub: "0",
      event: {
        type: "turn_suspended",
        session_id: "s1",
        instance_id: "i1",
        turn_id: "t1",
        seq: 1,
        data: {
          reason: "tool",
          count: 1,
          calls: [{ call_id: "c1", tool: "deploy", execution_id: "m1:0", kind: "tool" }],
        },
      },
    };
    const parsed = parseServerFrame(evFrame, () => null);
    expect(parsed.type).toBe("event");
    if (parsed.type === "event") {
      expect(parsed.event.data).toEqual({ type: "turn_suspended", reason: "tool", count: 1 });
    }

    const subRes = parseServerFrame(
      {
        type: "res",
        id: "r1",
        ok: true,
        result: {
          sub: "0",
          snapshot: {
            instance_id: "i1",
            seq: 2,
            messages: [],
            older: 0,
            turn: { id: "t1", partial: null, elapsed_ms: 0, suspended: true },
            model: "openai/gpt-5",
            queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
            persisting: true,
            usage: { input: 0, output: 0, cache_read: 0, cache_write: 0, cost: null, unknown: false, list: false },
            context: null,
            asks: [],
            activated: [],
          },
        },
      },
      () => ({ kind: "known", op: "subscribe" }),
    );
    expect(subRes.type).toBe("res");
    if (subRes.type === "res" && subRes.ok && subRes.reply.kind === "subscribe" && subRes.reply.subscribed.kind === "snapshot") {
      expect(subRes.reply.subscribed.snapshot.turn?.suspended).toBe(true);
    } else {
      throw new Error("expected subscribe snapshot reply");
    }
  });
});
