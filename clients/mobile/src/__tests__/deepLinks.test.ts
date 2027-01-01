import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  createDeepLinkCoordinator,
  findServerByDeepLink,
  parseDeepLink,
  serverShortcutUrl,
  type DeepLinkUiHost,
} from "../lib/deepLinks";
import type { KeyValue } from "../lib/secureStorage";
import { Store, sanitizeLabel, serverKeyOf, type ServerConfig } from "../lib/store";
import { createFakeMobileBridge } from "./fakeTransport";

const SERVERS: ServerConfig[] = [
  { kind: "paired", name: "iphone", pin: "PIN_FIELDNOTES", label: "Fieldnotes", routes: [{ host: "192.168.1.10", port: 7878 }], pairedAt: 1 },
  { kind: "paired", name: "studio", pin: "PIN_STUDIO", routes: [{ host: "100.64.0.2", port: 7878 }], pairedAt: 2 },
  { kind: "local", name: "127.0.0.1", routes: [{ host: "127.0.0.1", port: 7878 }], token: "tok" },
];

function memory(seed: { [k: string]: string } = {}): KeyValue {
  const data = new Map(Object.entries(seed));
  return { get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
}

beforeEach(() => vi.useFakeTimers());
afterEach(() => vi.useRealTimers());

describe("deepLinks", () => {
  it("parses pair, thread (with optional server scope), and server deep links and rejects malformed inputs", () => {
    expect(parseDeepLink("helyx://pair?link=abc")).toEqual({ kind: "pair", url: "helyx://pair?link=abc" });
    expect(parseDeepLink("helyx://thread/s-123")).toEqual({ kind: "thread", id: "s-123" });
    expect(parseDeepLink("helyx://thread/s-123?server=Fieldnotes")).toEqual({
      kind: "thread",
      id: "s-123",
      server: "Fieldnotes",
    });
    expect(parseDeepLink("helyx://server/Fieldnotes")).toEqual({ kind: "server", name: "Fieldnotes" });
    expect(parseDeepLink("helyx://server/My%20App/?screen=notes_list")).toEqual({
      kind: "server",
      name: "My App",
      screen: "notes_list",
    });
    // Invalid screen param is ignored while preserving server navigation.
    expect(parseDeepLink("helyx://server/studio?screen=../bad")).toEqual({
      kind: "server",
      name: "studio",
    });

    for (const bad of [
      "",
      "https://example.com",
      "helyx://server/",
      "helyx://server/%E0%A4%A",
      "helyx://server/bad%00name",
      "helyx://thread/%0A",
      `helyx://server/${"a".repeat(300)}`,
    ]) {
      expect(parseDeepLink(bad), bad).toBeNull();
    }
  });

  it("resolves servers by label, peer name, pin, or serverKey and builds safe Unicode Shortcut URLs", () => {
    expect(findServerByDeepLink(SERVERS, "Fieldnotes")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "fieldnotes")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "iphone")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "PIN_FIELDNOTES")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "STUDIO")?.name).toBe("studio");
    expect(findServerByDeepLink(SERVERS, "local:127.0.0.1:7878")?.kind).toBe("local");
    expect(findServerByDeepLink(SERVERS, "missing")).toBeNull();

    // Unlabeled pin-keyed servers use stable serverKey so auto-labeling later never breaks copied Shortcuts.
    expect(serverShortcutUrl(SERVERS[0], SERVERS)).toBe("helyx://server/Fieldnotes");
    expect(serverShortcutUrl(SERVERS[1], SERVERS)).toBe(
      `helyx://server/${encodeURIComponent(serverKeyOf(SERVERS[1]))}`,
    );

    // Exact match takes priority over case-insensitive match when both exist; duplicate labels disambiguate with serverKey.
    const mixed: ServerConfig[] = [
      { kind: "paired", name: "iphone", pin: "PIN_A", label: "notes", routes: [{ host: "10.0.0.1", port: 7878 }], pairedAt: 1 },
      { kind: "paired", name: "iphone", pin: "PIN_B", label: "Notes", routes: [{ host: "10.0.0.2", port: 7878 }], pairedAt: 2 },
    ];
    expect(findServerByDeepLink(mixed, "Notes")).toEqual(mixed[1]);
    expect(serverShortcutUrl(mixed[1], mixed)).toBe(`helyx://server/${encodeURIComponent(serverKeyOf(mixed[1]))}`);

    // Authenticated server identity (pin / serverKey) ALWAYS beats a display label that impersonates another server's pin,
    // and serverShortcutUrl falls back to canonical serverKey when display name would resolve to a different server.
    const spoofed: ServerConfig[] = [
      { kind: "paired", name: "iphone", pin: "PIN_EVIL", label: "PIN_REAL", routes: [{ host: "10.0.0.9", port: 7878 }], pairedAt: 1 },
      { kind: "paired", name: "iphone", pin: "PIN_REAL", label: "Real", routes: [{ host: "10.0.0.1", port: 7878 }], pairedAt: 2 },
    ];
    expect(findServerByDeepLink(spoofed, "PIN_REAL")).toEqual(spoofed[1]);
    expect(serverShortcutUrl(spoofed[0], spoofed)).toBe(
      `helyx://server/${encodeURIComponent(serverKeyOf(spoofed[0]))}`,
    );

    // 63 ASCII chars + emoji (surrogate pair) truncates by code points without splitting surrogates,
    // and pre-existing lone surrogates never throw URIError.
    const emojiLabel = `${"a".repeat(63)}📱`;
    expect(sanitizeLabel(emojiLabel)).toBe(emojiLabel);
    const brokenSurrogate: ServerConfig = {
      kind: "paired",
      name: "studio",
      label: `${"a".repeat(63)}\uD83D`,
      routes: [{ host: "10.0.0.1", port: 7878 }],
      pairedAt: 1,
    };
    expect(() => serverShortcutUrl(brokenSurrogate, [brokenSurrogate])).not.toThrow();
    expect(serverShortcutUrl(brokenSurrogate, [brokenSurrogate])).toBe(`helyx://server/${"a".repeat(63)}`);
  });

  it("coordinates warm links, repeated taps during switches, cold-start reuse, and unscoped multi-server push alerts", async () => {
    const alpha: ServerConfig = {
      kind: "paired",
      name: "iphone",
      pin: "PIN_ALPHA",
      label: "Alpha",
      routes: [{ host: "10.0.0.1", port: 7878 }],
      pairedAt: 1,
      routesPersisted: true,
    };
    const beta: ServerConfig = {
      kind: "paired",
      name: "iphone",
      pin: "PIN_BETA",
      label: "Beta",
      routes: [{ host: "10.0.0.2", port: 7878 }],
      pairedAt: 2,
      routesPersisted: true,
    };
    const seeded = JSON.stringify({ version: 1, activeKey: serverKeyOf(alpha), servers: [alpha, beta] });

    // 1. Cold launch `helyx://server/Beta?screen=detail` reuses boot()'s single connection and opens `detail` once.
    const coldBridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    const coldConnect = vi.spyOn(coldBridge, "connectPaired");
    const coldStore = new Store({ bridge: coldBridge, storage: memory({ "helyx.servers": seeded }) });
    const openedScreens: string[] = [];
    const openedThreads: string[] = [];
    const navThreads: string[] = [];
    coldStore.setShellNav({
      openScreen: (id) => openedScreens.push(id),
      openChat: () => {},
      openThread: (id) => openedThreads.push(id),
    });
    const alerts: Array<[string, string]> = [];
    const unscopedPrompts: Array<{ activeDisplayName: string; onSwitchApp: () => void; onOpenHere: () => void }> = [];
    const ui: DeepLinkUiHost = {
      alert: (t, m) => alerts.push([t, m]),
      confirmPair: () => {},
      confirmUnscopedThread: (p) => unscopedPrompts.push(p),
    };
    const coord = createDeepLinkCoordinator(coldStore, ui);
    let pendingNotifies = 0;
    const consumeAll = (isThreads = false) =>
      coord.consumePending({
        showLauncher: coldStore.getState().launcherOpen,
        isThreads,
        hasScreen: (id) => id === "detail" || id === "reports",
        isThreadsNavReady: () => true,
        navigateThread: (id) => navThreads.push(id),
      });
    coord.subscribe(() => {
      pendingNotifies += 1;
      consumeAll(false);
    });

    // Queue initial URL while booting, then boot with initialServerQuery.
    coord.handleUrl("helyx://server/Beta?screen=detail", { fromInitialLaunch: true });
    const booting = coldStore.boot({ skipLauncher: true, initialServerQuery: "Beta" });
    await vi.advanceTimersByTimeAsync(200);
    await booting;
    coord.flushQueued();
    consumeAll(false);
    expect(coldConnect).toHaveBeenCalledTimes(1);
    expect(openedScreens).toEqual(["detail"]);

    // 2. Warm `helyx://server/Beta?screen=reports` while Beta is already active fires subscriber and opens immediately.
    const notifiesBefore = pendingNotifies;
    coord.handleUrl("helyx://server/Beta?screen=reports");
    expect(pendingNotifies).toBeGreaterThan(notifiesBefore);
    expect(openedScreens).toEqual(["detail", "reports"]);

    // 3. Warm scoped `helyx://thread/s-hero?server=Beta` on active Beta opens Canvas chat thread immediately.
    coord.handleUrl("helyx://thread/s-hero?server=Beta");
    expect(openedThreads).toEqual(["s-hero"]);

    // 4. Unscoped `helyx://thread/alpha-session` with 2+ servers does NOT follow on Beta; requires confirmation.
    const followSpy = vi.spyOn(coldBridge, "follow");
    coord.handleUrl("helyx://thread/alpha-session");
    expect(followSpy).not.toHaveBeenCalled();
    expect(unscopedPrompts).toHaveLength(1);
    expect(unscopedPrompts[0].activeDisplayName).toBe("Beta");
    unscopedPrompts[0].onOpenHere();
    expect(openedThreads).toEqual(["s-hero", "alpha-session"]);

    // 5. Repeated link during a switch: superseded first selectServer returns false,
    //    but MUST NOT clear the newer token's pending screen.
    let releaseFirst!: () => void;
    let firstStarted!: () => void;
    const firstEntered = new Promise<void>((r) => { firstStarted = r; });
    coldConnect.mockImplementationOnce(
      () =>
        new Promise<void>((r) => {
          firstStarted();
          releaseFirst = r;
        }),
    );
    coord.handleUrl("helyx://server/Alpha?screen=reports");
    await firstEntered;
    coord.handleUrl("helyx://server/Alpha?screen=reports");
    releaseFirst();
    await vi.advanceTimersByTimeAsync(200);
    consumeAll(false);
    expect(coldStore.getState().server ? serverKeyOf(coldStore.getState().server!) : null).toBe(serverKeyOf(alpha));
    expect(openedScreens).toEqual(["detail", "reports", "reports"]);

    // 6. Warm link to a DISCONNECTED active server defers pendingNav until selectServer completes
    //    so the outgoing canvas never consumes the screen before remounting.
    const disconnBridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    let emitDisconn!: (s: ReturnType<Store["getState"]>["snapshot"]) => void;
    const origDisconnListen = disconnBridge.addSnapshotListener.bind(disconnBridge);
    const wrappedDisconn = Object.create(disconnBridge) as typeof disconnBridge;
    wrappedDisconn.addSnapshotListener = (l) => {
      emitDisconn = l;
      return origDisconnListen(l);
    };
    const disconnStore = new Store({
      bridge: wrappedDisconn,
      storage: memory({ "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(alpha), servers: [alpha] }) }),
    });
    const dBoot = disconnStore.boot();
    await vi.advanceTimersByTimeAsync(200);
    await dBoot;
    let canvasGen = disconnStore.getState().serverGen;
    const openedOnGen: Array<{ gen: number; screen: string }> = [];
    disconnStore.setShellNav({
      openScreen: (id) => openedOnGen.push({ gen: canvasGen, screen: id }),
      openChat: () => {},
    });
    disconnStore.subscribe(() => {
      canvasGen = disconnStore.getState().serverGen;
    });
    const dCoord = createDeepLinkCoordinator(disconnStore, ui);
    dCoord.subscribe(() => {
      dCoord.consumePending({
        showLauncher: false,
        isThreads: false,
        hasScreen: (id) => id === "reports",
        isThreadsNavReady: () => true,
        navigateThread: () => {},
      });
    });
    // Mark active server disconnected, then send a warm link to it.
    emitDisconn({ ...disconnStore.getState().snapshot, connected: false, line: "reconnecting" });
    const genBeforeTap = disconnStore.getState().serverGen;
    dCoord.handleUrl("helyx://server/Alpha?screen=reports");
    // Must NOT have been consumed on the old generation before selectServer finished!
    expect(openedOnGen).toEqual([]);
    await vi.advanceTimersByTimeAsync(200);
    expect(openedOnGen).toEqual([{ gen: genBeforeTap + 1, screen: "reports" }]);

    // 7. Upgraded legacy paired entry (no pin in storage) migrates its native pin on boot
    //    so scoped push alerts (`?server=<pin>`) match cleanly instead of "Server not found".
    const legacyBridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    const legacyConnectSpy = vi.spyOn(legacyBridge, "connectPaired");
    const legacyStore = new Store({
      bridge: legacyBridge,
      storage: memory({
        "helyx.server": JSON.stringify({
          kind: "paired",
          name: "studio",
          routes: [{ host: "192.168.1.20", port: 7878 }],
          pairedAt: 1,
        }),
      }),
    });
    const lBoot = legacyStore.boot();
    await vi.advanceTimersByTimeAsync(200);
    await lBoot;
    expect(legacyConnectSpy).toHaveBeenCalledWith("studio", []);
    const legacyCoord = createDeepLinkCoordinator(legacyStore, ui);
    legacyCoord.subscribe(() => {
      legacyCoord.consumePending({
        showLauncher: false,
        isThreads: true,
        hasScreen: () => false,
        isThreadsNavReady: () => true,
        navigateThread: (id) => navThreads.push(id),
      });
    });
    legacyCoord.handleUrl(`helyx://thread/s-hero?server=${"A".repeat(43)}`);
    expect(navThreads).toEqual(["s-hero"]);

    // 8. Single-server warm unscoped `helyx://thread/s-hero` in Threads workspace opens and navigates immediately.
    const singleBridge = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    const singleStore = new Store({
      bridge: singleBridge,
      storage: memory({ "helyx.servers": JSON.stringify({ version: 1, activeKey: serverKeyOf(alpha), servers: [alpha] }) }),
    });
    const singleBoot = singleStore.boot();
    await vi.advanceTimersByTimeAsync(200);
    await singleBoot;
    const singleCoord = createDeepLinkCoordinator(singleStore, ui);
    singleCoord.subscribe(() => {
      singleCoord.consumePending({
        showLauncher: false,
        isThreads: true,
        hasScreen: () => false,
        isThreadsNavReady: () => true,
        navigateThread: (id) => navThreads.push(id),
      });
    });
    singleCoord.handleUrl("helyx://thread/s-hero");
    expect(navThreads).toEqual(["s-hero", "s-hero"]);
    expect(alerts).toEqual([]);
  });
});
