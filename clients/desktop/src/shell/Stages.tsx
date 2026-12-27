// The stages that hold no thread: the new-thread hero, and the gate of a
// server that is not connected.

import type { ReactNode } from "react";
import type { ServerStatus } from "../lib/types";
import { BrandMark } from "./BrandMark";
import { Icon } from "./icons";
import type { CommandContribution } from "./regions";
import { Ring } from "./ui";

/** The new-thread stage: the mark, one question, the composer, and quiet links. */
export function Hero({ heading, composer, links, onRun }: { heading: string; composer: ReactNode; links: CommandContribution[]; onRun: (id: string) => void }) {
  return (
    <div className="hero">
      <div className="hero-in">
        <BrandMark size={40} tone="brand" />
        <h1>{heading}</h1>
        <div className="hero-slot">{composer}</div>
        <div className="quick">
          {links.map((c) => (
            <button key={c.id} type="button" onClick={() => onRun(c.id)}>
              {c.icon && <Icon name={c.icon} />}
              {c.quickLink}
            </button>
          ))}
        </div>
      </div>
    </div>
  );
}

/** The calm blank canvas for a fresh app with zero screens: app identity + Settings, no forced thread chrome (#1175). */
export function BlankCanvas({ name, onSettings }: { name: string; onSettings: () => void }) {
  return (
    <div className="canvas-empty">
      <BrandMark size={40} tone="brand" />
      <h1>{name}</h1>
      <p className="gate-text">Your app is ready. Add a screen, or open Settings to configure providers and plugins.</p>
      <div className="ask-acts">
        <button type="button" className="btn quiet" onClick={onSettings}>
          <Icon name="gear" small />
          Settings
        </button>
      </div>
    </div>
  );
}

/** The stage of a server that starts, reconnects, or stopped. */
export function ServerGate({ server, onRetry, onShowLog }: { server: ServerStatus; onRetry: () => void; onShowLog: (path: string) => void }) {
  return (
    <div className="gate">
      <BrandMark size={24} />
      {server.kind === "error" ? (
        <>
          <p className="gate-title">The server stopped</p>
          <p className="gate-text">{server.reason}</p>
          <div className="ask-acts">
            <button type="button" className="btn ink" onClick={onRetry}>Try again</button>
            {server.log_path && <button type="button" className="btn quiet" onClick={() => onShowLog(server.log_path!)}>Show the log</button>}
          </div>
        </>
      ) : (
        <span className="move agent"><Ring />{server.kind === "reconnecting" ? "Reconnecting to the server" : "Starting the server"}</span>
      )}
    </div>
  );
}
