// Shared TypeScript contracts for isolated Cross-Platform Web Surfaces.

import type { UiTone } from "../ui/types";

export type WebSurfaceTransport = "postMessage" | "reactNativeWebView";

export interface WebSurfaceSafeArea {
  top: number;
  right: number;
  bottom: number;
  left: number;
}

export interface WebSurfaceTheme {
  scheme: "light" | "dark";
  tokens: Record<string, string>;
  safeArea: WebSurfaceSafeArea;
}

export interface WebSurfaceBridgeWindow {
  readonly theme: WebSurfaceTheme;
  onTheme(cb: (theme: WebSurfaceTheme) => void): () => void;
  invoke<T = unknown>(op: string, params?: Record<string, unknown>): Promise<T>;
  onChange(topic: string, cb: (topic: string) => void): () => void;
  openChat(draft?: string | { prompt?: string; newThread?: boolean }): void;
  toast(message: string, tone?: UiTone): void;
}

export interface WebSurfaceReply {
  version: number;
  screen: string;
  rev: string;
  unchanged: boolean;
  js?: string;
  css?: string;
  ops: string[];
  topics: string[];
  error?: string;
}

export type WebSurfaceClientMessage =
  | {
      __helyx_surface: 1;
      token: string;
      kind: "invoke";
      id: string;
      op: string;
      params?: Record<string, unknown>;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "subscribe";
      topic: string;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "unsubscribe";
      topic: string;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "open_chat";
      prompt?: string;
      newThread?: boolean;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "toast";
      message: string;
      tone?: UiTone;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "error";
      message: string;
    };

export type WebSurfaceHostMessage =
  | {
      __helyx_surface: 1;
      token: string;
      kind: "invoke_ok";
      id: string;
      result: unknown;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "invoke_error";
      id: string;
      code: string;
      message: string;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "change";
      topic: string;
    }
  | {
      __helyx_surface: 1;
      token: string;
      kind: "theme";
      theme: WebSurfaceTheme;
    };

export interface WebSurfaceHostOptions {
  screenId: string;
  serverIdentity: string;
  epoch: number | string | null;
  rev: string;
  channelToken: string;
  allowedOps: readonly string[];
  allowedTopics: readonly string[];
  maxInFlight?: number;
  invoke: (op: string, params?: Record<string, unknown>, opts?: { timeoutMs?: number }) => Promise<unknown>;
  subscribeChanges: (topics: readonly string[], fn: (changed: readonly string[]) => void) => () => void;
  onOpenChat: (opts: { prompt?: string; newThread?: boolean }) => void;
  onToast: (message: string, tone?: UiTone) => void;
  onSurfaceError?: (message: string) => void;
  postToSurface: (msg: WebSurfaceHostMessage) => void;
}

export interface WebSurfaceHostController {
  readonly serverIdentity: string;
  readonly epoch: number | string | null;
  readonly rev: string;
  readonly channelToken: string;
  handleMessage: (raw: unknown) => void;
  updateTheme: (theme: WebSurfaceTheme) => void;
  inFlightCount: () => number;
  isDisposed: () => boolean;
  dispose: () => void;
}
