import { useState } from "react";
import { attentionOf, hasActivity, relativeTime, statusWord, type SidebarSections } from "../lib/attention";
import type { OrganizeAction, Thread } from "../lib/types";
import { Icon } from "./icons";
import { ProviderIcon, providerOf } from "./providerIcons";
import type { FacetFact, GroupSection, StageViewContribution } from "./regions";
import { ServerMark, ServerMenu, serverName, serverPlace, serverState, type ServerChoice } from "./ServerMenu";
import { Dot, IconButton, Menu, Ring, keys, useDismiss } from "./ui";

interface SidebarProps {
  sections: SidebarSections;
  selected: string | null;
  now: number;
  onSelect: (session: string) => void;
  onMark: (thread: Thread, action: OrganizeAction) => void;
  onNew: () => void;
  onSearch: () => void;
  /** Opens the Scheduled surface. `count` is the number of scheduled tasks, when the shell knows it. */
  scheduled: { count: number | null; open: () => void };
  /** Starts a thread in a group. */
  onNewIn: (project: string) => void;
  /** The facets of a row, from the products. */
  facetsOf: (thread: Thread) => FacetFact[];
  /** The head that a product gives to the thread groups. Null: the bare list. */
  groupSection: GroupSection | null;
  onCommand: (id: string) => void;
  views: { view: StageViewContribution; count: number | null }[];
  openView: string | null;
  onView: (id: string) => void;
  server: ServerChoice;
  onSettings: () => void;
}

/**
 * The sidebar is grounded at its two ends: `New thread` and the nav at the
 * top, the server switcher and Settings at the foot. The thread groups are
 * between them.
 */
export function Sidebar(p: SidebarProps) {
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [linksOpen, setLinksOpen] = useState<Record<string, boolean>>({});
  const [activity, setActivity] = useState(false);
  const [switching, setSwitching] = useState(false);
  const foot = useDismiss<HTMLDivElement>(switching, () => setSwitching(false));
  const s = p.sections;
  const row = (t: Thread) => <ThreadRow key={t.session} thread={t} current={p.selected === t.session} now={p.now} facets={p.facetsOf(t)} onSelect={p.onSelect} onMark={p.onMark} />;
  const links: [string, string, "clock" | "archive", Thread[]][] = [
    ["snoozed", "Snoozed", "clock", s.snoozed],
    ["settled", "Settled", "archive", s.settled],
  ];
  const section = p.groupSection;
  const add = section?.add;
  // The bare shell has no group head: the threads of no project are one plain list.
  const plain = !section && s.groups.length === 1 && s.groups[0].project === null;
  const count = s.groups.reduce((n, g) => n + g.threads.length, 0);

  return (
    <aside className="sidebar" aria-label="Threads">
      <button type="button" className="new-btn" onClick={p.onNew}>
        <Icon name="plus" />
        <span className="grow">New thread</span>
        <kbd>{keys("⌘N")}</kbd>
      </button>
      <nav className="sb-nav" aria-label="Go to">
        <button type="button" className="nav-item" onClick={p.onSearch}>
          <Icon name="search" />
          <span className="grow">Search</span>
          <kbd>{keys("⌘K")}</kbd>
        </button>
        <button type="button" className="nav-item" onClick={p.scheduled.open}>
          <Icon name="clock" />
          <span className="grow">Scheduled</span>
          {!!p.scheduled.count && <span className="badge num">{p.scheduled.count}</span>}
        </button>
        {p.views.map(({ view, count: n }) => (
          <button key={view.id} type="button" className="nav-item" aria-current={p.openView === view.id} onClick={() => p.onView(view.id)}>
            <Icon name={view.icon} />
            <span className="grow">{view.title}</span>
            {n !== null && <span className="badge num">{n}</span>}
          </button>
        ))}
      </nav>

      <div className="sb-list scroll">
        {(section || count > 0) && (
          <div className="sb-label">
            <span className="grow">{section?.label ?? "Threads"}</span>
            <IconButton icon="filter" small label="Activity filter" title="Activity: only the threads that are unread, running, or waiting for you" pressed={activity} onClick={() => setActivity((on) => !on)} />
            {add && <IconButton icon="plus" small label={add.label} onClick={() => p.onCommand(add.command)} />}
          </div>
        )}
        {add && s.groups.every((g) => g.project === null) && (
          <>
            <button type="button" className="add-proj" onClick={() => p.onCommand(add.command)}>
              <Icon name="folderPlus" />
              {add.label}
            </button>
            <p className="sb-hint">{add.hint}</p>
          </>
        )}
        {s.groups.map((g) => {
          const key = g.project?.id ?? "";
          const threads = activity ? g.threads.filter(hasActivity) : g.threads;
          if (plain) return <div key={key}>{threads.length ? threads.map(row) : <p className="grp-none flat">Nothing needs you here.</p>}</div>;
          const open = !collapsed[key];
          return (
            <div key={key} className="grp-wrap">
              <div className="grp-head">
                <button type="button" className="grp" aria-expanded={open} onClick={() => setCollapsed((c) => ({ ...c, [key]: open }))}>
                  <Icon name="chevR" small className="chev" />
                  <span className="name">{g.project?.name ?? "No project"}</span>
                  {threads.length > 0 && <span className="n num">{threads.length}</span>}
                </button>
                {g.project && <IconButton icon="plus" small label={`New thread in ${g.project.name}`} onClick={() => p.onNewIn(g.project!.id)} />}
              </div>
              {open && (threads.length ? threads.map(row) : <p className="grp-none">{activity ? "Nothing needs you here." : "No threads yet."}</p>)}
            </div>
          );
        })}
        {links.some(([, , , threads]) => threads.length > 0) && (
          <div className="sb-links">
            {links.filter(([, , , threads]) => threads.length > 0).map(([key, name, icon, threads]) => (
              <div key={key}>
                <button type="button" className="nav-item" aria-expanded={!!linksOpen[key]} onClick={() => setLinksOpen((f) => ({ ...f, [key]: !f[key] }))}>
                  <Icon name={icon} />
                  <span className="grow">{name}</span>
                  <span className="n num">{threads.length}</span>
                </button>
                {linksOpen[key] && threads.map(row)}
              </div>
            ))}
          </div>
        )}
      </div>

      <div className="sb-foot" ref={foot}>
        <button type="button" className="srv" aria-haspopup="menu" aria-expanded={switching} title="Switch server" onClick={() => setSwitching((o) => !o)}>
          <ServerMark active={p.server.active} status={p.server.status} />
          <span className="tx">
            <span className="nm">{serverName(p.server.active)}</span>
            <span className="q">{serverState(p.server.status)} · {serverPlace(p.server.active)}</span>
          </span>
          <Icon name="sort" small />
        </button>
        <IconButton icon="gear" label="Settings" shortcut="⌘," onClick={p.onSettings} />
        {switching && <ServerMenu choice={p.server} place="up" onClose={() => setSwitching(false)} />}
      </div>
    </aside>
  );
}

function snoozeTimes(now: number): { value: string; label: string; until: number }[] {
  const morning = (days: number) => {
    const d = new Date(now * 1000);
    d.setDate(d.getDate() + days);
    d.setHours(9, 0, 0, 0);
    return Math.floor(d.getTime() / 1000);
  };
  return [
    { value: "hour", label: "For 1 hour", until: now + 3600 },
    { value: "tomorrow", label: "Until tomorrow morning", until: morning(1) },
    { value: "week", label: "Until next week", until: morning(7) },
  ];
}

interface ThreadRowProps {
  thread: Thread;
  current: boolean;
  now: number;
  facets: FacetFact[];
  onSelect: (session: string) => void;
  onMark: (thread: Thread, action: OrganizeAction) => void;
}

const WORD_TONE = { Running: "agent", Waiting: "you", Done: "" } as const;

/**
 * A thread row has two lines. Line 1: the whose-move mark, the title, and the
 * status word, or the time when the thread is still. Line 2: the logo of the
 * provider, the facets of the products, and the time.
 */
function ThreadRow({ thread: t, current, now, facets, onSelect, onMark }: ThreadRowProps) {
  const [snooze, setSnooze] = useState(false);
  const acts = useDismiss<HTMLSpanElement>(snooze, () => setSnooze(false));
  const attention = attentionOf(t);
  const word = statusWord(t);
  const snoozed = t.inbox.snoozed_until !== null && t.inbox.snoozed_until > now;
  const settled = t.inbox.settled_at !== null || t.inbox.state === "settled";
  const times = snoozeTimes(now);
  const time = <span className="num">{relativeTime(t.active_at, now)}</span>;
  return (
    <div className={`row-wrap ${snooze ? "open" : ""}`}>
      <button type="button" className={`row ${t.inbox.unread ? "unread" : ""}`} aria-current={current} onClick={() => onSelect(t.session)}>
        <span className="glyph">{attention === "needs" ? <Dot /> : attention === "working" ? <Ring /> : word === "Done" ? <Icon name="check" small /> : null}</span>
        <span className="title">{t.title}</span>
        <span className={`st ${word ? WORD_TONE[word] : ""}`}>{word ?? time}</span>
        <span className="sub">
          <ProviderIcon id={providerOf(t.model)} />
          {facets.map((f) => (
            <span key={f.key} className={`facet ${f.mono ? "mono" : ""}`} title={f.label}>
              {f.value}
            </span>
          ))}
          <span className="grow" />
          {t.inbox.pinned && <Icon name="pin" small className="on" />}
          {word && time}
        </span>
      </button>
      <span className="row-acts" ref={acts}>
        <IconButton icon="pin" small label={t.inbox.pinned ? "Unpin" : "Pin"} pressed={t.inbox.pinned} onClick={() => onMark(t, { action: t.inbox.pinned ? "unpin" : "pin" })} />
        {snoozed ? (
          <IconButton icon="clock" small label="End the snooze" pressed onClick={() => onMark(t, { action: "unsnooze" })} />
        ) : (
          <IconButton icon="clock" small label="Snooze" aria-expanded={snooze} onClick={() => setSnooze((o) => !o)} />
        )}
        {settled ? (
          <IconButton icon="settle" small label="Reopen" pressed onClick={() => onMark(t, { action: "reopen" })} />
        ) : (
          <IconButton icon="settle" small label="Settle" shortcut="⇧⌘E" onClick={() => onMark(t, { action: "settle" })} />
        )}
        {snooze && (
          <Menu
            label="Snooze"
            place="down right"
            items={times.map((x) => ({ value: x.value, label: x.label }))}
            onPick={(v) => (setSnooze(false), onMark(t, { action: "snooze", until: times.find((x) => x.value === v)!.until }))}
          />
        )}
      </span>
    </div>
  );
}
