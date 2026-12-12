import { useEffect, useRef, useState, type ReactNode } from "react";
import { BrandMark } from "./BrandMark";
import { Icon } from "./icons";
import { ProviderIcon } from "./providerIcons";
import { searchSettings, type ShellApi, type StripOption } from "./regions";
import type { ShellControl, ShellGroup, ShellPage, ShellRow } from "./settingsPages";
import { IconButton, Menu, keys, useDismiss } from "./ui";

interface SettingsProps {
  /** The name of the app: `Helyx`, or the name of its product. */
  name: string;
  version: string;
  groups: ShellGroup[];
  page: string;
  setPage: (id: string) => void;
  api: Pick<ShellApi, "state" | "pref" | "setPref" | "run">;
  /** What a page of the shell draws under its rows, by page id. */
  extras: Record<string, ReactNode>;
  /** What a row draws under itself, by the slot id of the row. */
  slots?: Record<string, ReactNode>;
  onClose: () => void;
}

/** The pages that a query finds: by the name of the page, by its lede, or by one of its rows. */
export function matchPages(groups: ShellGroup[], query: string): ShellGroup[] {
  const q = query.trim().toLowerCase();
  if (!q) return groups;
  const hit = (g: ShellGroup, p: ShellPage) => [g.name, p.name, p.lede, ...p.rows.flatMap((r) => [r.title, r.sentence])].join(" ").toLowerCase().includes(q);
  return groups.map((g) => ({ ...g, pages: g.pages.filter((p) => hit(g, p)) })).filter((g) => g.pages.length > 0);
}

/**
 * Settings is a modal that floats at the center of the window, on a dim layer
 * with no blur. The nav has the mark of the app, a search, and the pages in
 * their groups. Esc, the close button, and a click on the dim layer close it.
 */
export function Settings({ name, version, groups, page, setPage, api, extras, slots = {}, onClose }: SettingsProps) {
  const [query, setQuery] = useState("");
  const search = useRef<HTMLInputElement>(null);
  const dialog = useDismiss<HTMLDivElement>(true, onClose);

  // The `/` key gives the search field the focus.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const typing = e.target instanceof HTMLInputElement || e.target instanceof HTMLTextAreaElement;
      if (e.key === "/" && !typing && !e.metaKey && !e.ctrlKey) {
        e.preventDefault();
        search.current?.focus();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  const q = query.trim();
  const pages = groups.flatMap((g) => g.pages);
  const current = pages.find((p) => p.id === page) ?? pages[0];
  const found = matchPages(groups, q);
  const first = found[0]?.pages[0];
  const hits = searchSettings<ShellRow, ShellPage>(groups, q);
  const open = (id: string) => (setPage(id), setQuery(""));

  return (
    <div className="modal-scrim">
      <div className="dialog fresh" ref={dialog} role="dialog" aria-modal="true" aria-label="Settings">
        <nav className="sm-nav" aria-label="Settings pages">
          <div className="sm-brand">
            <BrandMark tone="brand" />
            <span className="wordmark">{name.startsWith("Helyx") ? <><b>Helyx</b>{name.slice(5)}</> : name}</span>
            <span className="num">{version}</span>
          </div>
          <label className="sm-search">
            <Icon name="search" small />
            <input
              ref={search}
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={(e) => e.key === "Enter" && first && open(first.id)}
              placeholder="Search settings"
              aria-label="Search settings"
              autoComplete="off"
              spellCheck={false}
            />
            <kbd>/</kbd>
          </label>
          <div className="sm-groups scroll">
            {found.length === 0 && <p className="sm-none">No page matches “{q}”.</p>}
            {found.map((g) => (
              <div key={g.name}>
                <div className="sm-g">{g.name}</div>
                {g.pages.map((p) => (
                  <button key={p.id} type="button" className="sm-item" aria-current={!q && current.id === p.id} onClick={() => open(p.id)}>
                    {p.icon && <Icon name={p.icon} />}
                    {p.name}
                  </button>
                ))}
              </div>
            ))}
          </div>
        </nav>
        <div className="sm-page scroll">
          {!q ? (
            <Page page={current} api={api} extra={extras[current.id]} slots={slots} />
          ) : hits.length > 0 ? (
            <>
              <h2>Results</h2>
              <p className="lede">
                <span className="num">{hits.length}</span> {hits.length === 1 ? "setting matches" : "settings match"} “{q}”.
              </p>
              {hits.map((h) => <Row key={`${h.page.id}:${h.row.title}`} row={h.row} where={`${h.group} · ${h.page.name}`} api={api} />)}
            </>
          ) : first ? (
            <Page page={first} api={api} extra={extras[first.id]} slots={slots} />
          ) : (
            <>
              <h2>Results</h2>
              <p className="lede">No setting matches “{q}”.</p>
            </>
          )}
        </div>
        <IconButton className="sm-x" icon="x" label="Close settings" shortcut="esc" onClick={onClose} />
      </div>
    </div>
  );
}

function Page({ page, api, extra, slots }: { page: ShellPage; api: SettingsProps["api"]; extra: ReactNode; slots: Record<string, ReactNode> }) {
  return (
    <>
      <h2>{page.name}</h2>
      <p className="lede">{page.lede}</p>
      {page.rows.map((row) => <Row key={row.title} row={row} api={api} slot={row.slot ? slots[row.slot] : null} />)}
      {extra}
    </>
  );
}

function Row({ row, where, api, slot }: { row: ShellRow; where?: string; api: SettingsProps["api"]; slot?: ReactNode }) {
  return (
    <>
      {row.head && !where && <h3 className="s-sub">{row.head}</h3>}
      <div className="srow">
        <div>
          {where && <div className="where">{where}</div>}
          <div className="st">
            {row.provider && <ProviderIcon id={row.provider} />}
            {row.title}
          </div>
          <div className="ss">{row.sentence}</div>
        </div>
        <Control control={row.control} label={row.title} api={api} />
        {slot && <div className="wide">{slot}</div>}
      </div>
    </>
  );
}

function Control({ control: c, label, api }: { control: ShellControl; label: string; api: SettingsProps["api"] }) {
  switch (c.kind) {
    case "switch": {
      const on = api.pref<boolean>(c.key);
      return <button type="button" className="sw" role="switch" aria-checked={on} aria-label={label} onClick={() => api.setPref(c.key, !on)} />;
    }
    case "select":
      return <Select label={label} value={api.pref<string>(c.key)} options={typeof c.options === "function" ? c.options(api) : c.options} onPick={(v) => api.setPref(c.key, v)} />;
    case "segmented": {
      const value = api.pref<string>(c.key);
      return (
        <div className="seg" role="group" aria-label={label}>
          {c.options.map((o) => (
            <button key={o.value} type="button" aria-pressed={o.value === value} onClick={() => api.setPref(c.key, o.value)}>
              {o.label}
            </button>
          ))}
        </div>
      );
    }
    case "swatches": {
      const value = api.pref<string>(c.key);
      return (
        <div className="swatches" role="group" aria-label={label}>
          {c.options.map((o) => (
            <button key={o.value} type="button" className="swatch" data-accent={o.value} aria-pressed={o.value === value} aria-label={o.label} title={o.label} onClick={() => api.setPref(c.key, o.value)}>
              <i className="y" />
              <i className="a" />
            </button>
          ))}
        </div>
      );
    }
    case "stepper": {
      const value = Math.min(c.max, Math.max(c.min, api.pref<number>(c.key)));
      return (
        <div className="stepper" role="group" aria-label={label}>
          <IconButton icon="minus" label="Smaller" disabled={value <= c.min} onClick={() => api.setPref(c.key, value - 1)} />
          <span className="num">{value} {c.unit}</span>
          <IconButton icon="plus" label="Larger" disabled={value >= c.max} onClick={() => api.setPref(c.key, value + 1)} />
        </div>
      );
    }
    case "text":
      return <input className="sinput" aria-label={label} spellCheck={false} placeholder={c.placeholder} value={api.pref<string>(c.key)} onChange={(e) => api.setPref(c.key, e.target.value)} />;
    case "key":
      return <span className="kcap">{keys(c.keys)}</span>;
    case "button":
      return <button type="button" className="btn quiet" onClick={() => api.run(c.command)}>{c.label}</button>;
    case "action":
      return <button type="button" className="btn quiet" onClick={c.run}>{c.label}</button>;
    case "value":
      return <span className="sval num">{c.text}</span>;
  }
}

function Select({ label, value, options, onPick }: { label: string; value: string; options: StripOption[]; onPick: (value: string) => void }) {
  const [open, setOpen] = useState(false);
  const anchor = useDismiss<HTMLSpanElement>(open, () => setOpen(false));
  const current = options.find((o) => o.value === value);
  return (
    <span className="anchor" ref={anchor}>
      <button type="button" className="sel" aria-expanded={open} aria-label={`${label}: ${current?.label ?? value}`} onClick={() => setOpen((o) => !o)}>
        {current?.label ?? value}
        <Icon name="chevD" small />
      </button>
      {open && <Menu place="down right" value={value} items={options.map((o) => ({ value: o.value, label: o.label, detail: o.detail }))} onPick={(v) => (setOpen(false), onPick(v))} />}
    </span>
  );
}
