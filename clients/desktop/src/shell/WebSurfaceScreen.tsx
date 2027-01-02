// Isolated Desktop Web Surface renderer (`<iframe sandbox="allow-scripts" srcDoc={...} />`).
//
// Security boundaries:
// - `sandbox="allow-scripts"` WITHOUT `allow-same-origin` -> opaque `null` origin,
//   zero Tauri invoke access, zero parent DOM access, zero cross-server storage.
// - Per-mount random `channelToken` + `event.source === iframe.contentWindow` check.
// - Bound to `(serverIdentity, epoch, rev)` — stale messages are dropped on
//   navigation, reload, disconnect, or server switch.
// - Crash/hang ledger (`surfaceLedger.ts`) skips repeatedly crashing revisions until retry or new rev.

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { UiScreenChrome } from "../../../shared/ui";
import {
  buildWebSurfaceDocument,
  createWebSurfaceHostController,
  generateSurfaceToken,
  parseWebSurfaceReply,
  type WebSurfaceHostController,
  type WebSurfaceReply,
  type WebSurfaceTheme,
} from "../../../shared/webSurface";
import { FRAME_TOKENS } from "../lib/htmlFrame";
import { InvokeError } from "../lib/invoke";
import { HEALTHY_DELAY_MS } from "../lib/safeMode";
import {
  clearSurfaceFailures,
  isSurfaceBlocked,
  recordSurfaceAttempt,
  releaseSurfaceAttempt,
} from "../lib/surfaceLedger";
import type { DesktopState } from "../lib/types";
import type { ShellApi } from "./regions";

const SURFACE_FETCH_TIMEOUT_MS = 30_000;

function safeStorage(): Storage | null {
  try {
    return typeof localStorage === "undefined" ? null : localStorage;
  } catch {
    return null;
  }
}

function readDesktopTheme(): WebSurfaceTheme {
  if (typeof document === "undefined") {
    return { scheme: "light", tokens: {}, safeArea: { top: 0, right: 0, bottom: 0, left: 0 } };
  }
  const root = document.documentElement;
  const style = getComputedStyle(root);
  const tokens = Object.fromEntries(
    FRAME_TOKENS.map((name) => [name, style.getPropertyValue(`--${name}`).trim()]),
  );
  const scheme = root.dataset.theme === "dark" || style.colorScheme === "dark" ? "dark" : "light";
  return { scheme, tokens, safeArea: { top: 0, right: 0, bottom: 0, left: 0 } };
}

function useDesktopSurfaceTheme(): WebSurfaceTheme {
  const [theme, setTheme] = useState<WebSurfaceTheme>(readDesktopTheme);
  useEffect(() => {
    const update = () => setTheme(readDesktopTheme());
    const observer = new MutationObserver(update);
    observer.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme", "style", "class"],
    });
    const media = window.matchMedia?.("(prefers-color-scheme: dark)");
    media?.addEventListener("change", update);
    return () => {
      observer.disconnect();
      media?.removeEventListener("change", update);
    };
  }, []);
  return theme;
}

function sameStringList(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((v, i) => v === b[i]);
}

function serverScopeKeyOf(state: DesktopState): string {
  if (state.active_server.kind === "paired") {
    return `paired:${state.active_server.name}:${state.active_server.address}:${state.active_server.pin ?? ""}`;
  }
  return `local:${state.data_dir ?? ""}`;
}

export function WebSurfaceScreen({
  screenId,
  title,
  rev,
  ops,
  topics,
  chrome = "default",
  api,
}: {
  screenId: string;
  title: string;
  rev: string | null;
  ops: readonly string[];
  topics: readonly string[];
  chrome?: UiScreenChrome;
  api: ShellApi;
}) {
  const theme = useDesktopSurfaceTheme();
  const connected = api.state.server.kind === "connected";
  const serverScopeKey = serverScopeKeyOf(api.state);
  const epoch = typeof api.state.server_epoch === "number" ? api.state.server_epoch : null;
  const opsKey = ops.join("\u0000");
  const topicsKey = topics.join("\u0000");

  const [bundle, setBundle] = useState<{
    scopeKey: string;
    epoch: number | null;
    reply: WebSurfaceReply;
  } | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [surfaceError, setSurfaceError] = useState<string | null>(null);
  const [blockedRev, setBlockedRev] = useState<string | null>(null);
  const [retryTick, setRetryTick] = useState(0);

  const iframeRef = useRef<HTMLIFrameElement | null>(null);
  const controllerRef = useRef<WebSurfaceHostController | null>(null);
  const loadedRef = useRef<{ scopeKey: string; rev: string; reply: WebSurfaceReply } | null>(null);
  const apiRef = useRef(api);
  apiRef.current = api;
  const themeRef = useRef(theme);
  themeRef.current = theme;

  // Fetch compiled surface bundle whenever server, epoch, or `rev` changes.
  useEffect(() => {
    if (!connected) {
      setLoading(false);
      return;
    }

    let cancelled = false;
    const prev = loadedRef.current;
    const have = prev && prev.scopeKey === serverScopeKey ? prev.rev : undefined;

    if (!prev || prev.scopeKey !== serverScopeKey) {
      loadedRef.current = null;
      setBundle(null);
      setLoading(true);
    }
    setError(null);
    setBlockedRev(null);

    const fetchSurface = async () => {
      try {
        const params: Record<string, unknown> = { screen: screenId };
        if (have) params.have = have;

        const raw = await apiRef.current.bridge.invoke("ui.surface", params, {
          timeoutMs: SURFACE_FETCH_TIMEOUT_MS,
        });
        if (cancelled) return;

        const parsed = parseWebSurfaceReply(raw);
        if (!parsed) {
          setError("Server returned an invalid web surface response.");
          setLoading(false);
          return;
        }

        const isSameLoaded =
          parsed.unchanged && prev && prev.scopeKey === serverScopeKey && prev.rev === parsed.rev;
        const effective: WebSurfaceReply = isSameLoaded
          ? {
              ...prev.reply,
              ops: parsed.ops,
              topics: parsed.topics,
              error: parsed.error,
            }
          : parsed;

        if (typeof effective.js !== "string") {
          setError("Web surface bundle is missing executable JavaScript.");
          setLoading(false);
          return;
        }

        if (isSurfaceBlocked(safeStorage(), serverScopeKey, screenId, effective.rev)) {
          loadedRef.current = null;
          setBundle(null);
          setBlockedRev(effective.rev);
          setError(
            `Skipped web surface ${screenId} (${effective.rev.slice(0, 8)}) after repeated hangs/crashes.`,
          );
          setLoading(false);
          return;
        }

        const permsUnchanged =
          isSameLoaded &&
          sameStringList(prev.reply.ops, effective.ops) &&
          sameStringList(prev.reply.topics, effective.topics);

        loadedRef.current = { scopeKey: serverScopeKey, rev: effective.rev, reply: effective };
        setBundle((current) => {
          if (
            permsUnchanged &&
            current &&
            current.scopeKey === serverScopeKey &&
            current.epoch === epoch &&
            current.reply.rev === effective.rev
          ) {
            return current;
          }
          return { scopeKey: serverScopeKey, epoch, reply: effective };
        });
        setError(effective.error ?? null);
        if (!permsUnchanged) setSurfaceError(null);
        setLoading(false);
      } catch (err) {
        if (cancelled) return;
        const msg =
          err instanceof InvokeError
            ? err.message
            : err instanceof Error
              ? err.message
              : String(err);
        setError(msg);
        setLoading(false);
      }
    };

    void fetchSurface();
    return () => {
      cancelled = true;
    };
  }, [connected, serverScopeKey, epoch, screenId, rev, opsKey, topicsKey, retryTick]);

  const activeBundle =
    connected && bundle && bundle.scopeKey === serverScopeKey && bundle.epoch === epoch
      ? bundle.reply
      : null;

  // Construct isolated srcDoc + fresh per-mount channel token whenever the active surface rev/epoch changes.
  const mountSpec = useMemo(() => {
    if (!activeBundle || typeof activeBundle.js !== "string") return null;
    const channelToken = generateSurfaceToken();
    const doc = buildWebSurfaceDocument({
      js: activeBundle.js,
      css: activeBundle.css,
      theme: themeRef.current,
      channelToken,
      transport: "postMessage",
    });
    return {
      key: `${serverScopeKey}:${epoch ?? "none"}:${activeBundle.rev}:${channelToken}`,
      rev: activeBundle.rev,
      channelToken,
      doc,
      ops: activeBundle.ops,
      topics: activeBundle.topics,
    };
  }, [activeBundle, serverScopeKey, epoch]);

  // Mount bridge controller + crash ledger lifecycle bound to `(serverScopeKey, epoch, rev, channelToken)`.
  useEffect(() => {
    if (!mountSpec) return;

    const store = safeStorage();
    let healthy = false;
    recordSurfaceAttempt(store, serverScopeKey, screenId, mountSpec.rev);
    const healthyTimer = setTimeout(() => {
      healthy = true;
      clearSurfaceFailures(store, serverScopeKey, screenId, mountSpec.rev);
    }, HEALTHY_DELAY_MS);

    const controller = createWebSurfaceHostController({
      screenId,
      serverIdentity: serverScopeKey,
      epoch,
      rev: mountSpec.rev,
      channelToken: mountSpec.channelToken,
      allowedOps: mountSpec.ops,
      allowedTopics: mountSpec.topics,
      invoke: (op, params, opts) => apiRef.current.bridge.invoke(op, params, opts),
      subscribeChanges: (subTopics, fn) =>
        apiRef.current.subscribeChanges(subTopics, (ev) =>
          fn(ev.bootChanged ? [] : ev.changedTopics),
        ),
      onOpenChat: (opts) => apiRef.current.openChat(opts),
      onToast: (message) => apiRef.current.toast(message),
      onSurfaceError: (message) => setSurfaceError(message),
      postToSurface: (msg) => {
        iframeRef.current?.contentWindow?.postMessage(msg, "*");
      },
    });
    controllerRef.current = controller;

    const onWindowMessage = (event: MessageEvent) => {
      const win = iframeRef.current?.contentWindow;
      if (!win || event.source !== win) return;
      controller.handleMessage(event.data);
    };
    window.addEventListener("message", onWindowMessage);

    return () => {
      clearTimeout(healthyTimer);
      window.removeEventListener("message", onWindowMessage);
      controller.dispose();
      if (controllerRef.current === controller) {
        controllerRef.current = null;
      }
      if (!healthy) {
        releaseSurfaceAttempt(store, serverScopeKey, screenId, mountSpec.rev);
      }
    };
  }, [mountSpec, serverScopeKey, screenId, epoch]);

  // Send live theme updates into the mounted surface without reloading the iframe.
  useEffect(() => {
    controllerRef.current?.updateTheme(theme);
  }, [theme]);

  const handleRetryBlocked = useCallback(() => {
    if (!blockedRev) return;
    clearSurfaceFailures(safeStorage(), serverScopeKey, screenId, blockedRev);
    setBlockedRev(null);
    setError(null);
    setRetryTick((n) => n + 1);
  }, [blockedRev, serverScopeKey, screenId]);

  if (!connected && !mountSpec) {
    return (
      <div className="web-surface-status">
        <p className="hui-subtitle">Waiting for server connection…</p>
      </div>
    );
  }

  if (loading && !mountSpec) {
    return (
      <div className="web-surface-status">
        <p className="hui-subtitle">Loading {title}…</p>
      </div>
    );
  }

  if (blockedRev && !mountSpec) {
    return (
      <div className="web-surface-status">
        <div className="hui-callout tone-warning" role="alert">
          <div className="hui-callout-body">{error}</div>
          <div className="hui-actions">
            <button type="button" className="hui-btn" onClick={handleRetryBlocked}>
              Try again
            </button>
          </div>
        </div>
      </div>
    );
  }

  if (!mountSpec) {
    return (
      <div className="web-surface-status">
        <div className="hui-callout tone-warning" role="alert">
          <div className="hui-callout-body">{error ?? `No compiled web surface for ${title}.`}</div>
          <div className="hui-actions">
            <button type="button" className="hui-btn" onClick={() => setRetryTick((n) => n + 1)}>
              Retry
            </button>
          </div>
        </div>
      </div>
    );
  }

  return (
    <div className="web-surface-host" data-chrome={chrome}>
      {(error || surfaceError) && (
        <div className="web-surface-banner" role="alert">
          <span>{error ?? surfaceError}</span>
          <button type="button" className="hui-btn sm" onClick={() => { setError(null); setSurfaceError(null); }}>
            Dismiss
          </button>
        </div>
      )}
      <iframe
        key={mountSpec.key}
        ref={iframeRef}
        title={title}
        className="web-surface-frame"
        sandbox="allow-scripts"
        referrerPolicy="no-referrer"
        srcDoc={mountSpec.doc}
      />
    </div>
  );
}
