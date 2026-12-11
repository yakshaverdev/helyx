import { useEffect, useMemo, useRef, useState, type KeyboardEvent } from "react";
import { fuzzyFilter } from "../lib/fuzzy";
import type { Project, SearchHit, Thread } from "../lib/types";
import { Icon } from "./icons";
import type { CommandGroup } from "./regions";
import { keys } from "./ui";

interface Item {
  key: string;
  group: string;
  label: string;
  detail?: string;
  run: () => void;
}

interface PaletteProps {
  /** The Commands region: the shell group, then one group for each product. */
  groups: CommandGroup[];
  threads: Thread[];
  projects: Project[];
  /** The full-text search of the server over saved transcripts. */
  search: (query: string) => Promise<SearchHit[]>;
  onCommand: (id: string) => void;
  onOpenThread: (session: string) => void;
  onClose: () => void;
}

/** Search and commands: threads by title, transcripts by full text, and each command of the Commands region. */
export function Palette({ groups, threads, projects, search, onCommand, onOpenThread, onClose }: PaletteProps) {
  const [query, setQuery] = useState("");
  const [hits, setHits] = useState<SearchHit[]>([]);
  const [index, setIndex] = useState(0);
  const list = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const q = query.trim();
    if (q.length < 2) return setHits([]);
    let live = true;
    const id = setTimeout(() => {
      search(q).then((h) => live && setHits(h), () => live && setHits([]));
    }, 180);
    return () => {
      live = false;
      clearTimeout(id);
    };
  }, [query, search]);

  const items = useMemo<Item[]>(() => {
    const open = (session: string) => () => (onClose(), onOpenThread(session));
    const project = (t: Thread) => projects.find((p) => p.id === t.project)?.name;
    // An archived thread shows only in search.
    const listed = threads.filter((t) => t.parent?.kind !== "child" && (query.trim() !== "" || t.inbox.state !== "archived"));
    const found = fuzzyFilter(query, listed, (t) => `${t.title} ${project(t) ?? ""}`)
      .slice(0, query ? 8 : 4)
      .map((t): Item => ({ key: `t:${t.session}`, group: "Threads", label: t.title, detail: project(t), run: open(t.session) }));
    const seen = new Set(found.map((i) => i.key.slice(2)));
    const texts = hits
      .filter((h) => !seen.has(h.id))
      .map((h): Item => ({ key: `s:${h.id}`, group: "Transcripts", label: h.snippet, detail: threads.find((t) => t.session === h.id)?.title, run: open(h.id) }));
    const commands = groups.flatMap((g) =>
      fuzzyFilter(query, g.commands, (c) => c.title).map((c): Item => ({ key: `c:${c.id}`, group: g.name, label: c.title, detail: c.shortcut && keys(c.shortcut), run: () => (onClose(), onCommand(c.id)) })),
    );
    return [...found, ...texts, ...commands];
  }, [query, groups, threads, projects, hits, onCommand, onOpenThread, onClose]);

  useEffect(() => setIndex(0), [query]);
  useEffect(() => {
    list.current?.querySelector(".act")?.scrollIntoView({ block: "nearest" });
  }, [index]);

  const onKeyDown = (e: KeyboardEvent) => {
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
      <div className="palette fresh" role="dialog" aria-label="Search and commands" onKeyDown={onKeyDown}>
        <label className="mp-search">
          <Icon name="search" />
          <input autoFocus value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Search threads and commands" aria-label="Search threads and commands" autoComplete="off" spellCheck={false} />
          <kbd>esc</kbd>
        </label>
        <div className="list scroll" ref={list} role="listbox">
          {items.length === 0 && <div className="mp-empty">Nothing matches “{query}”.</div>}
          {items.map((item, i) => {
            const head = item.group !== last ? item.group : null;
            last = item.group;
            return (
              <div key={item.key}>
                {head && <div className="pop-label">{head}</div>}
                <button type="button" role="option" aria-selected={i === index} className={`mi ${i === index ? "act" : ""}`} onMouseMove={() => setIndex(i)} onClick={item.run}>
                  <span className="lbl">{item.label}</span>
                  {item.detail && <span className="d">{item.detail}</span>}
                </button>
              </div>
            );
          })}
        </div>
      </div>
    </div>
  );
}
