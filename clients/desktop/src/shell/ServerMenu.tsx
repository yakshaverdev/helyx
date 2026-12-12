// The server switcher: the local server, each paired remote server, and the
// way to pair one more. The foot of the sidebar and `Runs on` of the target
// strip open the same menu. One server owns the threads, so a choice here
// changes the server of the whole app.

import type { ActiveServer, PairedServer, ServerStatus, ServerTarget } from "../lib/types";
import { Icon } from "./icons";
import { MenuItems } from "./ui";

export interface ServerChoice {
  active: ActiveServer;
  paired: PairedServer[];
  status: ServerStatus;
  onSelect: (target: ServerTarget) => void;
  /** Opens Settings → Servers & Devices. */
  onPair: () => void;
}

export const LOCAL_NAME = "Local";

export function serverName(active: ActiveServer): string {
  return active.kind === "local" ? LOCAL_NAME : active.name;
}

/** `Connected`, or what the connection does now. */
export function serverState(status: ServerStatus): string {
  return status.kind === "connected" ? "Connected" : status.kind === "reconnecting" ? "Reconnecting" : status.kind === "error" ? "Not connected" : "Connecting";
}

/** Where the active server is: this computer, or its address. */
export function serverPlace(active: ActiveServer): string {
  return active.kind === "local" ? "This computer" : active.address || "Remote server";
}

/** The mark of a server: the live dot while a remote server is connected, else a still mark. */
export function ServerMark({ active, status }: { active: ActiveServer; status: ServerStatus }) {
  if (status.kind !== "connected") return <span className="sdot off" />;
  return active.kind === "local" ? <Icon name="laptop" /> : <span className="sdot" />;
}

const keyOf = (target: ActiveServer | ServerTarget) => (target.kind === "local" ? "local" : `paired:${target.name}`);

/** The menu of the servers. `place` is the side that it opens to. */
export function ServerMenu({ choice, place, onClose }: { choice: ServerChoice; place: "up" | "up right" | "down"; onClose: () => void }) {
  const { active, paired, status } = choice;
  const on = status.kind === "connected";
  // An active server that is not in the list yet still pairs: it shows as a row.
  const servers = active.kind === "paired" && !paired.some((s) => s.name === active.name) ? [...paired, active] : paired;
  const items = [
    { value: "local", label: LOCAL_NAME, detail: "This computer", icon: <span className="mi-ico"><Icon name="laptop" /></span> },
    ...servers.map((s) => ({
      value: `paired:${s.name}`,
      label: s.name,
      detail: active.kind === "paired" && active.name === s.name ? `${serverState(status)} · ${s.address}` : s.address,
      icon: <span className="mi-ico">{active.kind === "paired" && active.name === s.name && on ? <span className="sdot" /> : <Icon name="server" />}</span>,
    })),
  ];
  const pick = (value: string) => {
    onClose();
    if (value === keyOf(active)) return;
    choice.onSelect(value === "local" ? { kind: "local" } : { kind: "paired", name: value.slice("paired:".length) });
  };
  return (
    <div className={`pop fresh ${place}`} role="menu" style={{ width: 264 }}>
      <div className="pop-label">Runs on</div>
      <MenuItems items={items} value={keyOf(active)} onPick={pick} />
      <div className="pop-rule" />
      <button type="button" className="mi" onClick={() => (onClose(), choice.onPair())}>
        <span className="mi-ico"><Icon name="plus" /></span>
        <span className="lbl">Pair server…</span>
      </button>
    </div>
  );
}
