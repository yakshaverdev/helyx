// Isolated Mobile Web Surface renderer (`react-native-webview`).
//
// Security boundaries:
// - Navigation locked via `onShouldStartLoadWithRequest={(req) => frameMayLoad(req.url)}`
//   and `originWhitelist={["*"]}` (so external URLs are rejected before `Linking.openURL`).
// - `frame-src 'none'` CSP prevents nested iframes (e.g. Android WebView) from reaching the bridge.
// - Per-mount random `channelToken` + `(serverGen, epoch, rev)` binding rejects stale messages.

import { useEffect, useMemo, useRef, useState, type ComponentType } from "react";
import { View } from "react-native";
import { useSafeAreaInsets } from "react-native-safe-area-context";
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
import { frameMayLoad, frameTokens } from "../lib/htmlFrame";
import { InvokeError } from "../lib/invoke";
import { useAppState } from "../lib/store";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import type { ShellContext } from "./contributions";
import { Button, T } from "./ui";

const SURFACE_FETCH_TIMEOUT_MS = 30_000;

function sameStringList(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((v, i) => v === b[i]);
}

interface WebViewHandle {
  injectJavaScript?: (script: string) => void;
}

type WebViewProps = Record<string, unknown>;

function loadWebView(): ComponentType<WebViewProps> | null {
  try {
    const mod = require("react-native-webview") as { WebView?: ComponentType<WebViewProps> } | undefined;
    return mod?.WebView ?? null;
  } catch {
    return null;
  }
}

let cachedWebView: ComponentType<WebViewProps> | null | undefined;

export function MobileWebSurfaceScreen({
  screenId,
  title,
  rev,
  ops,
  topics,
  ctx,
}: {
  screenId: string;
  title: string;
  rev: string | null;
  ops: readonly string[];
  topics: readonly string[];
  chrome?: UiScreenChrome;
  ctx: ShellContext;
}) {
  const { c, dark } = useTheme();
  const insets = useSafeAreaInsets();
  const appState = useAppState();
  const connected = appState.phase === "ready" && appState.snapshot.connected;
  const serverGen = appState.serverGen;
  const epoch = appState.snapshot.epoch;
  const opsKey = ops.join("\u0000");
  const topicsKey = topics.join("\u0000");

  if (cachedWebView === undefined) cachedWebView = loadWebView();
  const Frame = cachedWebView;

  const theme = useMemo<WebSurfaceTheme>(
    () => ({
      scheme: dark ? "dark" : "light",
      tokens: frameTokens(c),
      safeArea: {
        top: insets.top,
        right: insets.right,
        bottom: insets.bottom,
        left: insets.left,
      },
    }),
    [c, dark, insets.top, insets.right, insets.bottom, insets.left],
  );

  const [bundle, setBundle] = useState<{
    serverGen: number;
    epoch: number;
    reply: WebSurfaceReply;
  } | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [surfaceError, setSurfaceError] = useState<string | null>(null);
  const [processCrash, setProcessCrash] = useState<string | null>(null);
  const [mountNonce, setMountNonce] = useState(0);
  const [retryTick, setRetryTick] = useState(0);

  const webViewRef = useRef<WebViewHandle | null>(null);
  const controllerRef = useRef<WebSurfaceHostController | null>(null);
  const loadedRef = useRef<{ serverGen: number; rev: string; reply: WebSurfaceReply } | null>(null);
  const ctxRef = useRef(ctx);
  ctxRef.current = ctx;
  const themeRef = useRef(theme);
  themeRef.current = theme;

  useEffect(() => {
    if (!connected) {
      setLoading(false);
      return;
    }

    let cancelled = false;
    const prev = loadedRef.current;
    const have = prev && prev.serverGen === serverGen ? prev.rev : undefined;

    if (!prev || prev.serverGen !== serverGen) {
      loadedRef.current = null;
      setBundle(null);
      setLoading(true);
    }
    setError(null);
    setProcessCrash(null);

    const fetchSurface = async () => {
      try {
        const params: Record<string, unknown> = { screen: screenId };
        if (have) params.have = have;

        const raw = await ctxRef.current.store.bridge.invoke("ui.surface", params, {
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
          parsed.unchanged && prev && prev.serverGen === serverGen && prev.rev === parsed.rev;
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

        const permsUnchanged =
          isSameLoaded &&
          sameStringList(prev.reply.ops, effective.ops) &&
          sameStringList(prev.reply.topics, effective.topics);

        loadedRef.current = { serverGen, rev: effective.rev, reply: effective };
        setBundle((current) => {
          if (
            permsUnchanged &&
            current &&
            current.serverGen === serverGen &&
            current.epoch === epoch &&
            current.reply.rev === effective.rev
          ) {
            return current;
          }
          return { serverGen, epoch, reply: effective };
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
  }, [connected, serverGen, epoch, screenId, rev, opsKey, topicsKey, retryTick]);

  const activeBundle =
    connected && bundle && bundle.serverGen === serverGen && bundle.epoch === epoch
      ? bundle.reply
      : null;

  const mountSpec = useMemo(() => {
    if (!activeBundle || typeof activeBundle.js !== "string") return null;
    const channelToken = generateSurfaceToken();
    const doc = buildWebSurfaceDocument({
      js: activeBundle.js,
      css: activeBundle.css,
      theme: themeRef.current,
      channelToken,
      transport: "reactNativeWebView",
    });
    return {
      key: `${serverGen}:${epoch}:${activeBundle.rev}:${mountNonce}:${channelToken}`,
      rev: activeBundle.rev,
      channelToken,
      source: { html: doc, baseUrl: "about:blank" },
      ops: activeBundle.ops,
      topics: activeBundle.topics,
    };
  }, [activeBundle, serverGen, epoch, mountNonce]);

  useEffect(() => {
    if (!mountSpec || processCrash) return;

    const controller = createWebSurfaceHostController({
      screenId,
      serverIdentity: `mobile:${serverGen}`,
      epoch,
      rev: mountSpec.rev,
      channelToken: mountSpec.channelToken,
      allowedOps: mountSpec.ops,
      allowedTopics: mountSpec.topics,
      invoke: (op, params, opts) => ctxRef.current.store.bridge.invoke(op, params, opts),
      subscribeChanges: (subTopics, fn) =>
        ctxRef.current.store.subscribeChanges(subTopics, (ev) =>
          fn(ev.bootChanged ? [] : ev.changedTopics),
        ),
      onOpenChat: (opts) => ctxRef.current.openChat(opts),
      onToast: (message) => ctxRef.current.toast(message),
      onSurfaceError: (message) => setSurfaceError(message),
      postToSurface: (msg) => {
        const serialized = JSON.stringify(msg)
          .replace(/</g, "\\u003c")
          .replace(/>/g, "\\u003e")
          .replace(/\u2028/g, "\\u2028")
          .replace(/\u2029/g, "\\u2029");
        webViewRef.current?.injectJavaScript?.(
          `window.__helyxSurfaceRecv && window.__helyxSurfaceRecv(${serialized}); true;`,
        );
      },
    });
    controllerRef.current = controller;

    return () => {
      controller.dispose();
      if (controllerRef.current === controller) {
        controllerRef.current = null;
      }
    };
  }, [mountSpec, processCrash, serverGen, epoch, screenId]);

  const handleProcessCrash = () => {
    controllerRef.current?.dispose();
    controllerRef.current = null;
    loadedRef.current = null;
    setBundle(null);
    setProcessCrash(`Web surface "${title}" stopped unexpectedly.`);
  };

  useEffect(() => {
    controllerRef.current?.updateTheme(theme);
  }, [theme]);

  if (!Frame) {
    return (
      <View style={{ flex: 1, padding: 20, justifyContent: "center", backgroundColor: c.stage }}>
        <T variant="body" tone="ink2">
          WebView runtime is unavailable in this build ({title}).
        </T>
      </View>
    );
  }

  if (loading && !mountSpec) {
    return (
      <View style={{ flex: 1, padding: 20, justifyContent: "center", alignItems: "center", backgroundColor: c.stage }}>
        <T variant="meta" tone="ink3">
          Loading {title}…
        </T>
      </View>
    );
  }

  if (processCrash) {
    return (
      <View style={{ flex: 1, padding: 20, gap: 12, backgroundColor: c.stage }}>
        <View style={{ padding: 14, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you }}>
          <T variant="body" tone="youInk">
            {processCrash}
          </T>
        </View>
        <Button
          label="Reload surface"
          kind="quiet"
          onPress={() => {
            setProcessCrash(null);
            setMountNonce((n) => n + 1);
            setRetryTick((n) => n + 1);
          }}
        />
      </View>
    );
  }

  if (!mountSpec) {
    return (
      <View style={{ flex: 1, padding: 20, gap: 12, backgroundColor: c.stage }}>
        <View style={{ padding: 14, borderRadius: radius.block, backgroundColor: c.youSoft, borderWidth: 1, borderColor: c.you }}>
          <T variant="body" tone="youInk">
            {error ?? `No compiled web surface for ${title}.`}
          </T>
        </View>
        <Button label="Retry" kind="quiet" onPress={() => setRetryTick((n) => n + 1)} />
      </View>
    );
  }

  return (
    <View style={{ flex: 1, backgroundColor: c.stage }}>
      {error || surfaceError ? (
        <View style={{ paddingHorizontal: 14, paddingVertical: 8, backgroundColor: c.youSoft, borderBottomWidth: 1, borderBottomColor: c.you }}>
          <T variant="meta" tone="youInk">
            {error ?? surfaceError}
          </T>
        </View>
      ) : null}
      <Frame
        key={mountSpec.key}
        ref={webViewRef}
        source={mountSpec.source}
        originWhitelist={["*"]}
        javaScriptEnabled
        domStorageEnabled={false}
        allowFileAccess={false}
        allowFileAccessFromFileURLs={false}
        allowUniversalAccessFromFileURLs={false}
        allowsLinkPreview={false}
        mixedContentMode="never"
        setSupportMultipleWindows={false}
        javaScriptCanOpenWindowsAutomatically={false}
        onShouldStartLoadWithRequest={(request: { url: string }) => frameMayLoad(request.url)}
        onRenderProcessGone={handleProcessCrash}
        onContentProcessDidTerminate={handleProcessCrash}
        onMessage={(event: { nativeEvent?: { data?: string } }) => {
          const raw = event?.nativeEvent?.data;
          if (typeof raw !== "string") return;
          try {
            controllerRef.current?.handleMessage(JSON.parse(raw));
          } catch {
            // Ignore malformed non-JSON messages.
          }
        }}
        style={{ flex: 1, backgroundColor: c.stage }}
      />
    </View>
  );
}
