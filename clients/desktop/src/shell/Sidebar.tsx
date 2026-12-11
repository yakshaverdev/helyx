import { useState } from "react";
import { attentionOf, relativeTime, type SidebarSections } from "../lib/attention";
import type { OrganizeAction, Project, Thread } from "../lib/types";
import { Icon } from "./icons";
import type { CommandContribution, FacetFact, StageViewContribution } from "./regions";
import { Dot, IconButton, Menu, Ring, keys, useDismiss } from "./ui";

interface SidebarProps {
  sections: SidebarSections;
  projects: Project[];
  selected: string | null;
  now: number;
  onSelect: (session: string) => void;
  onMark: (thread: Thread, action: OrganizeAction) => void;
  onSearch: () => void;
  /** Starts a thread in a project. */
  onNewIn: (project: string) => void;
  /** The second line of a row: the facets that differ from the default of the group. */
  facetsOf: (thread: Thread) => FacetFact[];
  /** The commands that a product puts in the head. */
  headCommands: CommandContribution[];
  onCommand: (id: string) => void;
  views: { view: StageViewContribution; count: number | null }[];
  openView: string | null;
  onView: (id: string) => void;
}

/** One calm list. It has no mode toggle, no welcome box, and no footer button. */
export function Sidebar(p: SidebarProps) {
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [footOpen, setFootOpen] = useState<Record<string, boolean>>({});
  const s = p.sections;
  const projectName = (id: string | null) => p.projects.find((x) => x.id === id)?.name ?? null;
  const row = (t: Thread, queue = false) => (
    <ThreadRow key={t.session} thread={t} current={p.selected === t.session} now={p.now} project={queue ? projectName(t.project) : null} facets={queue ? [] : p.facetsOf(t)} onSelect={p.onSelect} onMark={p.onMark} />
  );
  const foot: [string, string, Thread[]][] = [
    ["snoozed", "Snoozed", s.snoozed],
    ["settled", "Settled", s.settled],
  ];

  return (
    <aside className="sidebar" aria-label="Threads">
      <div className="sb-head">
        <button type="button" className="search-btn" onClick={p.onSearch}>
          <Icon name="search" />
          <span>Search</span>
          <kbd>{keys("⌘K")}</kbd>
        </button>
        {p.headCommands.map((c) => (
          <IconButton key={c.id} icon={c.icon ?? "plus"} label={c.title} shortcut={c.shortcut} onClick={() => p.onCommand(c.id)} />
        ))}
      </div>
      <div className="sb-list scroll">
        {p.views.length > 0 && (
          <nav className="sb-sec" aria-label="Views">
            {p.views.map(({ view, count }) => (
              <button key={view.id} type="button" className="nav-item" aria-current={p.openView === view.id} onClick={() => p.onView(view.id)}>
                <Icon name={view.icon} />
                {view.title}
                {count !== null && <span className="num">{count}</span>}
              </button>
            ))}
          </nav>
        )}
        {s.needs.length > 0 && (
          <div className="sb-sec">
            <div className="sb-label you">Needs you <span className="num">{s.needs.length}</span></div>
            {s.needs.map((t) => row(t, true))}
          </div>
        )}
        {s.groups.length > 0 && (
          <div className="sb-sec">
            {s.groups.map((g) => {
              const key = g.project?.id ?? "";
              const open = !collapsed[key];
              return (
                <div key={key}>
                  <div className="grp-wrap">
                    <button type="button" className="grp" aria-expanded={open} onClick={() => setCollapsed((c) => ({ ...c, [key]: open }))}>
                      <Icon name="chevR" small className="chev" />
                      <span className="name">{g.project?.name ?? "No project"}</span>
                    </button>
                    {g.project && <IconButton icon="plus" small label={`New thread in ${g.project.name}`} onClick={() => p.onNewIn(g.project!.id)} />}
                  </div>
                  {open && g.threads.map((t) => row(t))}
                </div>
              );
            })}
          </div>
        )}
        {s.working.length > 0 && (
          <div className="sb-sec">
            <div className="sb-label">Working <span className="num">{s.working.length}</span></div>
            {s.working.map((t) => row(t))}
          </div>
        )}
        {s.idle.length > 0 && (
          <div className="sb-sec">
            <div className="sb-label">Idle <span className="num">{s.idle.length}</span></div>
            {s.idle.map((t) => row(t))}
          </div>
        )}
      </div>
      <div className="sb-foot">
        {foot.filter(([, , threads]) => threads.length > 0).map(([key, name, threads]) => (
          <div key={key}>
            <button type="button" className="grp" aria-expanded={!!footOpen[key]} onClick={() => setFootOpen((f) => ({ ...f, [key]: !f[key] }))}>
              <Icon name="chevR" small className="chev" />
              <span className="name">{name}</span>
              <span className="num cnt">{threads.length}</span>
            </button>
            {footOpen[key] && <div className="foot-list scroll">{threads.map((t) => row(t))}</div>}
          </div>
        ))}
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
  /** In the Needs you queue: the project name takes the place of the time. */
  project: string | null;
  facets: FacetFact[];
  onSelect: (session: string) => void;
  onMark: (thread: Thread, action: OrganizeAction) => void;
}

/** A thread row: one line. A second line shows only a facet that differs from the default of its group. */
function ThreadRow({ thread: t, current, now, project, facets, onSelect, onMark }: ThreadRowProps) {
  const [snooze, setSnooze] = useState(false);
  const acts = useDismiss<HTMLSpanElement>(snooze, () => setSnooze(false));
  const attention = attentionOf(t);
  const snoozed = t.inbox.snoozed_until !== null && t.inbox.snoozed_until > now;
  const settled = t.inbox.settled_at !== null || t.inbox.state === "settled";
  const state = attention === "needs" ? ", needs you" : attention === "working" ? ", working" : "";
  const times = snoozeTimes(now);
  return (
    <div className={`row-wrap ${snooze ? "open" : ""}`}>
      <button type="button" className={`row ${facets.length ? "two" : ""} ${t.inbox.unread ? "unread" : ""}`} aria-current={current} onClick={() => onSelect(t.session)}>
        <span className="glyph">{attention === "needs" ? <Dot /> : attention === "working" ? <Ring /> : null}</span>
        <span className="title">
          {t.title}
          <span className="sr">{state}</span>
        </span>
        <span className="meta">
          {project ?? (
            <>
              {t.inbox.pinned && <Icon name="pin" small className="on" />}
              <span className="num">{relativeTime(t.active_at, now)}</span>
            </>
          )}
        </span>
        {facets.length > 0 && (
          <span className="facet">
            {facets.map((f) => (
              <span key={f.key} title={f.label}>
                {f.icon && <Icon name={f.icon} small />}
                {f.value}
              </span>
            ))}
          </span>
        )}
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
