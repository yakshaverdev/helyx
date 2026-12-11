import { useState, type ReactNode } from "react";
import type { FacetFact, ModeOption, Registry, StripContext, StripContribution, StripMode } from "./regions";
import { optionsOf } from "./regions";
import { Icon } from "./icons";
import { Menu, useDismiss } from "./ui";

interface ContextStripProps {
  registry: Registry;
  /** The new-thread stage: each fact is a picker. Null in a thread. */
  picking: { ctx: StripContext; set: (key: string, value: string) => void; run: (command: string) => void } | null;
  /** In a thread: its facts as plain text. */
  facts: FacetFact[];
  /** The value of each mode. A mode with no value shows no trigger. */
  modes: Record<string, string>;
  onMode: (key: string, value: string) => void;
  hint?: ReactNode;
}

/**
 * The row under the composer: what the next prompt runs with. Before the
 * first prompt each fact is a picker. In a thread the facts are plain text.
 * With no contribution the row is not there.
 */
export function ContextStrip({ registry, picking, facts, modes, onMode, hint }: ContextStripProps) {
  const [open, setOpen] = useState<string | null>(null);
  const strip = useDismiss<HTMLDivElement>(open !== null, () => setOpen(null));
  if (registry.contextStrip.length === 0 && facts.length === 0) return null;

  const toggle = (key: string) => setOpen((o) => (o === key ? null : key));
  const modeItems = registry.contextStrip.filter((c): c is StripMode => c.kind === "mode" && modes[c.key] !== undefined);

  return (
    <div className="strip" ref={strip}>
      {picking
        ? registry.contextStrip.filter((c) => c.kind !== "mode").map((item) => <Picker key={item.key} item={item} picking={picking} open={open === item.key} toggle={() => toggle(item.key)} close={() => setOpen(null)} />)
        : facts.map((f) => (
            <span key={f.key} className="sbtn still" title={f.label}>
              {f.icon && <Icon name={f.icon} small />}
              <span className={f.mono ? "mono" : undefined}>{f.value}</span>
            </span>
          ))}
      <span className="sp" />
      {hint && <span className="hint">{hint}</span>}
      {modeItems.map((item) => {
        const current: ModeOption | undefined = item.options.find((o) => o.id === modes[item.key]);
        return (
          <span key={item.key} className="anchor">
            <button type="button" className={`sbtn ${current?.elevated ? "elev" : ""}`} aria-expanded={open === item.key} aria-label={`${item.label}: ${current?.label ?? modes[item.key]}`} title={item.label} onClick={() => toggle(item.key)}>
              {item.icon && <Icon name={item.icon} small />}
              <span>{current?.label ?? modes[item.key]}</span>
            </button>
            {open === item.key && (
              <Menu
                label={`${item.label} for this thread`}
                place="up right"
                width={300}
                value={modes[item.key]}
                items={item.options.map((o) => ({ value: o.id, label: o.label, detail: o.detail, warm: o.elevated }))}
                onPick={(v) => (setOpen(null), onMode(item.key, v))}
              />
            )}
          </span>
        );
      })}
    </div>
  );
}

function Picker({ item, picking, open, toggle, close }: { item: Exclude<StripContribution, StripMode>; picking: NonNullable<ContextStripProps["picking"]>; open: boolean; toggle: () => void; close: () => void }) {
  const value = picking.ctx.values[item.key];
  if (item.kind === "toggle") {
    const on = value === "on";
    return (
      <button type="button" className="sbtn" aria-pressed={on} onClick={() => picking.set(item.key, on ? "off" : "on")}>
        {item.icon && <Icon name={item.icon} small />}
        <span>{item.label}</span>
        {on && <Icon name="check" small />}
      </button>
    );
  }
  const options = optionsOf(item, picking.ctx);
  const current = options.find((o) => o.value === value);
  const action = item.action;
  return (
    <span className="anchor">
      <button type="button" className="sbtn" aria-expanded={open} aria-label={`${item.label}: ${current?.label ?? "none"}`} title={item.label} onClick={toggle}>
        {item.icon && <Icon name={item.icon} small />}
        <span className={item.mono ? "mono" : undefined}>{current?.label ?? item.label}</span>
      </button>
      {open && (
        <Menu
          value={value ?? null}
          width={options.some((o) => o.detail) ? 260 : undefined}
          items={options.map((o) => ({ value: o.value, label: o.label, detail: o.detail, mono: item.mono }))}
          onPick={(v) => (close(), picking.set(item.key, v))}
          footer={
            action && (
              <>
                {options.length > 0 && <div className="pop-rule" />}
                <button type="button" className="mi" onClick={() => (close(), picking.run(action.command))}>
                  <span className="ck"><Icon name={action.icon} /></span>
                  {action.label}
                </button>
              </>
            )
          }
        />
      )}
    </span>
  );
}
