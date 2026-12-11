import type { ReactNode } from "react";
import { IconButton } from "./ui";

interface TitlebarProps {
  /** The window controls of macOS sit over the left of the titlebar. */
  inset: boolean;
  /** Settings takes the window: the titlebar shows only its title. */
  plain: boolean;
  /** The quiet part before the title, as the project name. */
  place: string | null;
  title: string;
  /** The whose-move signal of the thread. */
  signal: ReactNode;
  sidebarOpen: boolean;
  onToggleSidebar: () => void;
  onNewThread: () => void;
  /** Null: no Inspector contribution has a value, so no toggle shows. */
  inspector: { open: boolean; toggle: () => void } | null;
  onSettings: () => void;
}

/** The top of the frame: icon buttons and one line that says where you are. It has no labeled toggle and no status text. */
export function Titlebar(p: TitlebarProps) {
  return (
    <header className="titlebar" data-tauri-drag-region>
      <div className="tb-left" data-tauri-drag-region>
        {p.inset && <div className="lights" data-tauri-drag-region aria-hidden />}
        {!p.plain && (
          <>
            <IconButton icon="sidebar" label="Sidebar" shortcut="⌘B" pressed={p.sidebarOpen} onClick={p.onToggleSidebar} />
            <IconButton icon="compose" label="New thread" shortcut="⌘N" onClick={p.onNewThread} />
          </>
        )}
      </div>
      <div className="tb-title" data-tauri-drag-region>
        {p.place && <span className="place" data-tauri-drag-region>{p.place}</span>}
        <span className="t" data-tauri-drag-region>{p.title}</span>
        {p.signal}
      </div>
      <div className="tb-right" data-tauri-drag-region>
        {!p.plain && p.inspector && <IconButton icon="panel" label="Inspector" shortcut="⌘I" pressed={p.inspector.open} onClick={p.inspector.toggle} />}
        {!p.plain && <IconButton icon="sliders" label="Settings" shortcut="⌘," onClick={p.onSettings} />}
      </div>
    </header>
  );
}
