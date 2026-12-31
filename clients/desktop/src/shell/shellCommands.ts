// The commands of the bare shell, and the keys and the native menu that run
// a command. A product adds its commands through the `commands` region.

import { useEffect, useRef } from "react";
import { matchesShortcut, parseShortcut } from "../lib/shortcuts";
import type { MenuId, OrganizeAction, Thread } from "../lib/types";
import { safely, type CommandContribution, type ShellApi } from "./regions";
import { isMac } from "./ui";

export interface CommandDeps {
  isThreads?: boolean;
  hasSidebar?: boolean;
  connected?: boolean;
  chatEnabled?: boolean;
  chatActive?: boolean;
  toggleChat?: () => void;
  thread: Thread | null;
  running: boolean;
  /** A stage view of a product is open. */
  inView: boolean;
  draft: string;
  setDraft: (text: string) => void;
  focusComposer: () => void;
  newThread: () => void;
  toggleSidebar: () => void;
  toggleInspector: () => void;
  /** Opens a page of Settings. With no page: opens Settings, or closes it. */
  settings: (page?: string) => void;
  /** Enters offline Safe Mode / Recovery. */
  restore?: () => void;
  scheduleDraft: () => void;
  toggleStash: () => void;
  attach: () => void;
  abort: () => void;
  mark: (thread: Thread, action: OrganizeAction) => void;
  undoLast: () => void;
  setPref: (key: string, value: unknown) => void;
}

export function shellCommands(d: CommandDeps): CommandContribution[] {
  const { thread, mark } = d;
  const threadsOn = d.isThreads !== false;
  const sidebarOn = d.hasSidebar ?? threadsOn;
  const chatOn = threadsOn || !!d.chatActive;
  return [
    { id: "thread.new", title: "New thread", shortcut: "⌘N", menu: ["new_thread"], when: () => threadsOn, run: () => d.newThread() },
    { id: "sidebar.toggle", title: "Show or hide the sidebar", shortcut: "⌘B", menu: ["toggle_sidebar"], when: () => sidebarOn, run: () => d.toggleSidebar() },
    { id: "chat.toggle", title: "Show or hide Chat", shortcut: "⌘J", when: () => !threadsOn && !!d.chatEnabled && d.connected !== false, run: () => d.toggleChat?.() },
    { id: "inspector.toggle", title: "Show or hide the Inspector", shortcut: "⌘I", when: () => threadsOn && !!thread && !d.inView, run: () => d.toggleInspector() },
    { id: "settings.open", title: "Settings", shortcut: "⌘,", menu: ["settings"], run: () => d.settings() },
    { id: "settings.plugins", title: "Plugins", run: () => d.settings("plugins") },
    { id: "settings.recovery", title: "Restore / Safe Mode", menu: ["restore"], run: () => (d.restore?.(), d.settings("recovery")) },
    { id: "settings.providers", title: "Providers and models", menu: ["providers"], run: () => d.settings("providers") },
    { id: "settings.servers", title: "Servers and devices", menu: ["pairing"], quickLink: "Pair a remote server", icon: "server", run: () => d.settings("servers") },
    { id: "settings.usage", title: "Usage", run: () => d.settings("usage") },
    { id: "settings.shortcuts", title: "Keyboard shortcuts", menu: ["shortcuts"], run: () => d.settings("desktop") },
    { id: "schedule.open", title: "Scheduled tasks", run: () => d.settings("scheduled") },
    { id: "schedule.draft", title: "Schedule a recurring task", quickLink: "Schedule a recurring task", icon: "clock", when: () => threadsOn, run: () => d.scheduleDraft() },
    { id: "draft.stash", title: "Stash or restore the draft", shortcut: "⌘S", menu: ["stash"], when: () => chatOn, run: d.toggleStash },
    { id: "draft.attach", title: "Attach files", shortcut: "⌥⌘A", menu: ["attach"], when: () => chatOn, run: () => d.attach() },
    { id: "thread.aside", title: "Side chat (/btw)", shortcut: "⌘/", menu: ["side_chat"], when: () => chatOn && !!thread, run: () => (d.draft.startsWith("/btw ") || d.setDraft("/btw " + d.draft), d.focusComposer()) },
    { id: "thread.handoff", title: "Hand off to a new thread (/handoff)", menu: ["handoff"], when: () => chatOn && !!thread, run: () => (d.setDraft("/handoff "), d.focusComposer()) },
    { id: "thread.interrupt", title: "Interrupt the turn", shortcut: "esc", menu: ["interrupt"], when: () => chatOn && d.running, run: () => d.abort() },
    { id: "thread.pin", title: thread?.inbox.pinned ? "Unpin the thread" : "Pin the thread", shortcut: "⌘P", menu: ["pin"], when: () => threadsOn && !!thread, run: () => thread && mark(thread, { action: thread.inbox.pinned ? "unpin" : "pin" }) },
    { id: "thread.settle", title: "Settle the thread", shortcut: "⇧⌘E", menu: ["settle"], when: () => threadsOn && !!thread, run: () => thread && mark(thread, { action: "settle" }) },
    { id: "thread.archive", title: "Archive the thread", menu: ["archive"], when: () => threadsOn && !!thread, run: () => thread && mark(thread, { action: "archive" }) },
    { id: "thread.read", title: "Mark the thread as read", menu: ["mark_read"], when: () => threadsOn && !!thread?.inbox.unread, run: () => thread && mark(thread, { action: "mark_read" }) },
    { id: "mark.undo", title: "Undo the last mark", shortcut: "⌘Z", menu: ["undo"], when: () => threadsOn, run: () => d.undoLast() },
    { id: "theme.system", title: "Theme: follow the system", menu: ["appearance_system"], run: () => d.setPref("appearance.theme", "system") },
    { id: "theme.light", title: "Theme: light", menu: ["appearance_light"], run: () => d.setPref("appearance.theme", "light") },
    { id: "theme.dark", title: "Theme: dark", menu: ["appearance_dark"], run: () => d.setPref("appearance.theme", "dark") },
  ];
}

/** Runs a command by its id. A native menu key and the same key in the web view can come together: it runs once. */
export function useRunner(commands: CommandContribution[], api: ShellApi): (id: string) => void {
  const lastRun = useRef({ id: "", at: 0 });
  return (id) => {
    const at = Date.now();
    if (lastRun.current.id === id && at - lastRun.current.at < 80) return;
    lastRun.current = { id, at };
    const command = commands.find((c) => c.id === id);
    if (command) safely(() => command.run(api), undefined);
  };
}

const isEditable = (el: Element | null) => !!el && (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || (el as HTMLElement).isContentEditable);

export interface KeyDeps {
  commands: CommandContribution[];
  run: (id: string) => void;
  /** What Escape closes or stops, in order: the first layer that is on. */
  escapes: readonly (readonly [on: boolean, close: () => void])[];
  togglePalette: (open?: boolean) => void;
  canCycleMode: boolean;
  cycleMode: () => void;
  composerFocused: () => boolean;
}

/** Listens to the keys of the window, and puts the handler of the native menu in `menu`. */
export function useKeys(menu: { current: (id: MenuId) => void }, d: KeyDeps): void {
  const onMenu = (id: MenuId) => {
    if (id === "command_palette") return d.togglePalette(true);
    if (id === "toggle_plan") return d.cycleMode();
    const command = d.commands.find((c) => c.menu?.includes(id));
    if (command) d.run(command.id);
  };

  const onKey = (e: KeyboardEvent) => {
    const editing = isEditable(document.activeElement);
    if (e.key === "Escape") {
      const layer = d.escapes.find(([on]) => on);
      if (layer) layer[1]();
      else if (editing) (document.activeElement as HTMLElement).blur();
      else return;
      e.preventDefault();
      return;
    }
    const mod = isMac ? e.metaKey : e.ctrlKey;
    if (e.key === "Tab" && e.shiftKey && !mod && (d.composerFocused() || !editing)) {
      if (d.canCycleMode) {
        e.preventDefault();
        d.cycleMode();
      }
      return;
    }
    if (!mod) return;
    if (e.key.toLowerCase() === "k" && !e.shiftKey && !e.altKey) {
      e.preventDefault();
      return d.togglePalette();
    }
    const hit = d.commands.find((c) => c.shortcut?.includes("⌘") && matchesShortcut(parseShortcut(c.shortcut), e, isMac));
    if (!hit) return;
    // ⌘Z in a text field is the undo of the text.
    if (hit.id === "mark.undo" && editing) return;
    e.preventDefault();
    d.run(hit.id);
  };

  // The global handlers read the newest closures through a ref.
  const keyHandler = useRef(onKey);
  keyHandler.current = onKey;
  menu.current = onMenu;
  useEffect(() => {
    const handler = (e: KeyboardEvent) => keyHandler.current(e);
    window.addEventListener("keydown", handler);
    return () => window.removeEventListener("keydown", handler);
  }, []);
}
