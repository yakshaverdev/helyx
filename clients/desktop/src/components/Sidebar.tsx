import { useEffect, useState, type MouseEvent } from "react";
import {
  AlarmClock,
  Archive,
  ArchiveRestore,
  CheckCheck,
  ChevronDown,
  ChevronRight,
  CircleCheck,
  Copy,
  FolderOpen,
  FolderPlus,
  Inbox,
  Pin,
  PinOff,
  Search,
  Settings,
  Star,
  type LucideIcon,
} from "lucide-react";
import type { DesktopState, OrganizeAction, Thread } from "../lib/types";
import { basename, inboxSections, projectGroups, relativeTime } from "../lib/inbox";
import type { SessionCardSlot, ShellApi } from "../shell/slots";
import { IconButton, Kbd, StatusDot, copyText, useDismiss, type DotTone } from "./ui";

export type TriageAction = OrganizeAction | { action: "open_in_finder" };

interface SidebarProps {
  state: DesktopState;
  grouping: "inbox" | "projects";
  setGrouping: (g: "inbox" | "projects") => void;
  selected: string | null;
  onSelect: (session: string) => void;
  onTriage: (thread: Thread, action: TriageAction) => void;
  onSearch: () => void;
  onOpenProject: () => void;
  onSettings: () => void;
  cardSlots: SessionCardSlot[];
  api: ShellApi;
}

const nowSeconds = () => Math.floor(Date.now() / 1000);

function tomorrowMorning(): number {
  const d = new Date();
  d.setDate(d.getDate() + 1);
  d.setHours(9, 0, 0, 0);
  return Math.floor(d.getTime() / 1000);
}

function dotTone(t: Thread): DotTone {
  if (t.inbox.state === "waiting") return "waiting";
  if (t.status === "running") return "working";
  if (t.inbox.unread) return "unread";
  return "idle";
}

interface MenuState {
  thread: Thread;
  x: number;
  y: number;
}

export function Sidebar(p: SidebarProps) {
  const [settledOpen, setSettledOpen] = useState(false);
  const [menu, setMenu] = useState<MenuState | null>(null);
  const [now, setNow] = useState(nowSeconds);
  useEffect(() => {
    const id = setInterval(() => setNow(nowSeconds()), 30_000);
    return () => clearInterval(id);
  }, []);

  const openMenu = (thread: Thread, e: MouseEvent) => {
    e.preventDefault();
    setMenu({ thread, x: Math.min(e.clientX, window.innerWidth - 240), y: Math.min(e.clientY, window.innerHeight - 380) });
  };

  const row = (t: Thread) => (
    <ThreadRow
      key={t.session}
      thread={t}
      now={now}
      selected={p.selected === t.session}
      onSelect={() => p.onSelect(t.session)}
      onTriage={(a) => p.onTriage(t, a)}
      onMenu={(e) => openMenu(t, e)}
      cardSlots={p.cardSlots}
    />
  );

  const sections = inboxSections(p.state.threads, now);
  const server = p.state.server;

  return (
    <nav className="sidebar" aria-label="Threads">
      <div className="sidebar-top">
        <button type="button" className="search-trigger" onClick={p.onSearch}>
          <Search size={14} aria-hidden />
          <span>Search…</span>
          <Kbd>⌘K</Kbd>
        </button>
      </div>
      <div className="seg-control" role="tablist" aria-label="Grouping">
        <button role="tab" aria-selected={p.grouping === "inbox"} className={p.grouping === "inbox" ? "is-active" : ""} onClick={() => p.setGrouping("inbox")}>
          <Inbox size={13} aria-hidden /> Inbox
        </button>
        <button role="tab" aria-selected={p.grouping === "projects"} className={p.grouping === "projects" ? "is-active" : ""} onClick={() => p.setGrouping("projects")}>
          <FolderOpen size={13} aria-hidden /> Projects
        </button>
      </div>
      <div className="sidebar-scroll">
        {p.grouping === "inbox" ? (
          <>
            <Section title="Waiting" count={sections.waiting.length} tone="waiting">{sections.waiting.map(row)}</Section>
            <Section title="Pinned" count={sections.pinned.length}>{sections.pinned.map(row)}</Section>
            <Section title="Active" count={sections.active.length} always>{sections.active.length ? sections.active.map(row) : <p className="empty-note">No active threads</p>}</Section>
            {sections.settled.length > 0 && (
              <div className="section">
                <button type="button" className="section-head is-toggle" aria-expanded={settledOpen} onClick={() => setSettledOpen((o) => !o)}>
                  {settledOpen ? <ChevronDown size={12} aria-hidden /> : <ChevronRight size={12} aria-hidden />}
                  <span>Settled</span>
                  <span className="count">{sections.settled.length}</span>
                </button>
                {settledOpen && sections.settled.map(row)}
              </div>
            )}
          </>
        ) : (
          projectGroups(p.state.threads).map((g) => (
            <Section key={g.project} title={basename(g.project)} count={g.threads.length} mono>
              {g.threads.map(row)}
            </Section>
          ))
        )}
      </div>
      <div className="sidebar-footer">
        <button type="button" className="footer-btn" onClick={p.onOpenProject}>
          <FolderPlus size={14} aria-hidden /> Open Project…
        </button>
        <div className="footer-row">
          <span className="conn" title={server.kind === "error" ? server.reason : undefined}>
            <StatusDot tone={server.kind === "connected" ? "success" : server.kind === "error" ? "error" : "waiting"} />
            {server.kind === "connected" ? (server.remote ? `Remote: ${server.remote}` : "Local") : server.kind === "error" ? "Disconnected" : server.kind === "starting" ? "Starting…" : "Reconnecting…"}
          </span>
          <IconButton icon={Settings} label="Settings" shortcut="⌘," onClick={p.onSettings} />
        </div>
      </div>
      {menu && <ContextMenu menu={menu} close={() => setMenu(null)} onTriage={(a) => p.onTriage(menu.thread, a)} slots={p.cardSlots} api={p.api} />}
    </nav>
  );
}

function Section(props: { title: string; count: number; tone?: string; mono?: boolean; always?: boolean; children: React.ReactNode }) {
  if (!props.count && !props.always) return null;
  return (
    <div className="section">
      <div className={`section-head ${props.tone ? "tone-" + props.tone : ""}`}>
        <span className={props.mono ? "mono" : undefined}>{props.title}</span>
        <span className="count">{props.count}</span>
      </div>
      {props.children}
    </div>
  );
}

interface RowProps {
  thread: Thread;
  now: number;
  selected: boolean;
  onSelect: () => void;
  onTriage: (a: TriageAction) => void;
  onMenu: (e: MouseEvent) => void;
  cardSlots: SessionCardSlot[];
}

function ThreadRow({ thread: t, now, selected, onSelect, onTriage, onMenu, cardSlots }: RowProps) {
  const tone = dotTone(t);
  const badges = cardSlots.flatMap((s) => s.badges?.(t) ?? []);
  const settled = t.inbox.state === "settled";
  return (
    <div
      className={`thread-row ${selected ? "is-selected" : ""} ${t.inbox.unread ? "is-unread" : ""}`}
      role="button"
      tabIndex={0}
      aria-current={selected}
      onClick={onSelect}
      onKeyDown={(e) => (e.key === "Enter" || e.key === " ") && (e.preventDefault(), onSelect())}
      onContextMenu={onMenu}
    >
      <div className="row-line1">
        <span className="row-status">
          {t.inbox.pinned && tone === "idle" ? <Star size={11} className="pin-star" aria-label="Pinned" /> : <StatusDot tone={tone} label={tone === "idle" ? undefined : tone} />}
        </span>
        <span className="row-title">{t.title}</span>
        <span className="row-time">{relativeTime(t.active_at, now)}</span>
      </div>
      <div className="row-line2">
        {badges.map((b, i) => {
          const Icon = b.icon;
          return (
            <span key={i} className={`row-badge tone-${b.tone ?? "muted"} ${b.mono ? "mono" : ""}`} title={b.title}>
              {Icon && <Icon size={11} aria-hidden />}
              {b.label}
            </span>
          );
        })}
      </div>
      <div className="row-actions" onClick={(e) => e.stopPropagation()}>
        <IconButton size={14} icon={t.inbox.pinned ? PinOff : Pin} label={t.inbox.pinned ? "Unpin" : "Pin"} onClick={() => onTriage({ action: t.inbox.pinned ? "unpin" : "pin" })} />
        <IconButton size={14} icon={settled ? ArchiveRestore : CircleCheck} label={settled ? "Reopen" : "Settle"} onClick={() => onTriage({ action: settled ? "reopen" : "settle" })} />
        <IconButton size={14} icon={Archive} label="Archive" onClick={() => onTriage({ action: "archive" })} />
      </div>
    </div>
  );
}

interface MenuItem {
  label: string;
  icon: LucideIcon;
  run: () => void;
}

function ContextMenu({ menu, close, onTriage, slots, api }: { menu: MenuState; close: () => void; onTriage: (a: TriageAction) => void; slots: SessionCardSlot[]; api: ShellApi }) {
  const ref = useDismiss(true, close);
  const t = menu.thread;
  const settled = t.inbox.state === "settled";
  const hour = Math.floor(Date.now() / 1000) + 3600;
  const week = Math.floor(Date.now() / 1000) + 7 * 86_400;
  const groups: MenuItem[][] = [
    [
      { label: t.inbox.pinned ? "Unpin" : "Pin", icon: t.inbox.pinned ? PinOff : Pin, run: () => onTriage({ action: t.inbox.pinned ? "unpin" : "pin" }) },
      { label: "Mark as Read", icon: CheckCheck, run: () => onTriage({ action: "mark_read" }) },
    ],
    [
      { label: "Snooze 1 Hour", icon: AlarmClock, run: () => onTriage({ action: "snooze", until: hour }) },
      { label: "Snooze Until Tomorrow", icon: AlarmClock, run: () => onTriage({ action: "snooze", until: tomorrowMorning() }) },
      { label: "Snooze Until Next Week", icon: AlarmClock, run: () => onTriage({ action: "snooze", until: week }) },
    ],
    [
      { label: settled ? "Reopen" : "Settle", icon: settled ? ArchiveRestore : CircleCheck, run: () => onTriage({ action: settled ? "reopen" : "settle" }) },
      { label: "Archive", icon: Archive, run: () => onTriage({ action: "archive" }) },
    ],
    [
      { label: "Open in Finder", icon: FolderOpen, run: () => onTriage({ action: "open_in_finder" }) },
      { label: "Copy Session ID", icon: Copy, run: () => void copyText(t.session).then(() => api.toast("Session ID copied"), () => {}) },
      ...slots.flatMap((s) => s.actions ?? []).map((a) => ({ label: a.label, icon: a.icon, run: () => a.run(t, api) })),
    ],
  ];
  return (
    <div ref={ref} className="context-menu" role="menu" style={{ left: menu.x, top: menu.y }}>
      {groups.map((items, gi) => (
        <div key={gi} className="menu-group">
          {items.map((item) => {
            const Icon = item.icon;
            return (
              <button
                key={item.label}
                type="button"
                role="menuitem"
                className="popover-item"
                onClick={() => {
                  item.run();
                  close();
                }}
              >
                <Icon size={14} aria-hidden />
                <span>{item.label}</span>
              </button>
            );
          })}
        </div>
      ))}
    </div>
  );
}
