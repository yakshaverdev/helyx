import { useEffect, useMemo, useRef, useState, type KeyboardEvent } from "react";
import { MessageSquare, Search, TextSearch, type LucideIcon } from "lucide-react";
import type { SearchHit, Thread } from "../lib/types";
import type { Bridge } from "../lib/bridge";
import { fuzzyFilter } from "../lib/fuzzy";
import { basename } from "../lib/inbox";
import { Kbd, Spinner } from "./ui";

export interface PaletteCommand {
  id: string;
  label: string;
  icon: LucideIcon;
  shortcut?: string;
  run: () => void;
}

interface Item {
  key: string;
  section: string;
  label: string;
  detail?: string;
  icon: LucideIcon;
  shortcut?: string;
  run: () => void;
}

interface PaletteProps {
  commands: PaletteCommand[];
  threads: Thread[];
  bridge: Bridge;
  onOpenThread: (session: string) => void;
  onClose: () => void;
}

export function CommandPalette({ commands, threads, bridge, onOpenThread, onClose }: PaletteProps) {
  const [query, setQuery] = useState("");
  const [hits, setHits] = useState<SearchHit[]>([]);
  const [searching, setSearching] = useState(false);
  const [index, setIndex] = useState(0);
  const list = useRef<HTMLDivElement>(null);

  // Full-text search over saved transcripts, debounced.
  useEffect(() => {
    if (query.trim().length < 2) {
      setHits([]);
      return;
    }
    let live = true;
    setSearching(true);
    const id = setTimeout(() => {
      bridge.searchSessions(query.trim()).then(
        (h) => live && (setHits(h), setSearching(false)),
        () => live && setSearching(false),
      );
    }, 180);
    return () => {
      live = false;
      clearTimeout(id);
    };
  }, [query, bridge]);

  const items = useMemo<Item[]>(() => {
    const open = (session: string) => () => (onOpenThread(session), onClose());
    const cmd = fuzzyFilter(query, commands, (c) => c.label).map((c) => ({ key: "c:" + c.id, section: "Commands", label: c.label, icon: c.icon, shortcut: c.shortcut, run: () => (onClose(), c.run()) }));
    const live = threads.filter((t) => t.inbox.state !== "archived");
    const thr = fuzzyFilter(query, live, (t) => `${t.title} ${basename(t.cwd)}`).slice(0, 8).map((t) => ({ key: "t:" + t.session, section: "Threads", label: t.title, detail: basename(t.cwd), icon: MessageSquare, run: open(t.session) }));
    const seen = new Set(thr.map((t) => t.key.slice(2)));
    const found = hits.filter((h) => !seen.has(h.id)).map((h) => ({ key: "s:" + h.id, section: "Transcripts", label: h.snippet, detail: basename(h.cwd), icon: TextSearch, run: open(h.id) }));
    return query ? [...thr, ...cmd, ...found] : [...cmd, ...thr];
  }, [query, commands, threads, hits, onOpenThread, onClose]);

  useEffect(() => setIndex(0), [query]);
  useEffect(() => {
    list.current?.querySelector(".is-active")?.scrollIntoView({ block: "nearest" });
  }, [index]);

  const onKey = (e: KeyboardEvent) => {
    if (e.key === "ArrowDown") {
      e.preventDefault();
      setIndex((i) => Math.min(items.length - 1, i + 1));
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setIndex((i) => Math.max(0, i - 1));
    } else if (e.key === "Enter") {
      e.preventDefault();
      items[index]?.run();
    } else if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      onClose();
    }
  };

  let last = "";
  return (
    <div className="scrim" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div className="palette" role="dialog" aria-label="Command palette" onKeyDown={onKey}>
        <div className="palette-input">
          <Search size={15} aria-hidden />
          <input
            autoFocus
            className="bare-input"
            placeholder="Search threads, transcripts, and commands"
            aria-label="Search"
            role="combobox"
            aria-expanded
            aria-controls="palette-list"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />
          {searching && <Spinner size={13} />}
        </div>
        <div className="palette-list" id="palette-list" role="listbox" ref={list}>
          {items.length === 0 && <p className="drawer-empty">No results</p>}
          {items.map((item, i) => {
            const header = item.section !== last ? item.section : null;
            last = item.section;
            const Icon = item.icon;
            return (
              <div key={item.key}>
                {header && <div className="popover-group">{header}</div>}
                <button
                  type="button"
                  role="option"
                  aria-selected={i === index}
                  className={`palette-item ${i === index ? "is-active" : ""}`}
                  onMouseMove={() => setIndex(i)}
                  onClick={item.run}
                >
                  <Icon size={14} aria-hidden />
                  <span className="palette-label">{item.label}</span>
                  {item.detail && <span className="muted small">{item.detail}</span>}
                  {item.shortcut && <Kbd>{item.shortcut}</Kbd>}
                </button>
              </div>
            );
          })}
        </div>
        <div className="palette-foot muted small">
          <span><Kbd>↑</Kbd><Kbd>↓</Kbd> move</span>
          <span><Kbd>↵</Kbd> open</span>
          <span><Kbd>Esc</Kbd> close</span>
        </div>
      </div>
    </div>
  );
}
