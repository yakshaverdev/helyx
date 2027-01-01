// The push alerts of the server (`Helyx.Push`): the permission, the Expo push
// token, the registration payload, and the tap that opens a thread. The
// native module loads lazily, so Expo Go without it, the web, and Vitest
// get a clean "unavailable" in place of a crash.

/** The part of `expo-notifications` that this file uses. */
export interface NotificationsModule {
  getPermissionsAsync(): Promise<{ granted: boolean; canAskAgain?: boolean }>;
  requestPermissionsAsync(): Promise<{ granted: boolean; canAskAgain?: boolean }>;
  getExpoPushTokenAsync(options?: { projectId?: string }): Promise<{ data: string }>;
  addNotificationResponseReceivedListener(listener: (response: unknown) => void): { remove(): void };
  getLastNotificationResponseAsync?(): Promise<unknown | null>;
  clearLastNotificationResponseAsync?(): Promise<void>;
}

export type PushPlatform = "ios" | "android" | "web";

export interface PushRegistration {
  deviceId: string;
  token: string;
  platform: PushPlatform;
}

export type PushTokenResult =
  | { status: "granted"; token: string }
  /** The person said no. `blocked` means only the Settings app can change it. */
  | { status: "denied"; blocked: boolean }
  /** No native module, or no token from it (a simulator, Expo Go). */
  | { status: "unavailable" };

const TOKEN = /^Expo(nent)?PushToken\[[A-Za-z0-9_-]{1,256}\]$/;

/** The native module, or null when this build or runtime has none. */
export function loadNotifications(): NotificationsModule | null {
  try {
    const mod = require("expo-notifications") as Partial<NotificationsModule> | undefined;
    return mod && typeof mod.getExpoPushTokenAsync === "function" ? (mod as NotificationsModule) : null;
  } catch {
    return null;
  }
}

/** True for a token that `Helyx.Push` accepts. */
export function isPushToken(token: unknown): token is string {
  return typeof token === "string" && TOKEN.test(token);
}

/** The body of a registration, or null when a field is not valid. */
export function registrationPayload(deviceId: string, token: string, platform: string): PushRegistration | null {
  const id = deviceId.trim();
  if (!id || id.length > 128 || !isPushToken(token)) return null;
  if (platform !== "ios" && platform !== "android" && platform !== "web") return null;
  return { deviceId: id, token, platform };
}

/**
 * Asks for the permission (only when the system can still ask) and gets the
 * Expo push token. It never throws.
 */
export async function requestPushToken(
  mod: NotificationsModule | null = loadNotifications(),
  options: { projectId?: string } = {},
): Promise<PushTokenResult> {
  if (!mod) return { status: "unavailable" };
  try {
    let permission = await mod.getPermissionsAsync();
    if (!permission.granted && permission.canAskAgain !== false) permission = await mod.requestPermissionsAsync();
    if (!permission.granted) return { status: "denied", blocked: permission.canAskAgain === false };
    const { data } = await mod.getExpoPushTokenAsync(options.projectId ? { projectId: options.projectId } : undefined);
    return isPushToken(data) ? { status: "granted", token: data } : { status: "unavailable" };
  } catch {
    return { status: "unavailable" };
  }
}

/** The session id of a `helyx://thread/<id>[?server=...]` URL. */
export function threadIdOf(url: string): string | null {
  const match = /^helyx:\/\/thread\/([^/?#]+)(?:\?[^#]*)?$/.exec(url);
  if (!match) return null;
  try {
    return decodeURIComponent(match[1]);
  } catch {
    return null;
  }
}

export interface ThreadTapTarget {
  id: string;
  server?: string;
}

/** Extracts thread id and optional server identifier from a notification response. */
export function threadTapTargetOf(response: unknown): ThreadTapTarget | null {
  const data = (response as { notification?: { request?: { content?: { data?: unknown } } } } | null)?.notification?.request?.content?.data;
  if (!data || typeof data !== "object") return null;
  const { url, session_id: sessionId, server } = data as { url?: unknown; session_id?: unknown; server?: unknown };
  const id =
    typeof url === "string"
      ? threadIdOf(url)
      : typeof sessionId === "string" && sessionId
        ? sessionId
        : null;
  if (!id) return null;
  let serverScope = typeof server === "string" && server.trim() ? server.trim() : undefined;
  if (!serverScope && typeof url === "string") {
    const qIndex = url.indexOf("?");
    if (qIndex >= 0) {
      for (const part of url.slice(qIndex + 1).split("&")) {
        const eq = part.indexOf("=");
        if (eq > 0 && part.slice(0, eq) === "server") {
          try {
            const val = decodeURIComponent(part.slice(eq + 1).replace(/\+/g, " ")).trim();
            if (val) serverScope = val;
          } catch {
            // ignore malformed server param
          }
        }
      }
    }
  }
  return serverScope ? { id, server: serverScope } : { id };
}

/**
 * The `helyx://thread/<id>[?server=<name>]` URL of a tapped alert: its
 * `data.url`, or one made from its `data.session_id`, carrying `data.server`
 * when present. Null for any other alert.
 */
export function threadUrlOf(response: unknown): string | null {
  const data = (response as { notification?: { request?: { content?: { data?: unknown } } } } | null)?.notification?.request?.content?.data;
  if (!data || typeof data !== "object") return null;
  const { url, session_id: sessionId, server } = data as { url?: unknown; session_id?: unknown; server?: unknown };
  let out: string | null = null;
  if (typeof url === "string" && threadIdOf(url) !== null) {
    out = url;
  } else if (typeof sessionId === "string" && sessionId) {
    out = `helyx://thread/${encodeURIComponent(sessionId)}`;
  }
  if (!out) return null;
  const serverScope = typeof server === "string" ? server.trim() : "";
  if (serverScope && !/[?&]server=/.test(out)) {
    const sep = out.includes("?") ? "&" : "?";
    out = `${out}${sep}server=${encodeURIComponent(serverScope)}`;
  }
  return out;
}

const handledResponses = new WeakSet<object>();
const handledIds = new Set<string>();

function responseKey(response: unknown): string | null {
  const req = (response as { notification?: { request?: { identifier?: unknown } }; actionIdentifier?: unknown } | null);
  const id = req?.notification?.request?.identifier;
  if (typeof id === "string" && id.length > 0) {
    const act = typeof req?.actionIdentifier === "string" ? req.actionIdentifier : "";
    return `${id}:${act}`;
  }
  return null;
}

/**
 * Calls `open` with the thread URL of each tapped alert, and of the alert
 * that launched the app (each response consumed once and cleared so reconnects
 * never replay old taps).
 */
export function onThreadTap(
  open: (url: string) => void,
  mod: NotificationsModule | null = loadNotifications(),
): () => void {
  if (!mod) return () => {};
  const take = (response: unknown) => {
    if (!response || typeof response !== "object") return;
    const key = responseKey(response);
    if (handledResponses.has(response) || (key !== null && handledIds.has(key))) return;
    const url = threadUrlOf(response);
    if (!url) return;
    handledResponses.add(response);
    if (key !== null) {
      handledIds.add(key);
      if (handledIds.size > 64) {
        const oldest = handledIds.values().next().value;
        if (oldest !== undefined) handledIds.delete(oldest);
      }
    }
    void mod.clearLastNotificationResponseAsync?.().catch(() => {});
    open(url);
  };
  const subscription = mod.addNotificationResponseReceivedListener(take);
  void mod.getLastNotificationResponseAsync?.().then(take, () => {});
  return () => subscription.remove();
}
