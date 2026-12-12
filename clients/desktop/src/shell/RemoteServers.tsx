// The servers panel of Settings → Server → Connection: the local server and
// each paired remote server, with one active, and the field that pairs this
// computer with a remote server from its link.

import { useState } from "react";
import type { Bridge } from "../lib/bridge";
import { parsePairLink } from "../lib/pairing";
import type { DesktopState, PairedServer, ServerTarget } from "../lib/types";

/** The command that makes a link on the remote server. */
export const PAIR_HINT = "Run “helyx pair --client macbook” on your remote server and paste the link here.";

interface RemoteServersProps {
  state: Pick<DesktopState, "server" | "active_server" | "paired_servers">;
  bridge: Pick<Bridge, "connectPair" | "selectServer" | "removePairedServer">;
}

export function RemoteServers({ state, bridge }: RemoteServersProps) {
  const [link, setLink] = useState("");
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const active = state.active_server;
  const parsed = link.trim() ? parsePairLink(link) : null;
  const status = state.server.kind === "connected" ? "Connected" : state.server.kind === "error" ? "Not connected" : state.server.kind === "reconnecting" ? "Reconnecting" : "Connecting";

  const run = async (key: string, action: () => Promise<unknown>) => {
    setBusy(key);
    setError(null);
    try {
      await action();
      return true;
    } catch (e) {
      setError(lineOf(e));
      return false;
    } finally {
      setBusy(null);
    }
  };

  const select = (target: ServerTarget) => void run(`select:${keyOf(target)}`, () => bridge.selectServer(target));
  const remove = (server: PairedServer) => void run(`remove:${server.name}`, () => bridge.removePairedServer(server.name));
  const pair = async () => {
    if (!parsed?.ok) return;
    if (await run("pair", () => bridge.connectPair(link))) setLink("");
  };

  const control = (target: ServerTarget, on: boolean) =>
    on ? (
      <span className="sval">{status}</span>
    ) : (
      <button type="button" className="btn quiet" disabled={busy !== null} onClick={() => select(target)}>
        Connect
      </button>
    );

  return (
    <section className="servers" aria-label="Servers">
      <h2 className="devices-head">Active server</h2>
      <div className="srow" data-active={active.kind === "local"}>
        <div>
          <div className="st">Local server</div>
          <div className="ss">This computer.</div>
        </div>
        {control({ kind: "local" }, active.kind === "local")}
      </div>
      {state.paired_servers.map((server) => {
        const on = active.kind === "paired" && active.name === server.name;
        return (
          <div key={server.name} className="srow" data-active={on}>
            <div>
              <div className="st">{server.name}</div>
              <div className="ss num">{server.address}</div>
            </div>
            <div className="servers-actions">
              {control({ kind: "paired", name: server.name }, on)}
              <button type="button" className="btn ghost" disabled={busy !== null} onClick={() => remove(server)}>
                Remove
              </button>
            </div>
          </div>
        );
      })}
      {active.kind === "paired" && !state.paired_servers.some((s) => s.name === active.name) && (
        <div className="srow" data-active>
          <div>
            <div className="st">{active.name}</div>
            <div className="ss num">{active.address ? `${active.address} · ` : ""}Pairing</div>
          </div>
          <div className="servers-actions">
            <span className="sval">{status}</span>
            <button type="button" className="btn ghost" disabled={busy !== null} onClick={() => remove(active)}>
              Remove
            </button>
          </div>
        </div>
      )}

      <h2 className="devices-head">Connect to a remote server</h2>
      <div className="srow">
        <div>
          <div className="st">Pairing link</div>
          <div className="ss">{PAIR_HINT}</div>
        </div>
        <form
          className="servers-pair"
          onSubmit={(e) => {
            e.preventDefault();
            void pair();
          }}
        >
          <input
            className="sinput wide"
            type="password"
            aria-label="Pairing link"
            placeholder="helyx-pair:1:…"
            spellCheck={false}
            autoComplete="off"
            value={link}
            onChange={(e) => setLink(e.target.value)}
          />
          <button type="submit" className="btn ink" disabled={!parsed?.ok || busy !== null}>
            {busy === "pair" ? "Pairing…" : "Pair and connect"}
          </button>
        </form>
      </div>
      {parsed && (
        <p className="devices-note" role={parsed.ok ? undefined : "alert"}>
          {parsed.ok ? `Pairs this computer as ${parsed.name} with ${parsed.address}.` : `This link does not work: ${parsed.error}.`}
        </p>
      )}
      {error && (
        <p className="devices-note" role="alert">
          {error}
        </p>
      )}
    </section>
  );
}

function keyOf(target: ServerTarget): string {
  return target.kind === "local" ? "local" : `paired:${target.name}`;
}

function lineOf(error: unknown): string {
  const line = error instanceof Error ? error.message : String(error);
  return line.charAt(0).toUpperCase() + line.slice(1) + (/[.!?]$/.test(line) ? "" : ".");
}
