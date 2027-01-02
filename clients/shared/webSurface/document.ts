// Self-contained isolated HTML document builder for Cross-Platform Web Surfaces.
//
// Desktop mounts this document in `<iframe sandbox="allow-scripts" srcDoc={doc} />`
// (no `allow-same-origin` -> opaque `null` origin, zero Tauri access).
// Mobile mounts this document in `react-native-webview` with navigation locked
// (`frameMayLoad`) and `frame-src 'none'` CSP so nested iframes cannot reach the bridge.
//
// Note: Inline chat `HtmlBlock` (`clients/shared/htmlFrame.ts`) remains permanently
// unprivileged with zero bridge and zero RPC.

import type { WebSurfaceTheme, WebSurfaceTransport } from "./types";

export const WEB_SURFACE_CSP =
  "default-src 'none'; script-src 'unsafe-inline' blob:; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'; connect-src 'none'";

/** Generates a 128-bit per-mount random hex channel token. */
export function generateSurfaceToken(): string {
  const bytes = new Uint8Array(16);
  if (typeof globalThis.crypto?.getRandomValues === "function") {
    globalThis.crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < bytes.length; i++) {
      bytes[i] = Math.floor(Math.random() * 256);
    }
  }
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

function sanitizeTheme(theme: WebSurfaceTheme): WebSurfaceTheme {
  const tokens: Record<string, string> = {};
  for (const [name, value] of Object.entries(theme.tokens)) {
    if (/^[a-z0-9-]+$/.test(name) && typeof value === "string" && value && !/[<>{};]/.test(value)) {
      tokens[name] = value;
    }
  }
  const sa = theme.safeArea;
  const clampInset = (n: unknown) =>
    typeof n === "number" && Number.isFinite(n) && n >= 0 ? Math.min(Math.round(n), 256) : 0;
  return {
    scheme: theme.scheme === "dark" ? "dark" : "light",
    tokens,
    safeArea: {
      top: clampInset(sa?.top),
      right: clampInset(sa?.right),
      bottom: clampInset(sa?.bottom),
      left: clampInset(sa?.left),
    },
  };
}

function cssVarsFromTheme(theme: WebSurfaceTheme): string {
  const parts = Object.entries(theme.tokens).map(([name, value]) => `--${name}: ${value};`);
  parts.push(
    `--safe-top: ${theme.safeArea.top}px;`,
    `--safe-right: ${theme.safeArea.right}px;`,
    `--safe-bottom: ${theme.safeArea.bottom}px;`,
    `--safe-left: ${theme.safeArea.left}px;`,
  );
  return parts.join(" ");
}

function safeJsonEmbed(value: unknown): string {
  return JSON.stringify(value)
    .replace(/</g, "\\u003c")
    .replace(/>/g, "\\u003e")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
}

function buildBootstrapScript(
  channelToken: string,
  initialTheme: WebSurfaceTheme,
  transport: WebSurfaceTransport,
  surfaceJs: string,
  surfaceCss: string,
): string {
  const tokenJson = safeJsonEmbed(channelToken);
  const themeJson = safeJsonEmbed(initialTheme);
  const transportJson = safeJsonEmbed(transport);
  const jsJson = safeJsonEmbed(surfaceJs);
  const cssJson = safeJsonEmbed(surfaceCss);

  return `(function(){
  "use strict";
  var TOKEN = ${tokenJson};
  var TRANSPORT = ${transportJson};
  var SURFACE_JS = ${jsJson};
  var SURFACE_CSS = ${cssJson};
  var currentTheme = ${themeJson};
  var nextId = 1;
  var pending = new Map();
  var topicListeners = new Map();
  var themeListeners = new Set();

  function sendToHost(payload) {
    var msg = Object.assign({ __helyx_surface: 1, token: TOKEN }, payload);
    if (TRANSPORT === "reactNativeWebView") {
      if (window.ReactNativeWebView && typeof window.ReactNativeWebView.postMessage === "function") {
        window.ReactNativeWebView.postMessage(JSON.stringify(msg));
      }
    } else if (window.parent && window.parent !== window) {
      window.parent.postMessage(msg, "*");
    }
  }

  function applyTheme(next) {
    if (!next || typeof next !== "object") return;
    currentTheme = next;
    var root = document.documentElement;
    if (root) {
      root.style.colorScheme = next.scheme === "dark" ? "dark" : "light";
      root.dataset.theme = next.scheme === "dark" ? "dark" : "light";
      if (next.tokens && typeof next.tokens === "object") {
        Object.keys(next.tokens).forEach(function(k) {
          if (/^[a-z0-9-]+$/.test(k)) root.style.setProperty("--" + k, String(next.tokens[k]));
        });
      }
      if (next.safeArea && typeof next.safeArea === "object") {
        root.style.setProperty("--safe-top", (next.safeArea.top || 0) + "px");
        root.style.setProperty("--safe-right", (next.safeArea.right || 0) + "px");
        root.style.setProperty("--safe-bottom", (next.safeArea.bottom || 0) + "px");
        root.style.setProperty("--safe-left", (next.safeArea.left || 0) + "px");
      }
    }
    themeListeners.forEach(function(fn) {
      try { fn(currentTheme); } catch (_) {}
    });
  }

  function handleHostMessage(msg) {
    if (!msg || typeof msg !== "object" || msg.__helyx_surface !== 1 || msg.token !== TOKEN) return;
    if (msg.kind === "invoke_ok") {
      var p = pending.get(msg.id);
      if (p) { pending.delete(msg.id); p.resolve(msg.result); }
    } else if (msg.kind === "invoke_error") {
      var pe = pending.get(msg.id);
      if (pe) {
        pending.delete(msg.id);
        var err = new Error(String(msg.message || msg.code || "invoke failed"));
        err.code = String(msg.code || "failed");
        pe.reject(err);
      }
    } else if (msg.kind === "change" && typeof msg.topic === "string") {
      var set = topicListeners.get(msg.topic);
      if (set) {
        set.forEach(function(fn) { try { fn(msg.topic); } catch (_) {} });
      }
    } else if (msg.kind === "theme") {
      applyTheme(msg.theme);
    }
  }

  if (TRANSPORT === "postMessage") {
    window.addEventListener("message", function(ev) {
      if (ev.source !== window.parent) return;
      handleHostMessage(ev.data);
    });
  } else {
    Object.defineProperty(window, "__helyxSurfaceRecv", {
      value: handleHostMessage,
      enumerable: false,
      configurable: false,
      writable: false
    });
  }

  window.addEventListener("error", function(ev) {
    sendToHost({ kind: "error", message: String(ev && ev.message ? ev.message : "Surface error") });
  });
  window.addEventListener("unhandledrejection", function(ev) {
    var r = ev && ev.reason;
    sendToHost({ kind: "error", message: String(r && r.message ? r.message : r || "Unhandled rejection") });
  });

  var api = {
    get theme() { return currentTheme; },
    onTheme: function(cb) {
      if (typeof cb !== "function") return function(){};
      themeListeners.add(cb);
      return function() { themeListeners.delete(cb); };
    },
    invoke: function(op, params) {
      if (typeof op !== "string" || !op) {
        return Promise.reject(new Error("helyx.invoke requires a string op"));
      }
      var id = "s" + (nextId++);
      return new Promise(function(resolve, reject) {
        pending.set(id, { resolve: resolve, reject: reject });
        sendToHost({ kind: "invoke", id: id, op: op, params: params && typeof params === "object" ? params : {} });
      });
    },
    onChange: function(topic, cb) {
      if (typeof topic !== "string" || !topic || typeof cb !== "function") return function(){};
      var set = topicListeners.get(topic);
      if (!set) {
        set = new Set();
        topicListeners.set(topic, set);
        sendToHost({ kind: "subscribe", topic: topic });
      }
      set.add(cb);
      return function() {
        var cur = topicListeners.get(topic);
        if (!cur) return;
        cur.delete(cb);
        if (cur.size === 0) {
          topicListeners.delete(topic);
          sendToHost({ kind: "unsubscribe", topic: topic });
        }
      };
    },
    openChat: function(draft) {
      if (typeof draft === "string") {
        sendToHost({ kind: "open_chat", prompt: draft, newThread: false });
      } else if (draft && typeof draft === "object") {
        sendToHost({
          kind: "open_chat",
          prompt: typeof draft.prompt === "string" ? draft.prompt : undefined,
          newThread: draft.newThread === true
        });
      } else {
        sendToHost({ kind: "open_chat" });
      }
    },
    toast: function(message, tone) {
      if (typeof message !== "string" || !message) return;
      sendToHost({ kind: "toast", message: message, tone: typeof tone === "string" ? tone : undefined });
    }
  };

  Object.defineProperty(window, "helyx", {
    value: Object.freeze(api),
    enumerable: true,
    configurable: false,
    writable: false
  });

  if (SURFACE_CSS) {
    var styleEl = document.createElement("style");
    styleEl.textContent = SURFACE_CSS;
    document.head.appendChild(styleEl);
  }

  var blob = new Blob([SURFACE_JS], { type: "text/javascript" });
  var moduleUrl = URL.createObjectURL(blob);
  window.addEventListener("load", function() {
    URL.revokeObjectURL(moduleUrl);
  }, { once: true });
  // Parser-inserted module script so surface code runs before DOMContentLoaded.
  document.write('<script type="module" src="' + moduleUrl + '"><\\/script>');
})();`;
}

/**
 * Builds the isolated HTML document for a compiled Web Surface bundle.
 *
 * Surface JS and CSS are embedded strictly as JSON strings (`safeJsonEmbed`) and
 * mounted via `<style>.textContent` + a `blob:` ES module URL so arbitrary valid
 * JS/CSS (including `</script>`, `</style>`, `<!--`, and `/<!--/u` Unicode regexes)
 * executes byte-for-byte identically with zero tag-escaping corruption.
 */
export function buildWebSurfaceDocument({
  js,
  css,
  theme,
  channelToken,
  transport,
}: {
  js: string;
  css?: string;
  theme: WebSurfaceTheme;
  channelToken: string;
  transport: WebSurfaceTransport;
}): string {
  const cleanTheme = sanitizeTheme(theme);
  const vars = cssVarsFromTheme(cleanTheme);
  const bootstrap = buildBootstrapScript(channelToken, cleanTheme, transport, js, css ?? "");

  return [
    `<!doctype html><html data-theme="${cleanTheme.scheme}"><head><meta charset="utf-8">`,
    `<meta http-equiv="Content-Security-Policy" content="${WEB_SURFACE_CSP}">`,
    `<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">`,
    `<style>:root { ${vars} color-scheme: ${cleanTheme.scheme}; }`,
    `html, body, #root { margin: 0; padding: 0; width: 100%; height: 100%; box-sizing: border-box; background: var(--stage, transparent); color: var(--ink, inherit); font-family: var(--sans, system-ui, -apple-system, sans-serif); font-size: 14px; }</style>`,
    `</head><body><div id="root"></div>`,
    `<script>${bootstrap}</script>`,
    `</body></html>`,
  ].join("");
}
