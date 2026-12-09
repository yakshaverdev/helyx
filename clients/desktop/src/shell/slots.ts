// The 4 extension slots of the bare shell (`docs/features/coding-agent-roadmap.md`):
// session card badges and actions, new-session options, composer bar
// controls, and right drawer tabs. The shell draws universal agent UX; a
// product (the Coding Agent, in `codingAgent.tsx`) fills the slots.

import type { ComponentType } from "react";
import type { LucideIcon } from "lucide-react";
import type { Bridge } from "../lib/bridge";
import type { Undoable } from "../lib/undo";
import type { SessionView, StartRequest, Thread } from "../lib/types";

/** What the shell gives every slot. */
export interface ShellApi {
  bridge: Bridge;
  /** The selected thread; null on the Welcome stage. */
  thread: Thread | null;
  view: SessionView | null;
  /** The project folder of the selected thread or of the Welcome stage. */
  cwd: string | null;
  /** Inserts text into the composer at its cursor. */
  cite: (text: string) => void;
  toast: (message: string, undo?: Undoable) => void;
}

export interface CardBadge {
  label: string;
  tone?: "muted" | "accent" | "waiting" | "success" | "error";
  icon?: LucideIcon;
  mono?: boolean;
  title?: string;
}

export interface CardAction {
  id: string;
  label: string;
  icon: LucideIcon;
  run: (thread: Thread, api: ShellApi) => void;
}

/** Slot 1: badges on a session card, and actions in its menu. */
export interface SessionCardSlot {
  id: string;
  badges?: (thread: Thread) => CardBadge[];
  actions?: CardAction[];
}

export interface NewSessionOptionProps {
  cwd: string | null;
  isGit: boolean;
  options: Record<string, unknown>;
  setOption: (key: string, value: unknown) => void;
}

/** Slot 2: options of a new session, folded into its start request. */
export interface NewSessionOptionSlot {
  id: string;
  render: ComponentType<NewSessionOptionProps>;
  apply: (options: Record<string, unknown>, request: StartRequest) => StartRequest;
}

export interface ComposerControlProps {
  api: ShellApi;
}

/** Slot 3: controls in the composer bar. */
export interface ComposerControlSlot {
  id: string;
  render: ComponentType<ComposerControlProps>;
}

export interface DrawerTabProps {
  api: ShellApi;
}

/** Slot 4: tabs of the right drawer, each with its titlebar toggle. */
export interface DrawerTabSlot {
  id: string;
  label: string;
  icon: LucideIcon;
  /** The shortcut label, as `⌘D`. */
  shortcut: string;
  render: ComponentType<DrawerTabProps>;
}

export interface ShellPlugin {
  id: string;
  sessionCard?: SessionCardSlot[];
  newSessionOptions?: NewSessionOptionSlot[];
  composerControls?: ComposerControlSlot[];
  drawerTabs?: DrawerTabSlot[];
}

export interface SlotRegistry {
  sessionCard: SessionCardSlot[];
  newSessionOptions: NewSessionOptionSlot[];
  composerControls: ComposerControlSlot[];
  drawerTabs: DrawerTabSlot[];
}

export function createSlotRegistry(plugins: ShellPlugin[]): SlotRegistry {
  return {
    sessionCard: plugins.flatMap((p) => p.sessionCard ?? []),
    newSessionOptions: plugins.flatMap((p) => p.newSessionOptions ?? []),
    composerControls: plugins.flatMap((p) => p.composerControls ?? []),
    drawerTabs: plugins.flatMap((p) => p.drawerTabs ?? []),
  };
}

/** Folds every new-session option into the start request. */
export function applyNewSessionOptions(
  slots: NewSessionOptionSlot[],
  options: Record<string, unknown>,
  request: StartRequest,
): StartRequest {
  return slots.reduce((r, slot) => slot.apply(options, r), request);
}
