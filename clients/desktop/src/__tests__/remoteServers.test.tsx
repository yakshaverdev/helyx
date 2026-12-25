import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { createClientMemory, mapWireState, type WireBridgeViewInput } from "../lib/bridge";
import { createRecordsFeed } from "../../../shared/wire";
import { createMockBridge } from "../lib/mock";
import { parsePairLink, pairUrl } from "../lib/pairing";
import { PAIR_HINT, RemoteServers } from "../shell/RemoteServers";
import { state } from "./fixtures";

const PIN = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";

function link(fields: Record<string, unknown> = {}): string {
  const json = JSON.stringify({ a: "100.64.0.2:4443", t: "tok", p: PIN, k: "client", n: "macbook", ...fields });
  return "helyx-pair:1:" + btoa(json).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

describe("remote servers", () => {
  it("parses raw and URL pairing links and reports faults for invalid ones", () => {
    expect(parsePairLink(`  ${link()}\n`)).toEqual({ ok: true, link: link(), name: "macbook", address: "100.64.0.2:4443" });
    expect(parsePairLink(pairUrl(link()))).toEqual(parsePairLink(link()));
    expect(parsePairLink(`helyx://pair?v=1&link=${encodeURIComponent(link())}`)).toMatchObject({ ok: true, name: "macbook" });

    const faults: [string, string, string | RegExp][] = [
      ["missing url link", "helyx://pair?x=1", "the URL has no link"],
      ["bad percent encoding", "helyx://pair?link=%E0%A4%A", "the link is not valid"],
      ["too long", `helyx-pair:1:${"a".repeat(2040)}`, /over its size/],
      ["wrong version", "helyx-pair:2:abc", "the link does not start with helyx-pair:1:"],
      ["bad base64url", "helyx-pair:1:@@", "the link body is not base64url"],
      ["non-JSON body", "helyx-pair:1:bm90IGpzb24", "the link body is not JSON"],
      ["non-object JSON", "helyx-pair:1:bnVsbA", /missing a field/],
      ["wrong kind", link({ k: "hands" }), "the link is not for a client"],
      ["bad name", link({ n: "Mac Book" }), /link name/],
      ["short pin", link({ p: "short" }), /link pin/],
      ["missing port", link({ a: "100.64.0.2" }), /link port/],
      ["wrong field type", link({ t: 7 }), /missing a field/],
    ];
    for (const [label, input, want] of faults) {
      const parsed = parsePairLink(input);
      const err = parsed.ok ? null : parsed.error;
      if (want instanceof RegExp) expect(err, label).toMatch(want);
      else expect(err, label).toBe(want);
    }
  });

  it("maps snapshot server state for local (with log_path) and paired (without local log_path) servers", () => {
    const view = (
      activeServer: WireBridgeViewInput["host"]["activeServer"] = { kind: "local" },
      pairedServers: WireBridgeViewInput["host"]["pairedServers"] = [],
    ): WireBridgeViewInput => ({
      wire: {
        epoch: 1,
        status: { kind: "error", reason: "connection refused" },
        extensions: [],
        sessions: new Map(),
        records: createRecordsFeed(),
        recordsLive: false,
        outstanding: [],
      },
      host: { dataDir: "/tmp/helyx", initialCwd: null, activeServer, pairedServers },
      hasRecords: false,
      providers: [],
      live: [],
      saved: [],
      worktrees: [],
      followedId: null,
    });
    const local = mapWireState(view(), createClientMemory());
    expect(local.active_server).toEqual({ kind: "local" });
    expect(local.paired_servers).toEqual([]);
    expect(local.server).toMatchObject({ kind: "error", log_path: "/tmp/helyx/server.log" });

    const vps = { name: "vps", address: "100.64.0.2:4443" };
    const remote = mapWireState(view({ kind: "paired", ...vps }, [vps]), createClientMemory());
    expect(remote.active_server).toEqual({ kind: "paired", ...vps });
    expect(remote.paired_servers).toEqual([vps]);
    expect(remote.server).toMatchObject({ kind: "error", log_path: null });
  });

  it("mock bridge pairs, switches between local and paired, and removes paired servers", async () => {
    const bridge = createMockBridge();
    const seen: string[] = [];
    await bridge.onState((s) => seen.push(s.active_server.kind === "local" ? "local" : s.active_server.name));

    await expect(bridge.connectPair("helyx-pair:2:x")).rejects.toThrow("helyx-pair:1:");
    expect(await bridge.connectPair(pairUrl(link()))).toEqual({ name: "macbook", address: "100.64.0.2:4443" });
    await bridge.connectPair(link({ n: "vps", a: "vps.tail.net:4443" }));
    await expect(bridge.connectPair(link({ a: "10.0.0.9:4443" }))).rejects.toThrow(/paired with 100.64.0.2:4443/);
    let snap = await bridge.getSnapshot();
    expect(snap.active_server).toEqual({ kind: "paired", name: "vps", address: "vps.tail.net:4443" });
    expect(snap.paired_servers.map((s) => s.name)).toEqual(["macbook", "vps"]);

    await bridge.selectServer({ kind: "local" });
    expect((await bridge.getSnapshot()).active_server).toEqual({ kind: "local" });
    await bridge.selectServer({ kind: "paired", name: "macbook" });
    expect((await bridge.getSnapshot()).active_server).toMatchObject({ kind: "paired", name: "macbook" });
    await expect(bridge.selectServer({ kind: "paired", name: "gone" })).rejects.toThrow("no paired server is named gone");

    await bridge.removePairedServer("vps");
    expect((await bridge.getSnapshot()).active_server).toMatchObject({ name: "macbook" });
    await bridge.removePairedServer("macbook");
    snap = await bridge.getSnapshot();
    expect(snap.active_server).toEqual({ kind: "local" });
    expect(snap.paired_servers).toEqual([]);
    await expect(bridge.removePairedServer("macbook")).rejects.toThrow();
    expect(seen.filter((name, i) => name !== seen[i - 1])).toEqual(["local", "macbook", "vps", "local", "macbook", "local"]);
  });

  it("renders local active, paired server list, and unsaved pairing states", () => {
    const noop = async () => {};
    const bridge = { connectPair: async () => ({ name: "", address: "" }), selectServer: noop, removePairedServer: noop };
    const renderPanel = (partial?: Parameters<typeof state>[0]) => renderToStaticMarkup(<RemoteServers state={state(partial)} bridge={bridge} />);

    const localHtml = renderPanel();
    for (const part of ["Local server", "This computer.", "Connected", 'type="password"', "Pair and connect", "helyx pair --client macbook"]) {
      expect(localHtml, `local: ${part}`).toContain(part);
    }
    expect(PAIR_HINT).toMatch(/paste the link here\.$/);

    const servers = [{ name: "box", address: "box.tail.net:4443" }, { name: "vps", address: "100.64.0.2:4443" }];
    const pairedHtml = renderPanel({ active_server: { kind: "paired", ...servers[1] }, paired_servers: servers });
    expect(pairedHtml).toContain("box.tail.net:4443");
    expect(pairedHtml).toContain("100.64.0.2:4443");
    expect(pairedHtml.match(/>Connect</g)).toHaveLength(2);
    expect(pairedHtml.match(/>Remove</g)).toHaveLength(2);
    expect(pairedHtml.match(/data-active="true"/g)).toHaveLength(1);

    const unsavedHtml = renderPanel({ server: { kind: "starting" }, active_server: { kind: "paired", name: "macbook", address: "100.64.0.2:4443" } });
    for (const part of ["macbook", "Pairing", "Connecting"]) expect(unsavedHtml, `unsaved: ${part}`).toContain(part);
  });
});
