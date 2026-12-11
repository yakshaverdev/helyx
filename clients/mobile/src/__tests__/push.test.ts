import { describe, expect, it, vi } from "vitest";
import {
  isPushToken,
  loadNotifications,
  onThreadTap,
  registrationPayload,
  requestPushToken,
  threadIdOf,
  threadUrlOf,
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
  it("accepts only Expo push tokens", () => {
    expect(isPushToken("ExponentPushToken[abc]")).toBe(true);
    expect(isPushToken("ExpoPushToken[a_b-C9]")).toBe(true);
    expect(isPushToken("ExpoPushToken[]")).toBe(false);
    expect(isPushToken("ExpoPushToken[a b]")).toBe(false);
    expect(isPushToken("https://hooks.example/x")).toBe(false);
    expect(isPushToken(42)).toBe(false);
  });

  it("formats the registration payload", () => {
    expect(registrationPayload(" phone-1 ", "ExpoPushToken[t]", "ios")).toEqual({ deviceId: "phone-1", token: "ExpoPushToken[t]", platform: "ios" });
    expect(registrationPayload("", "ExpoPushToken[t]", "ios")).toBeNull();
    expect(registrationPayload("p", "nope", "android")).toBeNull();
    expect(registrationPayload("p", "ExpoPushToken[t]", "windows")).toBeNull();
  });
});

describe("the token request", () => {
  it("asks, then answers the token", async () => {
    const mod = notifications();
    const ask = vi.spyOn(mod, "requestPermissionsAsync");
    expect(await requestPushToken(mod)).toEqual({ status: "granted", token: "ExponentPushToken[abc-123_x]" });
    expect(ask).toHaveBeenCalledOnce();
  });

  it("does not ask again when the permission is already there, and passes the project id", async () => {
    const getToken = vi.fn(async () => ({ data: "ExpoPushToken[p]" }));
    const mod = notifications({ getPermissionsAsync: async () => ({ granted: true }), getExpoPushTokenAsync: getToken });
    const ask = vi.spyOn(mod, "requestPermissionsAsync");
    expect(await requestPushToken(mod, { projectId: "proj" })).toEqual({ status: "granted", token: "ExpoPushToken[p]" });
    expect(ask).not.toHaveBeenCalled();
    expect(getToken).toHaveBeenCalledWith({ projectId: "proj" });
  });

  it("falls back when the person says no", async () => {
    const getToken = vi.fn(async () => ({ data: "ExpoPushToken[p]" }));
    const denied = notifications({ requestPermissionsAsync: async () => ({ granted: false, canAskAgain: true }), getExpoPushTokenAsync: getToken });
    expect(await requestPushToken(denied)).toEqual({ status: "denied", blocked: false });
    expect(getToken).not.toHaveBeenCalled();

    const blocked = notifications({ getPermissionsAsync: async () => ({ granted: false, canAskAgain: false }) });
    const ask = vi.spyOn(blocked, "requestPermissionsAsync");
    expect(await requestPushToken(blocked)).toEqual({ status: "denied", blocked: true });
    expect(ask).not.toHaveBeenCalled();
  });

  it("is unavailable with no native module, a throwing module, or a bad token", async () => {
    expect(await requestPushToken(null)).toEqual({ status: "unavailable" });
    const throws = notifications({ getExpoPushTokenAsync: async () => Promise.reject(new Error("no project id")) });
    expect(await requestPushToken(throws)).toEqual({ status: "unavailable" });
    expect(await requestPushToken(notifications({ getExpoPushTokenAsync: async () => ({ data: "garbage" }) }))).toEqual({ status: "unavailable" });
  });

  it("loads no module in a runtime without the native side", () => {
    expect(loadNotifications()).toBeNull();
  });
});

describe("the tap of an alert", () => {
  it("extracts the thread URL from the data", () => {
    expect(threadUrlOf(tap({ url: "helyx://thread/s%201", session_id: "s 1", kind: "ask" }))).toBe("helyx://thread/s%201");
    expect(threadUrlOf(tap({ session_id: "s 1" }))).toBe("helyx://thread/s%201");
    expect(threadUrlOf(tap({ url: "https://evil.example/thread/x" }))).toBeNull();
    expect(threadUrlOf(tap({}))).toBeNull();
    expect(threadUrlOf(tap(null))).toBeNull();
    expect(threadUrlOf(null)).toBeNull();
    expect(threadUrlOf({})).toBeNull();
  });

  it("decodes the session id of a thread URL", () => {
    expect(threadIdOf("helyx://thread/s%201")).toBe("s 1");
    expect(threadIdOf("helyx://thread/abc/extra")).toBeNull();
    expect(threadIdOf("helyx://pair?link=x")).toBeNull();
    expect(threadIdOf("helyx://thread/%E0%A4%A")).toBeNull();
  });

  it("opens the thread of each tap and of the launching alert, until it stops", async () => {
    const mod = notifications({ getLastNotificationResponseAsync: async () => tap({ url: "helyx://thread/first" }) });
    const open = vi.fn();
    const stop = onThreadTap(open, mod);
    await Promise.resolve();
    await Promise.resolve();
    mod.listeners[0](tap({ url: "helyx://thread/second" }));
    mod.listeners[0](tap({ other: true }));
    expect(open.mock.calls).toEqual([["helyx://thread/first"], ["helyx://thread/second"]]);
    stop();
    expect(mod.listeners).toHaveLength(0);
  });

  it("does nothing with no native module", () => {
    const open = vi.fn();
    onThreadTap(open, null)();
    expect(open).not.toHaveBeenCalled();
  });
});
