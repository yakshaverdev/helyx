// The target strip: the lower part of the composer card, in `tray` tone. It
// says what the next prompt runs with. `Runs on` is a fact of the shell. A
// product adds its picks and its modes through the Context strip region.

import { useState } from "react";
import type { FacetFact, Registry, StripContext, StripMode, StripPick, StripToggle } from "./regions";
import { currentOption, modesAt, optionsOf, safely } from "./regions";
import { Icon } from "./icons";
import { ServerMark, ServerMenu, serverName, type ServerChoice } from "./ServerMenu";
import { Menu, MenuItems, useDismiss } from "./ui";

interface Picking {
  ctx: StripContext;
  set: (key: string, value: string) => void;
  run: (command: string) => void;
}

interface TargetStripProps {
  registry: Registry;
  server: ServerChoice;
  /** The new-thread stage: each fact is a picker. Null in a thread. */
  picking: Picking | null;
  /** In a thread: its facts as plain text. */
  facts: FacetFact[];
  /** The value of each mode. A mode with no value shows no control. */
  modes: Record<string, string>;
  onMode: (key: string, value: string) => void;
  /** The context of the thread, as `38% of 400k`. */
  meter?: string | null;
}

/**
 * Before the first prompt, each fact is a picker. In a thread, the facts are
 * plain text, then the context meter. A mode shows in the two states.
 */
export function TargetStrip({ registry, server, picking, facts, modes, onMode, meter }: TargetStripProps) {
  const [open, setOpen] = useState<string | null>(null);
  const strip = useDismiss<HTMLDivElement>(open !== null, () => setOpen(null));
  const toggle = (key: string) => setOpen((o) => (o === key ? null : key));
  const close = () => setOpen(null);
  const items = registry.contextStrip;

  return (
    <div className="c-target" ref={strip}>
      {picking ? (
        <>
          <span className="anchor">
            <button type="button" className="tchip" aria-haspopup="menu" aria-expanded={open === "server"} aria-label={`Runs on: ${serverName(server.active)}`} onClick={() => toggle("server")}>
              <span className="k">Runs on</span>
              <ServerMark active={server.active} status={server.status} />
              <span className="v">{serverName(server.active)}</span>
              <Icon name="chevD" small />
            </button>
            {open === "server" && <ServerMenu choice={server} place="up" onClose={close} />}
          </span>
          {items.map((item) =>
            item.kind === "toggle" ? (
              <Toggle key={item.key} item={item} picking={picking} />
            ) : item.kind === "pick" && !item.within ? (
              <Pick key={item.key} item={item} inner={items.filter((c): c is StripPick => c.kind === "pick" && c.within === item.key)} picking={picking} open={open === item.key} toggle={() => toggle(item.key)} close={close} />
            ) : null,
          )}
        </>
      ) : (
        <>
          <span className="tfact" title="Runs on">
            <ServerMark active={server.active} status={server.status} />
            <span className="v">{serverName(server.active)}</span>
          </span>
          {facts.map((f) => (
            <span key={f.key} className="tfact more" title={f.label}>
              {f.icon && <Icon name={f.icon} />}
              <span className={`v ${f.mono ? "mono" : ""}`}>{f.value}</span>
            </span>
          ))}
        </>
      )}
      <span className="sp" />
      {meter && <span className="ctx num" title="The context of this thread">{meter}</span>}
      {modesAt(registry, "menu", modes).map((item) => (
        <ModeTrigger key={item.key} item={item} modes={modes} onMode={onMode} className="tchip" />
      ))}
      {modesAt(registry, "segmented", modes).map((item) => (
        <div key={item.key} className="seg" role="group" aria-label={item.label} title={item.options.map((o) => `${o.label}: ${o.detail}`).join("  ")}>
          {item.options.map((o) => (
            <button key={o.id} type="button" aria-pressed={o.id === modes[item.key]} onClick={() => onMode(item.key, o.id)}>
              {o.label}
            </button>
          ))}
        </div>
      ))}
    </div>
  );
}

/** The trigger of a mode with its menu. It is in the strip, or in the foot of the model popover. */
export function ModeTrigger({ item, modes, onMode, className }: { item: StripMode; modes: Record<string, string>; onMode: (key: string, value: string) => void; className: string }) {
  const [open, setOpen] = useState(false);
  const anchor = useDismiss<HTMLSpanElement>(open, () => setOpen(false));
  const current = currentOption(item, modes);
  return (
    <span className="anchor" ref={anchor}>
      <button type="button" className={`${className} ${current?.elevated ? "elev" : ""}`} aria-haspopup="menu" aria-expanded={open} aria-label={`${item.label}: ${current?.label ?? modes[item.key]}`} title={item.label} onClick={() => setOpen((o) => !o)}>
        {item.icon && <Icon name={current?.elevated && item.icon === "shield" ? "shieldFill" : item.icon} small />}
        <span className="v">{current?.label ?? modes[item.key]}</span>
        <Icon name="chevD" small />
      </button>
      {open && (
        <Menu
          label={item.label}
          place="up right"
          width={300}
          value={modes[item.key]}
          items={item.options.map((o) => ({ value: o.id, label: o.label, detail: o.detail, warm: o.elevated }))}
          onPick={(v) => (setOpen(false), onMode(item.key, v))}
        />
      )}
    </span>
  );
}

function Toggle({ item, picking }: { item: StripToggle; picking: Picking }) {
  const on = picking.ctx.values[item.key] === "on";
  return (
    <button type="button" className="tchip" aria-pressed={on} onClick={() => picking.set(item.key, on ? "off" : "on")}>
      {item.icon && <Icon name={item.icon} />}
      <span className="v">{item.label}</span>
      {on && <Icon name="check" small />}
    </button>
  );
}

/** One chip and one menu for a pick, and for each pick that is `within` it. */
function Pick({ item, inner, picking, open, toggle, close }: { item: StripPick; inner: StripPick[]; picking: Picking; open: boolean; toggle: () => void; close: () => void }) {
  const parts = [item, ...inner].map((part) => {
    const options = optionsOf(part, picking.ctx);
    return { part, options, current: options.find((o) => o.value === picking.ctx.values[part.key]) };
  });
  const [main, ...rest] = parts;
  const off = item.off ? safely(() => item.off!(picking.ctx), null) : null;
  const action = item.action;
  const label = [main, ...rest].map((p) => `${p.part.label}: ${p.current?.label ?? "none"}`).join(", ");
  return (
    <span className="anchor">
      <button type="button" className="tchip" aria-haspopup="menu" aria-expanded={open} aria-label={label} title={off ?? item.label} disabled={!!off} onClick={toggle}>
        {item.icon && <Icon name={item.icon} />}
        <span className={`v ${item.mono ? "mono" : ""}`}>{main.current?.label ?? item.label}</span>
        {rest.map((p) => p.current && <span key={p.part.key} className="sub">· {p.current.label}</span>)}
        <Icon name="chevD" small />
      </button>
      {open && !off && (
        <div className="pop fresh up" role="menu" style={{ width: parts.some((p) => p.options.some((o) => o.detail)) ? 288 : undefined }}>
          {parts.map(({ part, options }, i) => (
            <div key={part.key}>
              {i > 0 && <div className="pop-rule" />}
              {parts.length > 1 && <div className="pop-label">{part.label}</div>}
              <MenuItems
                value={picking.ctx.values[part.key] ?? null}
                items={options.map((o) => ({ value: o.value, label: o.label, detail: o.detail, mono: part.mono }))}
                // A choice in a menu of one part closes it. A menu of two parts stays open for the second choice.
                onPick={(v) => (parts.length === 1 && close(), picking.set(part.key, v))}
              />
            </div>
          ))}
          {action && (
            <>
              <div className="pop-rule" />
              <button type="button" className="mi" onClick={() => (close(), picking.run(action.command))}>
                <span className="mi-ico"><Icon name={action.icon} /></span>
                <span className="lbl">{action.label}</span>
              </button>
            </>
          )}
        </div>
      )}
    </span>
  );
}
