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
  onToggleSidebar: () => void;
  /** `New thread` is in the sidebar. The titlebar shows it only while the sidebar is closed. */
  onNewThread: () => void;
  /** Null: no thread is open, so no toggle shows. */
  inspector: { open: boolean; toggle: () => void } | null;
}

/** The top of the frame: icon buttons and one line that says where you are. Settings is in the foot of the sidebar. */
export function Titlebar(p: TitlebarProps) {
  return (
    <header className="titlebar" data-tauri-drag-region>
      <div className="tb-left" data-tauri-drag-region>
        {p.inset && <div className="lights" data-tauri-drag-region aria-hidden />}
        <IconButton icon="sidebar" label="Sidebar" shortcut="⌘B" pressed={p.sidebarOpen} onClick={p.onToggleSidebar} />
        {!p.sidebarOpen && <IconButton icon="compose" label="New thread" shortcut="⌘N" onClick={p.onNewThread} />}
      </div>
      <div className="tb-title" data-tauri-drag-region>
        {p.place && <span className="place" data-tauri-drag-region>{p.place}</span>}
        <span className="t" data-tauri-drag-region>{p.title}</span>
        {p.signal}
      </div>
      <div className="tb-right" data-tauri-drag-region>
        {p.inspector && <IconButton icon="panel" label="Inspector" shortcut="⌘I" pressed={p.inspector.open} onClick={p.inspector.toggle} />}
      </div>
    </header>
  );
}
