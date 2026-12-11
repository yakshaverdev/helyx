import { useEffect, useMemo, useRef, useState } from "react";
import { RECENT_TAB, formatContext, pickerSections, showRail, type ModelEntry, type ModelMemory, type ProviderEntry } from "../lib/models";
import { Icon } from "./icons";
import { ProviderIcon } from "./providerIcons";
import { IconButton, isMac, keys } from "./ui";

interface ModelPickerProps {
  catalog: ModelEntry[];
  providers: ProviderEntry[];
  memory: ModelMemory;
  current: string | null;
  onPick: (model: ModelEntry) => void;
  onPin: (ref: string) => void;
  onProviders: () => void;
  onClose: () => void;
}

/**
 * The model popover: recent and pinned models first, a search over model and
 * provider names, and a rail of providers, each with its logo. The head of the
 * list gives the billing and the limit of the open provider. Permissions are
 * not here: they are in the Context strip.
 */
export function ModelPicker({ catalog, providers, memory, current, onPick, onPin, onProviders, onClose }: ModelPickerProps) {
  const [query, setQuery] = useState("");
  const [tab, setTab] = useState(RECENT_TAB);
  const [active, setActive] = useState(0);
  const input = useRef<HTMLInputElement>(null);
  const rail = showRail(providers);
  const sections = useMemo(() => pickerSections({ catalog, memory, query, tab, rail }), [catalog, memory, query, tab, rail]);
  const rows = sections.flatMap((s) => s.models);
  // An empty recent list opens on the first provider, so the list is never blank.
  const blank = rows.length === 0 && !query.trim() && tab === RECENT_TAB && rail;
  const open = rail && !query.trim() ? providers.find((p) => p.id === tab) : undefined;

  useEffect(() => input.current?.focus(), []);
  useEffect(() => setActive(0), [query, tab]);
  useEffect(() => {
    if (blank && providers[0]) setTab(providers[0].id);
  }, [blank, providers]);

  const pick = (model: ModelEntry | undefined) => model && !model.limited && onPick(model);

  const onKeyDown = (e: React.KeyboardEvent) => {
    const mod = isMac ? e.metaKey : e.ctrlKey;
    if (mod && /^[1-9]$/.test(e.key)) {
      e.preventDefault();
      pick(rows[Number(e.key) - 1]);
    } else if (e.key === "Enter") {
      e.preventDefault();
      pick(rows[active]);
    } else if (e.key === "ArrowDown") {
      e.preventDefault();
      setActive((i) => Math.min(rows.length - 1, i + 1));
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setActive((i) => Math.max(0, i - 1));
    } else if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onClose();
    }
  };

  let n = 0;
  return (
    <div className="pop up mp fresh" role="dialog" aria-label="Model" onKeyDown={onKeyDown}>
      <label className="mp-search">
        <Icon name="search" />
        <input ref={input} value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Search models and providers" autoComplete="off" spellCheck={false} aria-label="Search models and providers" />
        <kbd>esc</kbd>
      </label>
      <div className={`mp-body ${rail ? "" : "norail"}`}>
        {rail && (
          <div className="rail scroll">
            <button type="button" className="rail-item" aria-current={!query.trim() && tab === RECENT_TAB} onClick={() => (setTab(RECENT_TAB), setQuery(""), input.current?.focus())}>
              <Icon name="clock" small />
              <span className="n">Recent and pinned</span>
            </button>
            {providers.map((p) => (
              <button key={p.id} type="button" className="rail-item" aria-current={!query.trim() && tab === p.id} onClick={() => (setTab(p.id), setQuery(""), input.current?.focus())}>
                <ProviderIcon id={p.id} />
                <span className="n">{p.name}</span>
                <span className="c num">{p.count}</span>
              </button>
            ))}
          </div>
        )}
        <div className="mlist scroll">
          {open && (
            <div className="mhead">
              <b>{open.name}</b>
              <span>{open.billing}</span>
              {open.limit && <span className={open.limited ? "limited" : undefined}>{open.limit}</span>}
            </div>
          )}
          {rows.length === 0 && (
            <div className="mp-empty">
              {query.trim() ? <>No model matches “{query}”.<br />Search covers model names and provider names.</> : "No model is ready. Add a provider in Settings."}
            </div>
          )}
          {sections.map((section) => (
            <div key={section.label ?? "all"}>
              {section.label && <div className="pop-label">{section.label}</div>}
              {section.models.map((m) => {
                const index = n++;
                const pinned = memory.pinned.includes(m.ref);
                return (
                  <div key={m.ref} className={`mrow-wrap ${index === active ? "kb" : ""}`} onMouseMove={() => setActive(index)}>
                    <button type="button" className="mrow" aria-disabled={m.limited} onClick={() => pick(m)}>
                      <span className="ck">{m.ref === current && <Icon name="check" />}</span>
                      <span className="n">{m.name}</span>
                      <span className="m">
                        {section.showProvider && `${m.providerName} · `}
                        {m.limited ? "Limit reached" : m.context !== null && <span className="num">{formatContext(m.context)}</span>}
                      </span>
                    </button>
                    <IconButton icon="pin" small className="pinb" label={`${pinned ? "Unpin" : "Pin"} ${m.name}`} pressed={pinned} onClick={() => onPin(m.ref)} />
                    {index < 9 && <kbd>{keys(`⌘${index + 1}`)}</kbd>}
                  </div>
                );
              })}
            </div>
          ))}
        </div>
      </div>
      <div className="mp-foot">
        <span>Recent and pinned models are kept on this device.</span>
        <button type="button" className="tbtn" onClick={onProviders}>Providers</button>
      </div>
    </div>
  );
}
