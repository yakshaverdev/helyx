import { GitBranch, PanelLeft, Plus, SquareTerminal } from "lucide-react";
import type { DrawerTabSlot } from "../shell/slots";
import type { Thread } from "../lib/types";
import { basename } from "../lib/inbox";
import { IconButton, isMac } from "./ui";

interface TitlebarProps {
  preview: boolean;
  sidebarOpen: boolean;
  onToggleSidebar: () => void;
  onNew: () => void;
  thread: Thread | null;
  cwd: string | null;
  onProjectClick: () => void;
  tabs: DrawerTabSlot[];
  drawer: string | null;
  onToggleDrawer: (id: string) => void;
  diffStat: { added: number; removed: number } | null;
  terminalOpen: boolean;
  onToggleTerminal: () => void;
}

export const STATUS_LABEL: Record<string, { label: string; tone: string }> = {
  running: { label: "Working", tone: "working" },
  waiting: { label: "Waiting for approval", tone: "waiting" },
  idle: { label: "Idle", tone: "idle" },
  stopped: { label: "Stopped", tone: "idle" },
  settled: { label: "Settled", tone: "idle" },
};

export function threadStatus(thread: Thread) {
  if (thread.inbox.state === "settled") return STATUS_LABEL.settled;
  return STATUS_LABEL[thread.status] ?? STATUS_LABEL.idle;
}

export function Titlebar(p: TitlebarProps) {
  const status = p.thread ? threadStatus(p.thread) : null;
  const branch = p.thread?.branch;
  return (
    <header className="titlebar" data-tauri-drag-region>
      <div className={`traffic-inset ${isMac ? "" : "is-empty"}`} data-tauri-drag-region aria-hidden>
        {isMac && p.preview && (
          <span className="traffic-preview">
            <i /> <i /> <i />
          </span>
        )}
      </div>
      <div className="titlebar-left">
        <IconButton icon={PanelLeft} label="Toggle sidebar" shortcut="⌘B" active={p.sidebarOpen} onClick={p.onToggleSidebar} />
        <IconButton icon={Plus} label="New thread" shortcut="⌘N" onClick={p.onNew} />
        {p.cwd && (
          <button type="button" className="crumb" onClick={p.onProjectClick} title="Switch project">
            <span className="crumb-project">{basename(p.cwd)}</span>
            {branch && (
              <>
                <span className="crumb-sep" aria-hidden>/</span>
                <GitBranch size={12} aria-hidden />
                <span className="crumb-branch mono">{branch}</span>
              </>
            )}
            {p.thread?.worktree && <span className="badge">worktree</span>}
          </button>
        )}
      </div>
      <div className="titlebar-center" data-tauri-drag-region>
        <span className="titlebar-title" data-tauri-drag-region>{p.thread ? p.thread.title : "Helyx Code"}</span>
        {status && <span className={`status-pill tone-${status.tone}`}>{status.label}</span>}
      </div>
      <div className="titlebar-right" role="toolbar" aria-label="Drawers">
        {p.preview && <span className="badge preview-badge" title="Outside Tauri: the app runs on mock data">Preview</span>}
        {p.tabs.map((tab) => {
          const Icon = tab.icon;
          const active = p.drawer === tab.id;
          return (
            <button
              key={tab.id}
              type="button"
              className={`seg-btn ${active ? "is-active" : ""}`}
              aria-pressed={active}
              title={`${tab.label} (${tab.shortcut})`}
              onClick={() => p.onToggleDrawer(tab.id)}
            >
              <Icon size={14} strokeWidth={1.75} aria-hidden />
              <span>{tab.label}</span>
              {tab.id === "diff" && p.diffStat && (p.diffStat.added > 0 || p.diffStat.removed > 0) && (
                <span className="diff-stat mono">
                  <span className="add">+{p.diffStat.added}</span> <span className="del">-{p.diffStat.removed}</span>
                </span>
              )}
            </button>
          );
        })}
        <button
          type="button"
          className={`seg-btn ${p.terminalOpen ? "is-active" : ""}`}
          aria-pressed={p.terminalOpen}
          title="Terminal (⌘J)"
          onClick={p.onToggleTerminal}
        >
          <SquareTerminal size={14} strokeWidth={1.75} aria-hidden />
          <span>Terminal</span>
        </button>
      </div>
    </header>
  );
}
