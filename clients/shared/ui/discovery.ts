// Single-owner declarative screen discovery controller shared by Desktop and Mobile.
//
// Guarantees:
// 1. Subscribes to `"helyx.product"` and awaits `ensureCursor()` BEFORE the initial
//    `ui.screens` call so a reload between `unknown_op` and the initial snapshot is never missed.
// 2. Retries transient `ui.screens` failures with bounded exponential backoff.
// 3. Keeps the `"helyx.product"` subscription alive when `ui.screens` returns `unknown_op`.
// 4. Coalesces rapid reloads (single-flight + dirty bit) and suppresses identical replies
//    so unchanged metadata never triggers screen remounts.

import type { ChangesClient } from "../changes";
import { InvokeError } from "../invoke";
import { parseUiScreensReply, uiScreensRepliesEqual } from "./helpers";
import type { UiScreensReply } from "./types";

const PRODUCT_TOPIC = "helyx.product";
const DEFAULT_TIMEOUT_MS = 10_000;
const INITIAL_RETRY_MS = 1_500;
const MAX_RETRY_MS = 10_000;
const CONFIRM_REMOVAL_MS = 400;

export interface DiscoveryRunnerOptions {
  invoke: (op: string, params?: Record<string, unknown>, opts?: { timeoutMs?: number }) => Promise<unknown>;
  changes: Pick<ChangesClient, "subscribe" | "ensureCursor" | "getCursor">;
  onReply: (reply: UiScreensReply | null) => void;
  initialReply?: UiScreensReply | null;
  timeoutMs?: number;
  initialRetryMs?: number;
  maxRetryMs?: number;
  confirmRemovalMs?: number;
}

/**
 * Starts one discovery session for an active connection. Returns a `stop()` cleanup fn.
 */
export function startDeclarativeUiDiscovery(opts: DiscoveryRunnerOptions): () => void {
  const timeoutMs = opts.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const initialRetryMs = opts.initialRetryMs ?? INITIAL_RETRY_MS;
  const maxRetryMs = opts.maxRetryMs ?? MAX_RETRY_MS;
  const confirmRemovalMs = opts.confirmRemovalMs ?? CONFIRM_REMOVAL_MS;

  let cancelled = false;
  let fetching = false;
  let dirty = false;
  let lastReply: UiScreensReply | null = opts.initialReply ?? null;
  let hasEmitted = opts.initialReply !== undefined;
  let unknownOpStreak = 0;
  let retryTimer: ReturnType<typeof setTimeout> | null = null;
  let wakeSleep: (() => void) | null = null;

  const publish = (next: UiScreensReply | null) => {
    if (hasEmitted && uiScreensRepliesEqual(lastReply, next)) return;
    hasEmitted = true;
    lastReply = next;
    opts.onReply(next);
  };

  const cancelRetry = () => {
    if (retryTimer !== null) {
      clearTimeout(retryTimer);
      retryTimer = null;
    }
    const wake = wakeSleep;
    wakeSleep = null;
    wake?.();
  };

  const sleep = (ms: number) =>
    new Promise<void>((resolve) => {
      if (cancelled) return resolve();
      const done = () => {
        if (wakeSleep === stop) wakeSleep = null;
        retryTimer = null;
        resolve();
      };
      const stop = () => {
        if (retryTimer !== null) clearTimeout(retryTimer);
        done();
      };
      wakeSleep = stop;
      retryTimer = setTimeout(done, ms);
    });

  const isProductReloading = async (): Promise<"reloading" | "idle" | "transient"> => {
    try {
      const raw = await opts.invoke("product.status", {}, { timeoutMs });
      if (raw && typeof raw === "object" && (raw as { reloading?: unknown }).reloading === true) {
        return "reloading";
      }
      return "idle";
    } catch (err) {
      if (err instanceof InvokeError && err.code === "unknown_op") return "idle";
      return "transient";
    }
  };

  const fetchOnce = async (): Promise<"done" | "retry" | "confirm_removal"> => {
    try {
      const raw = await opts.invoke("ui.screens", {}, { timeoutMs });
      if (cancelled) return "done";
      unknownOpStreak = 0;
      publish(parseUiScreensReply(raw));
      return "done";
    } catch (err) {
      if (cancelled) return "done";
      if (err instanceof InvokeError && err.code === "unknown_op") {
        // During a product reload, `ProductSupervisor` briefly clears dynamic extensions
        // before re-registering them (which can take longer than 1 s during child shutdown).
        // When screens were already discovered, check `product.status` reload state before
        // publishing `null` and unmounting open drafts.
        if (lastReply !== null) {
          const reloadState = await isProductReloading();
          if (cancelled) return "done";
          if (reloadState === "reloading" || reloadState === "transient") {
            unknownOpStreak = 0;
            return "retry";
          }
          if (unknownOpStreak < 1) {
            unknownOpStreak += 1;
            return "confirm_removal";
          }
        }
        unknownOpStreak = 0;
        publish(null);
        return "done";
      }
      // Transient errors (including `"unavailable"` during product reload) retry with backoff
      // while preserving any already-mounted screens.
      unknownOpStreak = 0;
      return "retry";
    }
  };

  const drain = async () => {
    if (fetching || cancelled) {
      if (fetching && !cancelled) {
        dirty = true;
        cancelRetry();
      }
      return;
    }
    fetching = true;
    try {
      do {
        dirty = false;
        let delay = initialRetryMs;
        while (!cancelled) {
          const status = await fetchOnce();
          if (cancelled || status === "done" || dirty) break;
          if (status === "confirm_removal") {
            await sleep(confirmRemovalMs);
            continue;
          }
          await sleep(delay);
          delay = Math.min(delay * 2, maxRetryMs);
        }
      } while (dirty && !cancelled);
    } finally {
      fetching = false;
    }
  };

  // Subscribe BEFORE fetching `ui.screens` and capture initial cursor so a
  // `helyx.product` reload between `unknown_op` and initial snapshot is never missed.
  const unsub = opts.changes.subscribe([PRODUCT_TOPIC], () => {
    void drain();
  });

  const start = async () => {
    const initialCursor = await opts.changes.ensureCursor();
    if (cancelled) return;
    await drain();
    if (!cancelled && initialCursor === null && opts.changes.getCursor() === null) {
      await opts.changes.ensureCursor();
    }
  };

  void start();

  return () => {
    cancelled = true;
    unsub();
    cancelRetry();
  };
}
