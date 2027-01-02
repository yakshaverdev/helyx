// Shared host-side `window.helyx` Web Surface bridge controller.
//
// Enforces:
// 1. Per-mount `(serverIdentity, epoch, rev, channelToken)` isolation (drops stale messages).
// 2. Strict `ops` allowlist (+ defense-in-depth rejection of core/privileged ops).
// 3. Server-side enforcement via `ui.surface_invoke` (`Authority ∩ screen ops`).
// 4. Strict `topics` allowlist over existing `Helyx.Changes`.
// 5. Concurrent in-flight RPC cap (default 4) so a busy surface never starves chat approvals.

import { InvokeError } from "../invoke";
import { UI_TONES, type UiTone } from "../ui/types";
import { isSupportedUiVersion } from "../uiFallback";
import type {
  WebSurfaceHostController,
  WebSurfaceHostOptions,
  WebSurfaceReply,
  WebSurfaceTheme,
} from "./types";

export const SURFACE_MAX_IN_FLIGHT = 4;
const SURFACE_INVOKE_TIMEOUT_MS = 30_000;
const MAX_CHAT_DRAFT_CHARS = 8_192;
const MAX_TOAST_CHARS = 512;
const TONE_SET = new Set<string>(UI_TONES);

const DISALLOWED_OP_PREFIXES = [
  "ui.",
  "product.",
  "changes.",
  "mobile.",
  "pair.",
  "hub.",
  "push.",
  "records.",
  "session.",
  "sessions.",
];

const OP_RULE = /^[a-z][a-z0-9_]*(\.[a-z0-9_]+)+$/;

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/** Validates a wire op against both the screen's declared allowlist and defense-in-depth rules. */
export function isAllowedSurfaceOp(op: unknown, allowedOps: ReadonlySet<string>): op is string {
  if (typeof op !== "string" || op.length === 0 || op.length > 128) return false;
  if (!OP_RULE.test(op)) return false;
  if (DISALLOWED_OP_PREFIXES.some((prefix) => op.startsWith(prefix))) return false;
  return allowedOps.has(op);
}

/** Parses and validates a `ui.surface` wire reply at the client boundary. */
export function parseWebSurfaceReply(raw: unknown): WebSurfaceReply | null {
  if (!isRecord(raw) || !isSupportedUiVersion(raw.version)) return null;
  if (typeof raw.screen !== "string" || !raw.screen) return null;
  if (typeof raw.rev !== "string" || !raw.rev) return null;
  const unchanged = raw.unchanged === true;
  if (!unchanged && typeof raw.js !== "string") return null;

  const ops = Array.isArray(raw.ops)
    ? raw.ops.filter((o): o is string => typeof o === "string" && o.length > 0)
    : [];
  const topics = Array.isArray(raw.topics)
    ? raw.topics.filter((t): t is string => typeof t === "string" && t.length > 0)
    : [];

  const reply: WebSurfaceReply = {
    version: raw.version as number,
    screen: raw.screen,
    rev: raw.rev,
    unchanged,
    ops,
    topics,
  };
  if (typeof raw.js === "string") reply.js = raw.js;
  if (typeof raw.css === "string") reply.css = raw.css;
  if (typeof raw.error === "string" && raw.error) reply.error = raw.error;
  return reply;
}

export function createWebSurfaceHostController(
  opts: WebSurfaceHostOptions,
): WebSurfaceHostController {
  const allowedOps = new Set(opts.allowedOps);
  const allowedTopics = new Set(opts.allowedTopics);
  const maxInFlight = Math.max(1, opts.maxInFlight ?? SURFACE_MAX_IN_FLIGHT);
  let disposed = false;
  let inFlight = 0;
  const topicUnsubs = new Map<string, () => void>();

  const post = (msg: Parameters<WebSurfaceHostOptions["postToSurface"]>[0]) => {
    if (disposed) return;
    opts.postToSurface(msg);
  };

  const handleInvoke = (id: string, op: unknown, rawParams: unknown) => {
    if (!isAllowedSurfaceOp(op, allowedOps)) {
      post({
        __helyx_surface: 1,
        token: opts.channelToken,
        kind: "invoke_error",
        id,
        code: "forbidden",
        message: `op ${String(op)} is not allowlisted for screen ${opts.screenId}`,
      });
      return;
    }

    if (rawParams !== undefined && !isRecord(rawParams)) {
      post({
        __helyx_surface: 1,
        token: opts.channelToken,
        kind: "invoke_error",
        id,
        code: "bad_params",
        message: "params must be a JSON object",
      });
      return;
    }

    if (inFlight >= maxInFlight) {
      post({
        __helyx_surface: 1,
        token: opts.channelToken,
        kind: "invoke_error",
        id,
        code: "busy",
        message: `too many concurrent surface requests (limit ${maxInFlight})`,
      });
      return;
    }

    inFlight += 1;
    void opts
      .invoke(
        "ui.surface_invoke",
        {
          screen: opts.screenId,
          op,
          params: rawParams ?? {},
        },
        { timeoutMs: SURFACE_INVOKE_TIMEOUT_MS },
      )
      .then(
        (result) => {
          inFlight = Math.max(0, inFlight - 1);
          post({
            __helyx_surface: 1,
            token: opts.channelToken,
            kind: "invoke_ok",
            id,
            result,
          });
        },
        (err: unknown) => {
          inFlight = Math.max(0, inFlight - 1);
          const code = (err instanceof InvokeError ? err.code : null) ?? "failed";
          const message = err instanceof Error ? err.message : String(err);
          post({
            __helyx_surface: 1,
            token: opts.channelToken,
            kind: "invoke_error",
            id,
            code,
            message,
          });
        },
      );
  };

  const handleSubscribe = (topic: unknown) => {
    if (typeof topic !== "string" || !allowedTopics.has(topic)) return;
    if (topicUnsubs.has(topic)) return;
    const unsub = opts.subscribeChanges([topic], (changed) => {
      if (disposed) return;
      if (changed.length === 0 || changed.includes(topic)) {
        post({
          __helyx_surface: 1,
          token: opts.channelToken,
          kind: "change",
          topic,
        });
      }
    });
    topicUnsubs.set(topic, unsub);
  };

  const handleUnsubscribe = (topic: unknown) => {
    if (typeof topic !== "string") return;
    const unsub = topicUnsubs.get(topic);
    if (!unsub) return;
    topicUnsubs.delete(topic);
    unsub();
  };

  return {
    serverIdentity: opts.serverIdentity,
    epoch: opts.epoch,
    rev: opts.rev,
    channelToken: opts.channelToken,

    handleMessage(raw: unknown) {
      if (disposed || !isRecord(raw)) return;
      if (raw.__helyx_surface !== 1 || raw.token !== opts.channelToken) return;

      switch (raw.kind) {
        case "invoke":
          if (typeof raw.id === "string" && raw.id.length > 0 && raw.id.length <= 64) {
            handleInvoke(raw.id, raw.op, raw.params);
          }
          break;

        case "subscribe":
          handleSubscribe(raw.topic);
          break;

        case "unsubscribe":
          handleUnsubscribe(raw.topic);
          break;

        case "open_chat": {
          const prompt =
            typeof raw.prompt === "string" ? raw.prompt.slice(0, MAX_CHAT_DRAFT_CHARS) : undefined;
          const newThread = raw.newThread === true;
          opts.onOpenChat({ prompt, newThread });
          break;
        }

        case "toast": {
          if (typeof raw.message === "string" && raw.message.trim().length > 0) {
            const message = raw.message.trim().slice(0, MAX_TOAST_CHARS);
            const tone =
              typeof raw.tone === "string" && TONE_SET.has(raw.tone)
                ? (raw.tone as UiTone)
                : undefined;
            opts.onToast(message, tone);
          }
          break;
        }

        case "error": {
          if (typeof raw.message === "string" && raw.message.trim().length > 0) {
            opts.onSurfaceError?.(raw.message.trim().slice(0, MAX_TOAST_CHARS));
          }
          break;
        }

        default:
          break;
      }
    },

    updateTheme(theme: WebSurfaceTheme) {
      post({
        __helyx_surface: 1,
        token: opts.channelToken,
        kind: "theme",
        theme,
      });
    },

    inFlightCount: () => inFlight,
    isDisposed: () => disposed,

    dispose() {
      if (disposed) return;
      disposed = true;
      for (const unsub of topicUnsubs.values()) {
        unsub();
      }
      topicUnsubs.clear();
    },
  };
}
