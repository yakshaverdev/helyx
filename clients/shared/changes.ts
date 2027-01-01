// Single shared `changes.wait` long-poll client per connection.
//
// Desktop and Mobile both use this client so product UI reloads (`helyx.product`)
// and declarative `Helyx.UI` screen topics share ONE in-flight `changes.wait`
// request per connection instead of multiplying long-poll slots.

import { InvokeError } from "./invoke";

const DEFAULT_WAIT_MS = 25_000;
const DEFAULT_SNAPSHOT_TIMEOUT_MS = 10_000;
const DEFAULT_INITIAL_RETRY_MS = 1_500;
const DEFAULT_MAX_RETRY_MS = 10_000;

export interface ChangesCursor {
  boot: string;
  revs: Record<string, number>;
}

export interface ChangesEvent {
  boot: string;
  revs: Record<string, number>;
  changedTopics: readonly string[];
  bootChanged: boolean;
}

export type ChangesInvoke = (
  op: string,
  params?: Record<string, unknown>,
  opts?: { timeoutMs?: number },
) => Promise<unknown>;

export interface ChangesClientOptions {
  waitMs?: number;
  snapshotTimeoutMs?: number;
  initialRetryMs?: number;
  maxRetryMs?: number;
  /** Whether the loop starts active immediately on first subscription (default `true`). */
  active?: boolean;
}

export interface ChangesClient {
  /** Subscribes to one or more static topics (`"*"` matches any change). Returns unsubscribe fn. */
  subscribe(topics: readonly string[], listener: (event: ChangesEvent) => void): () => void;
  /** Returns the last known cursor, or `null` before the first snapshot completes. */
  getCursor(): ChangesCursor | null;
  /**
   * Resolves once the initial `changes.wait` cursor for the current connection
   * is captured (or `null` if inactive/unsupported/unavailable on initial fetch).
   * Safe to call concurrently: shares one in-flight snapshot call.
   */
  ensureCursor(): Promise<ChangesCursor | null>;
  /** Enables or pauses polling (e.g. on connect/disconnect). Switching to active resets cursor. */
  setActive(active: boolean): void;
  /** Resets cursor & unsupported state for a new server/epoch and restarts if active with subscribers. */
  reset(): void;
  /** Stops all polling, timers, and clears subscribers. */
  dispose(): void;
}

interface ChangesWaitReply {
  boot?: unknown;
  revs?: unknown;
  changed?: unknown;
}

interface Subscriber {
  topics: Set<string>;
  listener: (event: ChangesEvent) => void;
  /** True once this subscriber has observed a valid baseline cursor on this connection. */
  synced: boolean;
  /** True when the subscriber joined while inactive/backing off or missed its initial snapshot. */
  pendingCatchUp: boolean;
}

function parseReply(reply: ChangesWaitReply | null | undefined): ChangesCursor | null {
  if (!reply || typeof reply.boot !== "string" || !reply.revs || typeof reply.revs !== "object" || Array.isArray(reply.revs)) {
    return null;
  }
  const revs: Record<string, number> = {};
  for (const [k, v] of Object.entries(reply.revs as Record<string, unknown>)) {
    if (typeof v === "number" && Number.isFinite(v)) revs[k] = v;
  }
  return { boot: reply.boot, revs };
}

function isUnsupportedError(err: unknown): boolean {
  return err instanceof InvokeError && (err.code === "unknown_op" || err.code === "bad_params");
}

function changedTopicList(prev: Record<string, number>, next: Record<string, number>): string[] {
  const changed: string[] = [];
  const keys = new Set([...Object.keys(prev), ...Object.keys(next)]);
  for (const key of keys) {
    if (prev[key] !== next[key]) changed.push(key);
  }
  return changed;
}

export function createChangesClient(
  invoke: ChangesInvoke,
  opts: ChangesClientOptions = {},
): ChangesClient {
  const waitMs = opts.waitMs ?? DEFAULT_WAIT_MS;
  const snapshotTimeoutMs = opts.snapshotTimeoutMs ?? DEFAULT_SNAPSHOT_TIMEOUT_MS;
  const initialRetryMs = opts.initialRetryMs ?? DEFAULT_INITIAL_RETRY_MS;
  const maxRetryMs = opts.maxRetryMs ?? DEFAULT_MAX_RETRY_MS;

  const subscribers = new Set<Subscriber>();
  let active = opts.active ?? true;
  let disposed = false;
  let unsupported = false;
  let gen = 0;
  let cursor: ChangesCursor | null = null;
  let lastCursor: ChangesCursor | null = null;
  let runningGen = 0;
  let cursorWaiters: Array<(c: ChangesCursor | null) => void> = [];
  let sleepCancel: (() => void) | null = null;

  function resolveCursorWaiters(value: ChangesCursor | null): void {
    const pending = cursorWaiters;
    cursorWaiters = [];
    for (const resolve of pending) resolve(value);
  }

  function markUnsyncedSubscribersPending(): void {
    for (const sub of subscribers) {
      if (!sub.synced) sub.pendingCatchUp = true;
    }
  }

  function cancelSleep(): void {
    const cancel = sleepCancel;
    sleepCancel = null;
    cancel?.();
  }

  function sleep(ms: number, myGen: number): Promise<void> {
    if (myGen !== gen || disposed || !active) return Promise.resolve();
    return new Promise((resolve) => {
      const done = () => {
        if (sleepCancel === stop) sleepCancel = null;
        resolve();
      };
      const timer = setTimeout(done, ms);
      const stop = () => {
        clearTimeout(timer);
        done();
      };
      sleepCancel = stop;
    });
  }

  function deliver(sub: Subscriber, event: ChangesEvent): void {
    try {
      sub.listener(event);
    } catch {
      // Isolate subscriber failures so one broken listener never stalls the shared loop.
    }
  }

  function notify(event: ChangesEvent): void {
    for (const sub of [...subscribers]) {
      const hit =
        event.bootChanged ||
        sub.topics.has("*") ||
        event.changedTopics.some((t) => sub.topics.has(t));
      if (!hit) continue;
      deliver(sub, event);
    }
  }

  function notifyOnSnapshot(next: ChangesCursor, prev: ChangesCursor | null): void {
    const bootChanged = prev ? next.boot !== prev.boot : false;
    const changedTopics = prev ? changedTopicList(prev.revs, next.revs) : [];
    const hasChanges = bootChanged || changedTopics.length > 0;
    const allTopics = Object.keys(next.revs);

    for (const sub of [...subscribers]) {
      const wasSynced = sub.synced;
      sub.synced = true;
      if (sub.pendingCatchUp) {
        sub.pendingCatchUp = false;
        deliver(sub, {
          boot: next.boot,
          revs: next.revs,
          changedTopics: allTopics,
          bootChanged: true,
        });
        continue;
      }
      if (!wasSynced || !prev || !hasChanges) continue;
      const hit =
        bootChanged ||
        sub.topics.has("*") ||
        changedTopics.some((t) => sub.topics.has(t));
      if (hit) {
        deliver(sub, {
          boot: next.boot,
          revs: next.revs,
          changedTopics,
          bootChanged,
        });
      }
    }
  }

  function maybeStart(): void {
    if (disposed || !active || unsupported) return;
    if (subscribers.size === 0 && cursorWaiters.length === 0) return;
    if (runningGen === gen && gen > 0) return;
    const myGen = ++gen;
    runningGen = myGen;
    void runLoop(myGen);
  }

  async function runLoop(myGen: number): Promise<void> {
    let retryMs = initialRetryMs;

    try {
      while (myGen === gen && !disposed && active && !unsupported) {
        if (subscribers.size === 0 && cursorWaiters.length === 0) break;

        if (cursor === null) {
          try {
            const raw = (await invoke("changes.wait", {}, { timeoutMs: snapshotTimeoutMs })) as ChangesWaitReply;
            if (myGen !== gen || disposed || !active) return;
            const parsed = parseReply(raw);
            if (!parsed) {
              markUnsyncedSubscribersPending();
              resolveCursorWaiters(null);
              await sleep(retryMs, myGen);
              retryMs = Math.min(retryMs * 2, maxRetryMs);
              continue;
            }
            cursor = parsed;
            retryMs = initialRetryMs;
            const prev = lastCursor;
            lastCursor = null;
            resolveCursorWaiters(cursor);
            notifyOnSnapshot(cursor, prev);
            // If no subscribers remain after ensureCursor(), stop cleanly.
            if (subscribers.size === 0) break;
            continue;
          } catch (err) {
            if (myGen !== gen || disposed || !active) return;
            if (isUnsupportedError(err)) {
              unsupported = true;
              lastCursor = null;
              for (const sub of subscribers) {
                sub.synced = false;
                sub.pendingCatchUp = false;
              }
              resolveCursorWaiters(null);
              return;
            }
            markUnsyncedSubscribersPending();
            resolveCursorWaiters(null);
            if (subscribers.size === 0) break;
            await sleep(retryMs, myGen);
            retryMs = Math.min(retryMs * 2, maxRetryMs);
            continue;
          }
        }

        const current = cursor;
        try {
          const raw = (await invoke(
            "changes.wait",
            { after: { boot: current.boot, revs: current.revs }, wait_ms: waitMs },
            { timeoutMs: waitMs + snapshotTimeoutMs },
          )) as ChangesWaitReply;
          if (myGen !== gen || disposed || !active) return;
          const next = parseReply(raw);
          if (!next) {
            await sleep(retryMs, myGen);
            retryMs = Math.min(retryMs * 2, maxRetryMs);
            continue;
          }
          retryMs = initialRetryMs;
          const bootChanged = next.boot !== current.boot;
          const changedTopics = changedTopicList(current.revs, next.revs);
          cursor = next;
          if (bootChanged || changedTopics.length > 0) {
            notify({ boot: next.boot, revs: next.revs, changedTopics, bootChanged });
          }
        } catch (err) {
          if (myGen !== gen || disposed || !active) return;
          if (isUnsupportedError(err)) {
            unsupported = true;
            return;
          }
          await sleep(retryMs, myGen);
          retryMs = Math.min(retryMs * 2, maxRetryMs);
        }
      }
    } finally {
      if (runningGen === myGen) runningGen = 0;
    }
  }

  function stopAndReset(clearUnsupported: boolean, keepBaseline: boolean): void {
    if (keepBaseline && subscribers.size > 0) {
      if (cursor !== null) lastCursor = cursor;
      markUnsyncedSubscribersPending();
    } else {
      lastCursor = null;
      for (const sub of subscribers) {
        sub.synced = false;
        sub.pendingCatchUp = false;
      }
    }
    gen++;
    runningGen = 0;
    cursor = null;
    if (clearUnsupported) unsupported = false;
    cancelSleep();
    resolveCursorWaiters(null);
  }

  return {
    subscribe(topics, listener) {
      if (disposed) return () => {};
      const sub: Subscriber = {
        topics: new Set(topics),
        listener,
        synced: active && cursor !== null,
        pendingCatchUp: !active || (cursor === null && sleepCancel !== null),
      };
      subscribers.add(sub);
      maybeStart();
      return () => {
        subscribers.delete(sub);
        if (subscribers.size === 0) {
          lastCursor = null;
          if (cursorWaiters.length === 0) cancelSleep();
        }
      };
    },

    getCursor() {
      return cursor ? { boot: cursor.boot, revs: { ...cursor.revs } } : null;
    },

    ensureCursor() {
      if (disposed || unsupported) return Promise.resolve(null);
      if (!active) {
        markUnsyncedSubscribersPending();
        return Promise.resolve(null);
      }
      if (cursor) return Promise.resolve({ boot: cursor.boot, revs: { ...cursor.revs } });
      return new Promise((resolve) => {
        cursorWaiters.push((c) => resolve(c ? { boot: c.boot, revs: { ...c.revs } } : null));
        // If the loop is currently backing off after a transient initial failure, wake it now.
        cancelSleep();
        maybeStart();
      });
    },

    setActive(next) {
      if (disposed || active === next) return;
      active = next;
      stopAndReset(true, true);
      if (active) maybeStart();
    },

    reset() {
      if (disposed) return;
      stopAndReset(true, true);
      if (active) maybeStart();
    },

    dispose() {
      if (disposed) return;
      disposed = true;
      active = false;
      subscribers.clear();
      stopAndReset(false, false);
    },
  };
}
