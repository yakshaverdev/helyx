import { describe, expect, it } from "vitest";
import { findServerByDeepLink, parseDeepLink, serverShortcutUrl } from "../lib/deepLinks";
import { serverKeyOf, type ServerConfig } from "../lib/store";

const SERVERS: ServerConfig[] = [
  { kind: "paired", name: "iphone", pin: "PIN_FIELDNOTES", label: "Fieldnotes", routes: [{ host: "192.168.1.10", port: 7878 }], pairedAt: 1 },
  { kind: "paired", name: "studio", pin: "PIN_STUDIO", routes: [{ host: "100.64.0.2", port: 7878 }], pairedAt: 2 },
  { kind: "local", name: "127.0.0.1", routes: [{ host: "127.0.0.1", port: 7878 }], token: "tok" },
];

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

  it("resolves servers by label, peer name, pin, or disambiguating serverKey", () => {
    expect(findServerByDeepLink(SERVERS, "Fieldnotes")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "fieldnotes")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "iphone")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "PIN_FIELDNOTES")?.label).toBe("Fieldnotes");
    expect(findServerByDeepLink(SERVERS, "STUDIO")?.name).toBe("studio");
    expect(findServerByDeepLink(SERVERS, "local:127.0.0.1:7878")?.kind).toBe("local");
    expect(findServerByDeepLink(SERVERS, "missing")).toBeNull();

    // Exact match takes priority over case-insensitive match when both exist; duplicate labels disambiguate with serverKey.
    const mixed: ServerConfig[] = [
      { kind: "paired", name: "iphone", pin: "PIN_A", label: "notes", routes: [{ host: "10.0.0.1", port: 7878 }], pairedAt: 1 },
      { kind: "paired", name: "iphone", pin: "PIN_B", label: "Notes", routes: [{ host: "10.0.0.2", port: 7878 }], pairedAt: 2 },
    ];
    expect(findServerByDeepLink(mixed, "Notes")).toEqual(mixed[1]);
    expect(serverShortcutUrl(SERVERS[0], SERVERS)).toBe("helyx://server/Fieldnotes");
    expect(serverShortcutUrl(mixed[1], mixed)).toBe(`helyx://server/${encodeURIComponent(serverKeyOf(mixed[1]))}`);
  });
});
