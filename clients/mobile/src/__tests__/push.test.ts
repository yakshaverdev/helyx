import { describe, expect, it, vi } from "vitest";
import {
  isPushToken, loadNotifications, onThreadTap, registrationPayload, requestPushToken, threadIdOf, threadUrlOf,
  type NotificationsModule,
} from "../lib/push";

function notifications(over: Partial<NotificationsModule> = {}): NotificationsModule & { listeners: ((r: unknown) => void)[] } {
  const listeners: ((r: unknown) => void)[] = [];
  return {
    listeners,
    getPermissionsAsync: async () => ({ granted: false, canAskAgain: true }),
    requestPermissionsAsync: async () => ({ granted: true }),
    getExpoPushTokenAsync: async () => ({ data: "ExponentPushToken[abc-123_x]" }),
    addNotificationResponseReceivedListener: (listener) => (listeners.push(listener), { remove: () => void listeners.splice(listeners.indexOf(listener), 1) }),
    getLastNotificationResponseAsync: async () => null,
    ...over,
  };
}

const tap = (data: unknown) => ({ notification: { request: { content: { data } } } });

describe("tokens and payloads", () => {
  it("validates Expo push tokens and formats registration payloads", () => {
    expect(isPushToken("ExponentPushToken[abc]")).toBe(true);
    expect(isPushToken("ExpoPushToken[a_b-C9]")).toBe(true);
    expect(isPushToken(`ExpoPushToken[${"a".repeat(256)}]`)).toBe(true);
    expect(isPushToken(`ExpoPushToken[${"a".repeat(257)}]`)).toBe(false);
    expect(isPushToken("ExpoPushToken[]")).toBe(false);
    expect(isPushToken("ExpoPushToken[a b]")).toBe(false);
    expect(isPushToken("https://hooks.example/x")).toBe(false);
    expect(isPushToken(42)).toBe(false);

    expect(registrationPayload(" phone-1 ", "ExpoPushToken[t]", "ios")).toEqual({ deviceId: "phone-1", token: "ExpoPushToken[t]", platform: "ios" });
    expect(registrationPayload("x".repeat(128), "ExpoPushToken[t]", "ios")?.deviceId).toHaveLength(128);
    expect(registrationPayload("x".repeat(129), "ExpoPushToken[t]", "ios")).toBeNull();
    expect(registrationPayload("", "ExpoPushToken[t]", "ios")).toBeNull();
    expect(registrationPayload("p", "nope", "android")).toBeNull();
    expect(registrationPayload("p", "ExpoPushToken[t]", "windows")).toBeNull();
  });
});

describe("the token request", () => {
  it("requests permission only when needed and returns the Expo token", async () => {
    const fresh = notifications();
    const askFresh = vi.spyOn(fresh, "requestPermissionsAsync");
    expect(await requestPushToken(fresh)).toEqual({ status: "granted", token: "ExponentPushToken[abc-123_x]" });
    expect(askFresh).toHaveBeenCalledOnce();

    const getToken = vi.fn(async () => ({ data: "ExpoPushToken[p]" }));
    const granted = notifications({ getPermissionsAsync: async () => ({ granted: true }), getExpoPushTokenAsync: getToken });
    const askGranted = vi.spyOn(granted, "requestPermissionsAsync");
    expect(await requestPushToken(granted, { projectId: "proj" })).toEqual({ status: "granted", token: "ExpoPushToken[p]" });
    expect(askGranted).not.toHaveBeenCalled();
    expect(getToken).toHaveBeenCalledWith({ projectId: "proj" });
  });

  it("handles denied, blocked, unavailable, and missing native module states", async () => {
    const getToken = vi.fn(async () => ({ data: "ExpoPushToken[p]" }));
    const denied = notifications({ requestPermissionsAsync: async () => ({ granted: false, canAskAgain: true }), getExpoPushTokenAsync: getToken });
    expect(await requestPushToken(denied)).toEqual({ status: "denied", blocked: false });
    expect(getToken).not.toHaveBeenCalled();

    const blocked = notifications({ getPermissionsAsync: async () => ({ granted: false, canAskAgain: false }) });
    const askBlocked = vi.spyOn(blocked, "requestPermissionsAsync");
    expect(await requestPushToken(blocked)).toEqual({ status: "denied", blocked: true });
    expect(askBlocked).not.toHaveBeenCalled();

    const throwing = notifications({ getExpoPushTokenAsync: () => Promise.reject(new Error("no project id")) });
    const badToken = notifications({ getExpoPushTokenAsync: async () => ({ data: "garbage" }) });
    expect(await requestPushToken(null)).toEqual({ status: "unavailable" });
    expect(await requestPushToken(throwing)).toEqual({ status: "unavailable" });
    expect(await requestPushToken(badToken)).toEqual({ status: "unavailable" });
    expect(loadNotifications()).toBeNull();
  });
});

describe("the tap of an alert", () => {
  it("extracts thread URLs (with optional server scope) and decodes session IDs from alert payloads", () => {
    expect(threadUrlOf(tap({ url: "helyx://thread/s%201", session_id: "s 1", kind: "ask" }))).toBe("helyx://thread/s%201");
    expect(threadUrlOf(tap({ session_id: "s 1" }))).toBe("helyx://thread/s%201");
    expect(threadUrlOf(tap({ session_id: "s 1", server: "Fieldnotes" }))).toBe("helyx://thread/s%201?server=Fieldnotes");
    expect(threadUrlOf(tap({ url: "helyx://thread/s-1", server: "My App" }))).toBe("helyx://thread/s-1?server=My%20App");
    expect(threadUrlOf(tap({ url: "helyx://thread/s-1?server=Pinned", server: "Ignored" }))).toBe("helyx://thread/s-1?server=Pinned");
    expect(threadUrlOf(tap({ url: "https://evil.example/thread/x" }))).toBeNull();
    expect(threadUrlOf(tap({}))).toBeNull();
    expect(threadUrlOf(tap(null))).toBeNull();
    expect(threadUrlOf(null)).toBeNull();
    expect(threadUrlOf({})).toBeNull();

    expect(threadIdOf("helyx://thread/s%201")).toBe("s 1");
    expect(threadIdOf("helyx://thread/s-1?server=Fieldnotes")).toBe("s-1");
    expect(threadIdOf("helyx://thread/abc/extra")).toBeNull();
    expect(threadIdOf("helyx://pair?link=x")).toBeNull();
    expect(threadIdOf("helyx://thread/%E0%A4%A")).toBeNull();
  });

  it("opens launching and tapped alerts once, clears last response so resubscribes never replay, and no-ops without a native module", async () => {
    const launchResponse = {
      notification: { request: { identifier: "notif-1", content: { data: { url: "helyx://thread/first" } } } },
    };
    const clearLast = vi.fn(async () => {});
    const mod = notifications({
      getLastNotificationResponseAsync: async () => launchResponse,
      clearLastNotificationResponseAsync: clearLast,
    });
    const open = vi.fn();
    const stop = onThreadTap(open, mod);
    await Promise.resolve();
    await Promise.resolve();
    mod.listeners[0](tap({ url: "helyx://thread/second" }));
    mod.listeners[0](tap({ other: true }));
    expect(open.mock.calls).toEqual([["helyx://thread/first"], ["helyx://thread/second"]]);
    expect(clearLast).toHaveBeenCalledTimes(2);
    stop();
    expect(mod.listeners).toHaveLength(0);

    // Re-subscribing after reconnect must never replay the already-consumed launching response (even as a fresh clone).
    const openAgain = vi.fn();
    const stop2 = onThreadTap(openAgain, {
      ...mod,
      getLastNotificationResponseAsync: async () => ({
        notification: { request: { identifier: "notif-1", content: { data: { url: "helyx://thread/first" } } } },
      }),
    });
    await Promise.resolve();
    await Promise.resolve();
    expect(openAgain).not.toHaveBeenCalled();
    stop2();

    const noop = vi.fn();
    onThreadTap(noop, null)();
    expect(noop).not.toHaveBeenCalled();
  });
});
