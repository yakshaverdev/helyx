import type { ReactNode } from "react";
import { IconButton } from "./ui";

interface TitlebarProps {
  /** The window controls of macOS sit over the left of the titlebar. */
  inset: boolean;
  /** The quiet part before the title, as the project name. */
  place: string | null;
  title: string;
  /** The whose-move signal of the thread. */
  signal: ReactNode;
  sidebarOpen: boolean;
  /** Hide sidebar toggle when the shell has no sidebar (0–1 screens in canvas mode). */
  showSidebarToggle?: boolean;
  onToggleSidebar?: () => void;
  /** Back button in canvas mode when the active tab has pushed routes. */
  onBack?: () => void;
  /** `New thread` is in the sidebar. The titlebar shows it only in thread workspace while the sidebar is closed. */
  onNewThread?: () => void;
  /** Settings button in the titlebar when no sidebar is present. */
  onSettings?: () => void;
  /** Toggleable agent chat button in canvas mode. */
  chat?: { open: boolean; toggle: () => void } | null;
  /** Null: no thread is open, so no toggle shows. */
  inspector: { open: boolean; toggle: () => void } | null;
}

/** The top of the frame: minimal icon buttons and one line that says where you are. */
export function Titlebar(p: TitlebarProps) {
  const showSidebar = p.showSidebarToggle !== false && !!p.onToggleSidebar;
  return (
    <header className="titlebar" data-tauri-drag-region>
      <div className="tb-left" data-tauri-drag-region>
        {p.inset && <div className="lights" data-tauri-drag-region aria-hidden />}
        {showSidebar && <IconButton icon="sidebar" label="Sidebar" shortcut="⌘B" pressed={p.sidebarOpen} onClick={p.onToggleSidebar} />}
        {p.onBack && <IconButton icon="chevL" label="Back" onClick={p.onBack} />}
        {!p.sidebarOpen && p.onNewThread && <IconButton icon="compose" label="New thread" shortcut="⌘N" onClick={p.onNewThread} />}
      </div>
      <div className="tb-title" data-tauri-drag-region>
        {p.place && <span className="place" data-tauri-drag-region>{p.place}</span>}
        <span className="t" data-tauri-drag-region>{p.title}</span>
        {p.signal}
      </div>
      <div className="tb-right" data-tauri-drag-region>
        {p.chat && <IconButton icon="aside" label="Chat" shortcut="⌘J" pressed={p.chat.open} onClick={p.chat.toggle} />}
        {p.inspector && <IconButton icon="panel" label="Inspector" shortcut="⌘I" pressed={p.inspector.open} onClick={p.inspector.toggle} />}
        {p.onSettings && <IconButton icon="gear" label="Settings" shortcut="⌘," onClick={p.onSettings} />}
      </div>
    </header>
  );
}
