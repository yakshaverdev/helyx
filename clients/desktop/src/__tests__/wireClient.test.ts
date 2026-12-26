// Behavioral tests for `WireClient`, `FakeTunnel`, epoch ordering,
// reconciliation, ack cadence, deadlines, protocol breaks, and usage/transcript folding.

import { describe, expect, it, vi } from "vitest";
import {
  ACK_EVERY,
  DEFAULT_CUSTOM_TIMEOUT_MS,
  FakeTunnel,
  MAX_IN_FLIGHT,
  MAX_MESSAGES,
  MAX_NOTICES,
  MAX_PARAMS_DEPTH,
  MAX_SUBSCRIPTIONS,
  WireClient,
  WireError,
  addUsageTotals,
  applyEvent,
  applySubscribed,
  createSessionState,
  emptyTotals,
  messageBytes,
  openCallRows,
  transcriptRows,
  type JsonObject,
  type WireMessage,
} from "../../../shared/wire";

function makeSnapshot(instanceId: string, seq: number, extra: JsonObject = {}): JsonObject {
  return {
    instance_id: instanceId,
    seq,
    messages: [],
    older: 0,
    turn: null,
    model: "anthropic/claude",
    persisting: true,
    context: null,
    asks: [],
    activated: [],
    queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
    usage: { input: 0, output: 0, cache_read: 0, cache_write: 0, cost: null, unknown: false, list: false },
    ...extra,
  };
}

function makeEvent(sessionId: string, instanceId: string, seq: number, type: string, data: JsonObject): JsonObject {
  return {
    type: "event",
    sub: "sub-1",
    event: {
      session_id: sessionId,
      instance_id: instanceId,
      turn_id: "t1",
      seq,
      type,
      data,
    },
  };
}

describe("WireClient", () => {
  it("enforces monotonic epochs, rejects in-flight mutations as unknown on reconnect, and reconciles with after", async () => {
    const tunnel = new FakeTunnel();
    const client = new WireClient(tunnel);
    const renders = vi.fn();
    client.subscribeStore(renders);

    client.subscribe("s1");
    client.subscribeRecords();
    expect(client.follow("s1")).toEqual({ kind: "waiting", wait: { kind: "connection" } });

    const epoch1 = tunnel.connect(["coding"], "127.0.0.1:4000");
    expect(client.hasExtension("coding")).toBe(true);
    const initial = tunnel.drainSentJson();
    expect(initial).toEqual([
      { type: "req", id: "0", op: "records.subscribe", params: {} },
      { type: "req", id: "1", op: "subscribe", params: { session: "s1", answers: true } },
    ]);

    // Deliver records reply + snapshot + live event in one batch -> coalesced to ONE store notify.
    renders.mockClear();
    tunnel.emitFrames([
      { type: "res", id: "0", ok: true, result: { records: [], more: false } },
      { type: "res", id: "1", ok: true, result: { sub: "sub-1", snapshot: makeSnapshot("inst-1", 4) } },
      makeEvent("s1", "inst-1", 5, "notice", { text: "hello" }),
    ]);
    expect(renders).toHaveBeenCalledTimes(1);
    expect(client.follow("s1")).toEqual({ kind: "live" });
    expect(client.getSession("s1")?.seq).toBe(5);
    expect(client.getSession("s1")?.notices).toEqual(["hello"]);

    // Start an in-flight prompt mutation on epoch 1.
    const promptPromise = client.request("prompt", { session: "s1", text: "hi" });
    expect(tunnel.drainSentJson()).toEqual([{ type: "req", id: "2", op: "prompt", params: { session: "s1", text: "hi" } }]);

    // Reconnect on epoch 2: prompt MUST reject with unknownOutcome=true (ADR 0006 §4) and NEVER retry.
    const epoch2 = tunnel.connect(["coding"], "127.0.0.1:4000");
    expect(epoch2).toBeGreaterThan(epoch1);
    await expect(promptPromise).rejects.toSatisfy((err: unknown) => {
      return err instanceof WireError && err.code === "unknown" && err.unknownOutcome === true && err.op === "prompt";
    });

    // Reconnect automatically reconciles records + subscribe with `after: { instance_id, seq }`.
    const recon = tunnel.drainSentJson();
    expect(recon).toEqual([
      { type: "req", id: "0", op: "records.subscribe", params: {} },
      { type: "req", id: "1", op: "subscribe", params: { session: "s1", after: { instance_id: "inst-1", seq: 5 }, answers: true } },
    ]);

    // Stale frames & status from epoch 1 are completely ignored on epoch 2.
    tunnel.emitFrames([makeEvent("s1", "inst-1", 6, "notice", { text: "stale" })], epoch1);
    tunnel.emitStatus({ kind: "closed", code: 1006, will_reconnect: false }, epoch1);
    expect(client.getSession("s1")?.seq).toBe(5);
    expect(client.getSnapshot().status.kind).toBe("connected");

    client.dispose();
  });

  it("sends acks on ACK_EVERY boundary crossings for live events and replays, not snapshots", () => {
    const tunnel = new FakeTunnel();
    const client = new WireClient(tunnel);
    client.subscribe("s1");
    tunnel.connect();
    const [subReq] = tunnel.drainSentJson();

    // Snapshot right at ACK_EVERY (1024) sets credit base -> no ack sent.
    tunnel.emitFrames([
      { type: "res", id: subReq.id, ok: true, result: { sub: "sub-1", snapshot: makeSnapshot("inst-1", ACK_EVERY) } },
    ]);
    expect(tunnel.drainSentJson()).toEqual([]);

    // Events up to 2047 -> no ack; event 2048 crosses 2 * ACK_EVERY -> ack sent.
    const frames: JsonObject[] = [];
    for (let seq = ACK_EVERY + 1; seq <= ACK_EVERY * 2; seq++) {
      frames.push(makeEvent("s1", "inst-1", seq, "unknown_future_event", {}));
    }
    tunnel.emitFrames(frames);
    expect(tunnel.drainSentJson()).toEqual([{ type: "ack", sub: "sub-1", seq: ACK_EVERY * 2 }]);

    // Reconnect and cross next boundary via replay -> ack sent once for the replay.
    tunnel.connect();
    const [resub] = tunnel.drainSentJson();
    const replayEvents: JsonObject[] = [];
    for (let seq = ACK_EVERY * 2 + 1; seq <= ACK_EVERY * 3; seq++) {
      replayEvents.push({
        session_id: "s1",
        instance_id: "inst-1",
        turn_id: null,
        seq,
        type: "unknown_future_event",
        data: {},
      });
    }
    tunnel.emitFrames([{ type: "res", id: resub.id, ok: true, result: { sub: "sub-2", replay: replayEvents } }]);
    expect(tunnel.drainSentJson()).toEqual([{ type: "ack", sub: "sub-2", seq: ACK_EVERY * 3 }]);

    client.dispose();
  });

  it("terminates the epoch on protocol breaks, ignores trailing frames, and notifies tunnel", async () => {
    const onBreak = vi.fn();
    const tunnel = new FakeTunnel();
    const client = new WireClient(tunnel, { onProtocolBreak: onBreak });
    const epoch1 = tunnel.connect();

    const p = client.request("providers.list");
    tunnel.drainSentJson();

    // Orphan res id triggers protocol break.
    tunnel.emitFrames([
      { type: "res", id: "999", ok: true, result: {} },
      { type: "res", id: "0", ok: true, result: { providers: [] } },
    ]);

    expect(tunnel.broken).toEqual([{ epoch: epoch1, reason: "res of no request" }]);
    expect(onBreak).toHaveBeenCalledWith("res of no request");
    expect(client.getSnapshot().status.kind).toBe("error");
    await expect(p).rejects.toSatisfy((e: unknown) => e instanceof WireError && e.code === "unknown" && e.unknownOutcome);

    // Trailing frames on the broken epoch are ignored and do not re-trigger breakConnection.
    tunnel.emitFrames(["not json"]);
    expect(tunnel.broken).toHaveLength(1);

    client.dispose();
  });

  it("expires custom ops locally, frees the slot, ignores late replies, and validates extension error codes", async () => {
    vi.useFakeTimers();
    try {
      const tunnel = new FakeTunnel();
      const client = new WireClient(tunnel, { customTimeoutMs: 500 });
      tunnel.connect();

      const customPromise = client.customRequest("acme.slow", { x: 1 });
      const [req] = tunnel.drainSentJson();
      expect(req).toEqual({ type: "req", id: "0", op: "acme.slow", params: { x: 1 } });

      vi.advanceTimersByTime(500);
      await expect(customPromise).rejects.toSatisfy(
        (e: unknown) => e instanceof WireError && e.code === "timeout" && e.unknownOutcome,
      );
      expect(client.outstanding()).toEqual([]);

      // Late server reply for expired ID "0" is ignored cleanly without protocol break.
      tunnel.emitFrames([{ type: "res", id: "0", ok: true, result: { late: true } }]);
      expect(tunnel.broken).toEqual([]);

      // Extension/custom op invalid error code degrades to "failed" without breaking connection.
      const extPromise = client.customRequest("acme.diff", { cwd: "/repo", scope: "uncommitted" });
      const [extReq] = tunnel.drainSentJson();
      tunnel.emitFrames([
        { type: "res", id: extReq.id, ok: false, error: { code: "bad:code with space", text: "oops" } },
      ]);
      await expect(extPromise).rejects.toSatisfy((e: unknown) => e instanceof WireError && e.code === "failed");
      expect(tunnel.broken).toEqual([]);

      // Stream ops are rejected on customRequest.
      await expect(client.customRequest("subscribe", { session: "s1" })).rejects.toSatisfy(
        (e: unknown) => e instanceof WireError && e.code === "invalid_op",
      );

      client.dispose();
    } finally {
      vi.useRealTimers();
    }
  });

  it("handles Hold::Ended lifted by history instance_changed, unknown_sub gone dropping, and subscription caps", async () => {
    const onEnded = vi.fn();
    const onFailed = vi.fn();
    const tunnel = new FakeTunnel();
    const client = new WireClient(tunnel, { onSessionEnd: onEnded, onReconcileFailed: onFailed });
    tunnel.connect();

    client.subscribe("s1");
    const [sub1] = tunnel.drainSentJson();
    tunnel.emitFrames([
      { type: "res", id: sub1.id, ok: true, result: { sub: "sub-1", snapshot: makeSnapshot("inst-1", 1) } },
      { type: "session_end", sub: "sub-1", reason: "stopped" },
    ]);
    expect(onEnded).toHaveBeenCalledWith("s1", false);
    expect(client.follow("s1")).toEqual({ kind: "held", hold: "ended" });

    // `history` returning `instance_changed` for the ended instance lifts the hold and re-subscribes.
    const histPromise = client.request("history", { session: "s1", instance_id: "inst-1" });
    const [histReq] = tunnel.drainSentJson();
    tunnel.emitFrames([
      { type: "res", id: histReq.id, ok: false, error: { code: "instance_changed", text: "restarted" } },
    ]);
    await expect(histPromise).rejects.toSatisfy((e: unknown) => e instanceof WireError && e.code === "instance_changed");
    expect(client.follow("s1")).toEqual({ kind: "subscribing" });

    const [resub] = tunnel.drainSentJson();
    tunnel.emitFrames([
      { type: "res", id: resub.id, ok: true, result: { sub: "sub-2", snapshot: makeSnapshot("inst-2", 0) } },
    ]);

    // Unsubscribe getting `unknown_sub` marks sub gone and silently drops trailing events.
    client.unsubscribe("s1");
    const [unsub] = tunnel.drainSentJson();
    tunnel.emitFrames([
      { type: "res", id: unsub.id, ok: false, error: { code: "unknown_sub", text: "gone" } },
      {
        type: "event",
        sub: "sub-2",
        event: { session_id: "s1", instance_id: "inst-2", turn_id: null, seq: 1, type: "notice", data: { text: "late" } },
      },
    ]);
    expect(tunnel.broken).toEqual([]);
    expect(client.forget("s1")).toBe(true);

    // Enforces MAX_SUBSCRIPTIONS (16) and MAX_IN_FLIGHT (16).
    for (let i = 0; i < MAX_SUBSCRIPTIONS; i++) {
      client.subscribe(`cap-${i}`);
    }
    expect(() => client.subscribe("cap-overflow")).toThrow(WireError);
    expect(tunnel.drainSentJson().length).toBe(MAX_IN_FLIGHT);
    await expect(client.request("providers.list")).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "busy",
    );

    client.dispose();
  });

  it("accumulates usage/context bytes accurately, trims transcript without orphan tool_results, and pairs rows", () => {
    const toolCallMsg: WireMessage = {
      id: "a1",
      role: "assistant",
      content: [
        { type: "text", text: "héllo" }, // 6 UTF-8 bytes
        { type: "tool_call", id: "c1", name: "bash", arguments: { cmd: "ls" } }, // 4 + 12 = 16 bytes
      ],
      model: "anthropic/claude",
      stop_reason: "tool_use",
      tool_call_id: null,
      tool_name: null,
      is_error: false,
      usage: {
        input: Number.MAX_SAFE_INTEGER,
        output: 10,
        cache_read: 0,
        cache_write: 0,
        cost: 0.05,
        list: true,
        context_tokens: 1_000,
        context_window: 200_000,
      },
      ui_blocks: [],
    };
    expect(messageBytes(toolCallMsg)).toBe(6 + 4 + JSON.stringify({ cmd: "ls" }).length);

    // Saturating usage totals do not overflow past MAX_SAFE_INTEGER.
    const totals = addUsageTotals(addUsageTotals(emptyTotals(), toolCallMsg), toolCallMsg);
    expect(totals.input).toBe(Number.MAX_SAFE_INTEGER);
    expect(totals.cost).toBeCloseTo(0.1);
    expect(totals.list).toBe(true);

    // Transcript row pairing & openCallRows.
    const resultMsg: WireMessage = {
      id: "r1",
      role: "tool_result",
      content: [{ type: "text", text: "ok" }],
      model: null,
      stop_reason: null,
      tool_call_id: "c1",
      tool_name: "bash",
      is_error: false,
      usage: null,
      ui_blocks: [],
    };
    const orphanMsg: WireMessage = { ...resultMsg, id: "r2", tool_call_id: "missing" };
    const paired = transcriptRows([toolCallMsg, resultMsg, orphanMsg]);
    expect(paired.map((r) => r.kind)).toEqual(["message", "call", "orphan"]);
    expect(openCallRows(paired).size).toBe(0);

    const openOnly = transcriptRows([toolCallMsg]);
    expect(openCallRows(openOnly).get("c1")).toBe(1);

    // Trimming past MAX_MESSAGES skips leading tool_result so transcript never starts on an orphan.
    let state = createSessionState();
    const msgs: WireMessage[] = [];
    for (let i = 0; i < MAX_MESSAGES + 2; i++) {
      msgs.push({
        ...resultMsg,
        id: `m-${i}`,
        role: i === 2 ? "tool_result" : "user",
        tool_call_id: i === 2 ? "c0" : null,
      });
    }
    state = applySubscribed(state, {
      kind: "snapshot",
      snapshot: {
        instance_id: "inst-1",
        seq: 1,
        messages: msgs,
        older: 0,
        turn: null,
        model: "m",
        permission_mode: null,
        interaction_mode: null,
        queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
        persisting: true,
        asks: [],
        activated: [],
        usage: emptyTotals(),
        context: null,
      },
    });
    expect(state.more).toBe(true);
    expect(state.messages[0].role).not.toBe("tool_result");

    // Notices cap at MAX_NOTICES.
    for (let i = 0; i < MAX_NOTICES + 5; i++) {
      state = applyEvent(state, {
        session_id: "s1",
        instance_id: "inst-1",
        turn_id: null,
        seq: i + 2,
        data: { type: "notice", text: `n-${i}` },
      });
    }
    expect(state.notices.length).toBe(MAX_NOTICES);
    expect(state.notices[0]).toBe("n-5");
  });

  it("recovers records feed after records_end/transient refusals, preserves newer intent, and excludes internal ops from outstanding", async () => {
    vi.useFakeTimers();
    try {
      const onFailed = vi.fn();
      const onEnded = vi.fn();
      const tunnel = new FakeTunnel();
      const client = new WireClient(tunnel, {
        recordsRetryMs: 250,
        onReconcileFailed: onFailed,
        onRecordsEnded: onEnded,
      });

      // Stream ops are rejected on request() so records cannot locally timeout and break the feed.
      await expect(client.request("records.subscribe")).rejects.toSatisfy(
        (e: unknown) => e instanceof WireError && e.code === "subscription_op",
      );

      client.subscribeRecords();
      tunnel.connect();
      const [req0] = tunnel.drainSentJson();
      expect(req0).toEqual({ type: "req", id: "0", op: "records.subscribe", params: {} });
      // Internal reconciliation ops must not appear in host outstanding().
      expect(client.outstanding()).toEqual([]);

      // Permanent refusal (`forbidden`) holds without retrying automatically.
      tunnel.emitFrames([{ type: "res", id: "0", ok: false, error: { code: "forbidden", text: "denied" } }]);
      expect(onFailed).toHaveBeenCalledWith("", "records.subscribe", "forbidden", "denied");
      vi.advanceTimersByTime(500);
      expect(tunnel.drainSentJson()).toEqual([]);

      // Explicit re-subscribe clears hold; transient `busy` retries after recordsRetryMs.
      client.subscribeRecords();
      const [req1] = tunnel.drainSentJson();
      expect(req1.id).toBe("1");
      tunnel.emitFrames([{ type: "res", id: "1", ok: false, error: { code: "busy", text: "restarting" } }]);
      expect(tunnel.drainSentJson()).toEqual([]);
      vi.advanceTimersByTime(250);
      const [req2] = tunnel.drainSentJson();
      expect(req2).toEqual({ type: "req", id: "2", op: "records.subscribe", params: {} });

      // Subscribe succeeds, then `records_end` schedules delayed auto-recovery on the same connection.
      tunnel.emitFrames([
        { type: "res", id: "2", ok: true, result: { records: [], more: false } },
        { type: "records_end" },
      ]);
      expect(onEnded).toHaveBeenCalledTimes(1);
      expect(client.getRecords().ended).toBe(true);
      vi.advanceTimersByTime(250);
      const [req3] = tunnel.drainSentJson();
      expect(req3).toEqual({ type: "req", id: "3", op: "records.subscribe", params: {} });

      // Newer host intent while subscribe is in flight: unsubscribeRecords() before reply -> pumps unsubscribe.
      client.unsubscribeRecords();
      tunnel.emitFrames([{ type: "res", id: "3", ok: true, result: { records: [], more: false } }]);
      const [req4] = tunnel.drainSentJson();
      expect(req4).toEqual({ type: "req", id: "4", op: "records.unsubscribe", params: {} });

      // Newer host intent while unsubscribe is in flight: subscribeRecords() before reply -> pumps subscribe.
      client.subscribeRecords();
      tunnel.emitFrames([{ type: "res", id: "4", ok: true, result: {} }]);
      const [req5] = tunnel.drainSentJson();
      expect(req5).toEqual({ type: "req", id: "5", op: "records.subscribe", params: {} });

      client.dispose();
    } finally {
      vi.useRealTimers();
    }
  });

  it("guards epoch re-entrancy inside a batch, marks server timeouts unknown, rejects post-dispose sends, and checks outbound bounds", async () => {
    const tunnel = new FakeTunnel();
    // Attaching to an already-connected tunnel immediately replays connected status.
    tunnel.connect(["coding"]);
    let epoch2Prompt: Promise<unknown> | null = null;
    const client = new WireClient(tunnel, {
      onRecordsEnded: () => {
        // Re-entrantly reconnect on a new epoch and send a prompt with ID "1" during batch handling.
        tunnel.connect(["coding"]);
        epoch2Prompt = client.request("prompt", { session: "s1", text: "epoch2" });
      },
    });
    expect(client.getSnapshot().status.kind).toBe("connected");

    client.subscribeRecords();
    const pEpoch1 = client.request("prompt", { session: "s1", text: "epoch1" });
    expect(tunnel.drainSentJson().map((r) => [r.id, r.op])).toEqual([
      ["0", "records.subscribe"],
      ["1", "prompt"],
    ]);

    // Batch on epoch 1: records.subscribe ok, records_end (triggers reconnect -> epoch 2 prompt id="1"),
    // then stale epoch 1 reply for id="1". The stale reply MUST NOT resolve epoch 2's prompt!
    tunnel.emitFrames([
      { type: "res", id: "0", ok: true, result: { records: [], more: false } },
      { type: "records_end" },
      { type: "res", id: "1", ok: true, result: {} },
    ]);

    await expect(pEpoch1).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "unknown" && e.unknownOutcome,
    );
    expect(epoch2Prompt).not.toBeNull();
    // Epoch 2 prompt ("1") is still outstanding and resolves only when epoch 2 replies with a timeout (unknownOutcome: true).
    expect(client.outstanding().map((r) => [r.id, r.op])).toEqual([["1", "prompt"]]);
    tunnel.emitFrames([
      { type: "res", id: "1", ok: false, error: { code: "timeout", text: "deadline exceeded" } },
    ]);
    await expect(epoch2Prompt!).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "timeout" && e.unknownOutcome === true,
    );

    // Outbound custom op name and params decode bounds (depth & value count).
    await expect(client.customRequest("bad op!", {})).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "invalid_op",
    );
    let deep: JsonObject = { leaf: 1 };
    for (let i = 0; i < MAX_PARAMS_DEPTH + 2; i++) deep = { nested: deep };
    await expect(client.customRequest("acme.deep", deep)).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "too_large",
    );
    const wide = { rows: Array.from({ length: 6_000 }, () => ({ a: 1, b: 2, c: 3, d: 4, e: 5, f: 6 })) };
    await expect(client.customRequest("acme.wide", wide)).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "too_large",
    );
    expect(DEFAULT_CUSTOM_TIMEOUT_MS).toBe(315_000);

    // dispose() marks client closed and rejects subsequent requests without touching the tunnel.
    tunnel.drainSentJson();
    client.dispose();
    expect(client.getSnapshot().status.kind).toBe("closed");
    await expect(client.request("providers.list")).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "not_ready",
    );
    expect(tunnel.drainSentJson()).toEqual([]);
  });

  it("requires a fresh epoch for a replacement client, handles records_end after unsubscribe, and rejects lone surrogates", async () => {
    const tunnel = new FakeTunnel();
    const epoch1 = tunnel.connect();
    const clientA = new WireClient(tunnel);
    const pA = clientA.request("prompt", { session: "s1", text: "from A" });
    expect(tunnel.drainSentJson()).toEqual([{ type: "req", id: "0", op: "prompt", params: { session: "s1", text: "from A" } }]);
    clientA.dispose();
    await expect(pA).rejects.toSatisfy((e: unknown) => e instanceof WireError && e.code === "unknown");

    // Replacement client B on the same tunnel must NOT use claimed epoch 1; it waits for a fresh epoch.
    const onFailed = vi.fn();
    const clientB = new WireClient(tunnel, { onReconcileFailed: onFailed });
    expect(clientB.getSnapshot().status.kind).toBe("starting");
    await expect(clientB.request("prompt", { session: "s1", text: "from B" })).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "not_ready",
    );
    // Late reply from client A's prompt on epoch 1 is ignored by client B.
    tunnel.emitFrames([{ type: "res", id: "0", ok: true, result: {} }], epoch1);
    expect(tunnel.broken).toEqual([]);

    // Once tunnel connects on a fresh epoch 2, client B operates normally.
    const epoch2 = tunnel.connect();
    expect(epoch2).toBeGreaterThan(epoch1);
    expect(clientB.getSnapshot().status.kind).toBe("connected");

    // Hub exit racing with records.unsubscribe: ok reply followed by trailing records_end must NOT break.
    clientB.subscribeRecords();
    const [subReq] = tunnel.drainSentJson();
    tunnel.emitFrames([{ type: "res", id: subReq.id, ok: true, result: { records: [], more: false } }]);
    clientB.unsubscribeRecords();
    const [unsubReq] = tunnel.drainSentJson();
    tunnel.emitFrames([
      { type: "res", id: unsubReq.id, ok: true, result: {} },
      { type: "records_end" },
    ]);
    expect(tunnel.broken).toEqual([]);
    expect(onFailed).not.toHaveBeenCalled();

    // Second unexpected records_end with no active subscription IS a protocol break.
    tunnel.emitFrames([{ type: "records_end" }]);
    expect(tunnel.broken).toEqual([{ epoch: epoch2, reason: "records end" }]);

    // Fresh epoch 3: `unknown_sub` on records.unsubscribe (Hub removed writer before emitting `records_end`)
    // is treated as clean success and absorbs one trailing `records_end` without breaking.
    tunnel.connect();
    clientB.subscribeRecords();
    const [subReq3] = tunnel.drainSentJson();
    tunnel.emitFrames([{ type: "res", id: subReq3.id, ok: true, result: { records: [], more: false } }]);
    clientB.unsubscribeRecords();
    const [unsubReq3] = tunnel.drainSentJson();
    tunnel.emitFrames([
      { type: "res", id: unsubReq3.id, ok: false, error: { code: "unknown_sub", text: "already gone" } },
      { type: "records_end" },
    ]);
    expect(clientB.getSnapshot().recordsLive).toBe(false);
    expect(onFailed).not.toHaveBeenCalled();
    expect(tunnel.broken).toHaveLength(1);

    const lone = "a\ud83d";
    await expect(clientB.request("prompt", { session: "s1", text: lone })).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "bad_params",
    );
    await expect(clientB.customRequest("acme.op", { [lone]: 1 })).rejects.toSatisfy(
      (e: unknown) => e instanceof WireError && e.code === "bad_params",
    );
    expect(() => clientB.subscribe(lone)).toThrow(WireError);
    // Valid paired surrogate emoji is accepted.
    const emojiPrompt = clientB.request("prompt", { session: "s1", text: "hi 😀" });
    const [emojiReq] = tunnel.drainSentJson();
    tunnel.emitFrames([{ type: "res", id: emojiReq.id, ok: true, result: {} }]);
    await expect(emojiPrompt).resolves.toEqual({ kind: "empty" });

    clientB.dispose();
  });
});
