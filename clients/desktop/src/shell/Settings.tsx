import { useEffect, useRef, useState, type ReactNode } from "react";
import { version } from "../../package.json";
import { BrandMark } from "./BrandMark";
import { Icon } from "./icons";
import { ProviderIcon } from "./providerIcons";
import { searchSettings, type ShellApi, type StripOption } from "./regions";
import type { ShellControl, ShellGroup, ShellPage, ShellRow } from "./settingsPages";
import { Menu, keys, useDismiss } from "./ui";

interface SettingsProps {
  /** The name of the app: `Helyx`, or the name of its product. */
  name: string;
  groups: ShellGroup[];
  page: string;
  setPage: (id: string) => void;
  api: Pick<ShellApi, "state" | "pref" | "setPref" | "run">;
  /** What a page of the shell draws under its rows, by page id. */
  extras: Record<string, ReactNode>;
  onClose: () => void;
}

/** Settings takes the body of the window: the mark of the app, a grouped nav, a search, and pages of rows. */
export function Settings({ name, groups, page, setPage, api, extras, onClose }: SettingsProps) {
  const [query, setQuery] = useState("");
  const search = useRef<HTMLInputElement>(null);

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
  const hits = searchSettings<ShellRow, ShellPage>(groups, q);

  return (
    <div className="settings">
      <nav className="set-nav" aria-label="Settings">
        <div className="set-brand">
          <BrandMark tone="brand" />
          <span className="wordmark">{name.startsWith("Helyx") ? <><b>Helyx</b>{name.slice(5)}</> : name}</span>
          <span className="num">{version}</span>
        </div>
        <label className="field">
          <Icon name="search" />
          <input ref={search} value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Search settings" aria-label="Search settings" autoComplete="off" />
          <kbd>/</kbd>
        </label>
        <div className="sb-list scroll">
          {groups.map((g) => (
            <div key={g.name} className="sb-sec">
              <div className="sb-label">{g.name}</div>
              {g.pages.map((p) => (
                <button key={p.id} type="button" className="nav-item" aria-current={!q && current.id === p.id} onClick={() => (setPage(p.id), setQuery(""))}>
                  {p.name}
                </button>
              ))}
            </div>
          ))}
        </div>
        <div className="sb-foot">
          <button type="button" className="nav-item" onClick={onClose}>
            <Icon name="x" />
            Close settings
            <span className="num">esc</span>
          </button>
        </div>
      </nav>
      <div className="set-main scroll">
        <div className="set-col">
          {q ? (
            <>
              <h1>Results</h1>
              <p className="lede">
                <span className="num">{hits.length}</span> {hits.length === 1 ? "setting matches" : "settings match"} “{query}”.
              </p>
              {hits.map((h) => <Row key={`${h.page.id}:${h.row.title}`} row={h.row} where={`${h.group} · ${h.page.name}`} api={api} />)}
            </>
          ) : (
            <Page page={current} api={api} extra={extras[current.id]} />
          )}
        </div>
      </div>
    </div>
  );
}

function Page({ page, api, extra }: { page: ShellPage; api: SettingsProps["api"]; extra: ReactNode }) {
  return (
    <>
      <h1>{page.name}</h1>
      <p className="lede">{page.lede}</p>
      {page.rows.map((row) => <Row key={row.title} row={row} api={api} />)}
      {extra}
    </>
  );
}

function Row({ row, where, api }: { row: ShellRow; where?: string; api: SettingsProps["api"] }) {
  return (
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
    </div>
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
