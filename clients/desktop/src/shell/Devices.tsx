// The Devices panel of Settings → Server: a pairing code for the Helyx app,
// and the peers that `pair.list` gives, each with a Revoke button.

import { useCallback, useEffect, useState } from "react";
import { relativeTime } from "../lib/attention";
import type { Bridge } from "../lib/bridge";
import { NO_PUBLIC_LISTENER, defaultPeerName, expiryLabel, pairUrl, pairingError, validPeerName } from "../lib/pairing";
import type { PairedPeer } from "../lib/types";
import { QrCode } from "./QrCode";

/** How often the panel asks for the peers while a code waits, so a new pairing shows. */
const WAITING_REFRESH_MS = 5_000;

interface DevicesProps {
  bridge: Pick<Bridge, "pairCreate" | "pairList" | "pairRevoke">;
  copy: (text: string, done: string) => void;
}

interface Code {
  url: string;
  /** POSIX milliseconds. */
  expiresAt: number;
}

export function Devices({ bridge, copy }: DevicesProps) {
  const [peers, setPeers] = useState<PairedPeer[] | null>(null);
  const [blocked, setBlocked] = useState<string | null>(null);
  const [name, setName] = useState<string | null>(null);
  const [code, setCode] = useState<Code | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [clock, setClock] = useState(() => Date.now());

  const load = useCallback(async () => {
    try {
      const list = await bridge.pairList();
      setPeers(list);
      setBlocked(null);
      setName((n) => n ?? defaultPeerName(list.map((p) => p.name)));
    } catch (e) {
      const line = pairingError(e);
      if (line === NO_PUBLIC_LISTENER) setBlocked(line);
      else setError(line);
      setPeers((p) => p ?? []);
    }
  }, [bridge]);

  useEffect(() => void load(), [load]);

  const waiting = code !== null && code.expiresAt > clock;
  useEffect(() => {
    if (!code) return;
    const tick = setInterval(() => setClock(Date.now()), 1_000);
    return () => clearInterval(tick);
  }, [code]);
  useEffect(() => {
    if (!waiting) return;
    const refresh = setInterval(() => void load(), WAITING_REFRESH_MS);
    return () => clearInterval(refresh);
  }, [waiting, load]);

  const create = async (deviceName: string) => {
    setBusy("create");
    setError(null);
    try {
      const made = await bridge.pairCreate(deviceName);
      const at = Date.now();
      setClock(at);
      setCode({ url: pairUrl(made.link), expiresAt: at + made.expires_ms });
    } catch (e) {
      const line = pairingError(e);
      if (line === NO_PUBLIC_LISTENER) setBlocked(line);
      else setError(line);
    } finally {
      setBusy(null);
    }
  };

  const revoke = async (peer: PairedPeer) => {
    setBusy(`${peer.kind}:${peer.name}`);
    setError(null);
    try {
      await bridge.pairRevoke(peer.kind, peer.name);
      await load();
    } catch (e) {
      setError(pairingError(e));
    } finally {
      setBusy(null);
    }
  };

  if (blocked) {
    return (
      <section className="devices" aria-label="Devices">
        <div className="srow">
          <div>
            <div className="st">Pairing is off</div>
            <div className="ss">{blocked}</div>
          </div>
          <button type="button" className="btn quiet" onClick={() => void load()}>
            Try again
          </button>
        </div>
      </section>
    );
  }

  const value = name ?? "";
  const valid = validPeerName(value);
  const nowSeconds = Math.floor(clock / 1000);

  return (
    <section className="devices" aria-label="Devices">
      <div className="srow">
        <div>
          <div className="st">Pair a device</div>
          <div className="ss">Name the device, then scan the code with the Helyx app. One code pairs one device.</div>
        </div>
        <div className="devices-create">
          <input className="sinput" aria-label="Device name" spellCheck={false} autoComplete="off" value={value} onChange={(e) => setName(e.target.value)} />
          <button type="button" className="btn quiet" disabled={!valid || busy !== null} onClick={() => void create(value)}>
            {code ? "Create a new code" : "Create pairing QR"}
          </button>
        </div>
      </div>
      {value && !valid && <p className="devices-note">The name must be 1 to 64 characters of a-z, 0-9, and _.</p>}
      {error && (
        <p className="devices-note" role="alert">
          {error}
        </p>
      )}
      {code && (
        <div className="pairing" data-expired={!waiting}>
          <QrCode text={code.url} />
          <div className="pairing-facts">
            <div className="st">Scan with the Helyx app</div>
            <div className="ss num">{expiryLabel(code.expiresAt, clock)}</div>
            <button type="button" className="btn quiet" onClick={() => copy(code.url, "The pairing link is on the clipboard")}>
              Copy pairing link
            </button>
          </div>
        </div>
      )}
      <h2 className="devices-head">Paired devices</h2>
      {peers === null ? (
        <p className="devices-note">Loading the paired devices…</p>
      ) : peers.length === 0 ? (
        <p className="devices-note">No device is paired with this server.</p>
      ) : (
        peers.map((peer) => (
          <div key={`${peer.kind}:${peer.name}`} className="srow">
            <div>
              <div className="st">{peer.name}</div>
              <div className="ss">
                {peer.kind === "hands" ? "Remote hands" : "App"} · {peer.connected ? "Connected" : "Not connected"} · {pairedAgo(peer.created_at, nowSeconds)}
              </div>
            </div>
            <button type="button" className="btn quiet" disabled={busy !== null} onClick={() => void revoke(peer)}>
              Revoke
            </button>
          </div>
        ))
      )}
    </section>
  );
}

function pairedAgo(createdAt: number, nowSeconds: number): string {
  const ago = relativeTime(createdAt, nowSeconds);
  return ago === "now" ? "Paired just now" : `Paired ${ago} ago`;
}
