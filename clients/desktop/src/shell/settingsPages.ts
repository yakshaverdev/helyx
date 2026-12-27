// The settings pages of the shell, in four groups: Workspace, App, Products,
// and Connections. Each row is one title, one sentence, and one control. A
// product adds its pages to `Products` through the Settings region. With no
// product, that group is not there.

import { billingLabel, providerReasonText } from "../../../shared/models";
import { CODE_FONTS, CODE_SIZE } from "../lib/appearance";
import type { ModelEntry } from "../lib/models";
import { providerName, visibleProviders } from "../lib/models";
import type { DesktopState } from "../lib/types";
import type { IconName } from "./icons";
import type { CommandGroup, SettingsControl, SettingsGroup, StripOption } from "./regions";

/** A control that only a page of the shell uses. */
export type ShellControl =
  | SettingsControl
  | { kind: "stepper"; key: string; default: number; min: number; max: number; unit: string }
  | { kind: "action"; label: string; run: () => void }
  | { kind: "value"; text: string };

export interface ShellRow {
  title: string;
  sentence: string;
  control: ShellControl;
  /** The id of a provider: the row shows its logo before the title. */
  provider?: string;
  /** A small head above the row: the row starts a new part of the page. */
  head?: string;
  /** The id of a part that Settings draws under the row, as the theme previews. */
  slot?: string;
}

export interface ShellPage {
  id: string;
  name: string;
  icon?: IconName;
  lede: string;
  rows: ShellRow[];
}

export interface ShellGroup {
  name: string;
  pages: ShellPage[];
}

export const ACCENTS: StripOption[] = [
  { value: "marigold", label: "Marigold and ultramarine" },
  { value: "violet", label: "Marigold and violet" },
  { value: "azure", label: "Tangerine and azure" },
  { value: "indigo", label: "Citron and indigo" },
];

const KEY_ROWS: [title: string, keys: string, sentence: string][] = [
  ["Search and commands", "⌘K", "Opens the palette from any place."],
  ["Interrupt", "esc", "Closes the top layer first, then interrupts the turn."],
  ["New thread", "⌘N", "Opens the new-thread stage."],
  ["Settings", "⌘,", "Opens and closes this window."],
  ["Sidebar", "⌘B", "Shows or hides the thread list."],
  ["Inspector", "⌘I", "Shows or hides the Inspector of the thread."],
  ["Stash the draft", "⌘S", "Puts the draft away. The same key gets it back."],
  ["Side chat", "⌘/", "Asks a question that does not enter the thread."],
  ["Undo", "⌘Z", "Takes back the last mark for 5 seconds."],
];

interface Input {
  state: DesktopState | null;
  catalog: ModelEntry[];
  /** The settings groups of the products. Their pages go in `Products`. */
  products: SettingsGroup[];
  /** The command groups of the products, for the shortcut rows. */
  commands: CommandGroup[];
  preview: boolean;
  /** This web view can show a notification of the system. */
  notifications: boolean;
  version: string;
  /** True when the active workspace supports drafting scheduled tasks in a thread. */
  canDraftSchedule?: boolean;
  copy: (text: string, done: string) => void;
  reveal: (path: string) => void;
}

export function shellSettings({ state, catalog, products, commands, preview, notifications, version, canDraftSchedule = true, copy, reveal }: Input): ShellGroup[] {
  const efforts = [...new Set(catalog.flatMap((m) => m.efforts))];
  const server = state?.server;
  const active = state?.active_server;

  const providerRows = visibleProviders(state?.providers ?? []).map((p, i): ShellRow => {
    const ready = p.available;
    const billing = billingLabel(p.billing, p.harness);
    const setup = p.setup_command;
    const reasonText = providerReasonText(p.reason, p.harness);
    const countText =
      p.models.length > 0
        ? `${p.models.length} ${p.models.length === 1 ? "model" : "models"}`
        : p.reason === "unavailable"
          ? "Check failed"
          : "Ready";
    const readySentence = [billing + ".", p.limit ? `${p.limit.text}.` : null, p.models.length === 0 ? reasonText : null]
      .filter(Boolean)
      .join(" ");
    const unreadySentence =
      reasonText ??
      (setup ? "Not set up. Run the setup command in a terminal, then start Helyx again." : "Not set up on this server.");
    return {
      head: i === 0 ? "Providers" : undefined,
      provider: p.id,
      title: providerName(p),
      sentence: ready ? readySentence : unreadySentence,
      control: ready
        ? { kind: "value", text: countText }
        : setup
          ? { kind: "action", label: "Copy the setup command", run: () => copy(setup, "The setup command is on the clipboard") }
          : { kind: "value", text: p.reason === "unauthenticated" ? "Sign in required" : "Not available" },
    };
  });

  const connection: ShellRow =
    server?.kind === "error"
      ? {
          title: "Server",
          sentence: server.reason,
          control: server.log_path ? { kind: "action", label: "Show the log", run: () => reveal(server.log_path!) } : { kind: "value", text: "Stopped" },
        }
      : {
          title: "Server",
          sentence:
            active?.kind === "paired"
              ? `The Helyx server ${active.name}${active.address ? ` at ${active.address}` : ""} owns your sessions.`
              : preview
                ? "Browser Preview Mode. An in-memory server with demo data owns the sessions."
                : "The Helyx server on this machine owns your sessions.",
          control: { kind: "value", text: server?.kind === "connected" ? "Connected" : server?.kind === "reconnecting" ? "Reconnecting" : "Starting" },
        };

  const notice = (title: string, sentence: string, key: string, on: boolean): ShellRow =>
    notifications ? { title, sentence, control: { kind: "switch", key, default: on } } : { title, sentence, control: { kind: "value", text: "Not available in this build" } };

  const groups: ShellGroup[] = [
    {
      name: "Workspace",
      pages: [
        // The Usage panel of the shell draws the context and the activity under this page.
        { id: "usage", name: "Usage", icon: "chart", lede: "What the threads of the active server used.", rows: [] },
        {
          id: "scheduled",
          name: "Scheduled",
          icon: "clock",
          lede: "The work that starts at a time, with no person there.",
          rows: [
            {
              title: "Scheduled tasks",
              sentence: "The agent of a thread makes a scheduled task. Ask for one in words, as “Each weekday at 9:00, summarize the open work.”",
              control: !canDraftSchedule
                ? { kind: "value", text: "Managed on server" }
                : { kind: "button", label: "Draft a scheduled task", command: "schedule.draft" },
            },
          ],
        },
        {
          id: "plugins",
          name: "Plugins",
          icon: "plug",
          lede: "Capabilities connected to this app. Secrets stay in secure fields and never enter agent transcripts.",
          rows: [],
        },
      ],
    },
    {
      name: "App",
      pages: [
        {
          id: "appearance",
          name: "Appearance",
          icon: "contrast",
          lede: "How Helyx looks on this device.",
          rows: [
            { title: "Theme", sentence: "System follows the appearance of this device. A click on a preview picks its theme.", slot: "themePreviews", control: { kind: "segmented", key: "appearance.theme", default: "system", options: [{ value: "light", label: "Light" }, { value: "dark", label: "Dark" }, { value: "system", label: "System" }] } },
            { title: "Accent", sentence: "The two inks that show whose move it is: yours, then the agent's.", control: { kind: "swatches", key: "appearance.accent", default: "marigold", options: ACCENTS } },
            { title: "Monospace font", sentence: "The font of code blocks and preformatted text.", control: { kind: "select", key: "appearance.codeFont", default: CODE_FONTS[0].value, options: CODE_FONTS.map((f) => ({ value: f.value, label: f.label })) } },
            { title: "Monospace font size", sentence: "The size of monospaced text in the transcript and Inspector.", control: { kind: "stepper", key: "appearance.codeSize", default: CODE_SIZE.default, min: CODE_SIZE.min, max: CODE_SIZE.max, unit: "px" } },
            { title: "Text size", sentence: "The size of the transcript and the composer.", control: { kind: "select", key: "appearance.textSize", default: "default", options: [{ value: "small", label: "Small" }, { value: "default", label: "Default" }, { value: "large", label: "Large" }] } },
            { title: "Motion", sentence: "State changes move for 120 to 180 ms. Off removes the movement.", control: { kind: "switch", key: "appearance.motion", default: true } },
          ],
        },
        {
          id: "notifications",
          name: "Notifications",
          icon: "bell",
          lede: "When Helyx tells you about a thread while you are in a different window.",
          rows: [
            notice("A thread needs you", "The agent asks a question, or waits for your approval.", "notifications.asks", true),
            notice("A turn ends", "The agent completed its work in a thread that is not open.", "notifications.done", false),
          ],
        },
        {
          id: "desktop",
          name: "Desktop app",
          icon: "monitor",
          lede: "This app on this computer: its version and its keys.",
          rows: [
            { title: "Version", sentence: preview ? "Browser Preview Mode, with demo data." : "The version of this desktop app.", control: { kind: "value", text: version } },
            { title: "Send", sentence: "The other key starts a new line.", control: { kind: "select", key: "keyboard.send", default: "enter", options: [{ value: "enter", label: "Enter" }, { value: "mod-enter", label: "⌘ Enter" }] } },
            ...KEY_ROWS.map(([title, keys, sentence], i): ShellRow => ({ head: i === 0 ? "Keyboard shortcuts" : undefined, title, sentence, control: { kind: "key", keys } })),
            ...commands.flatMap((g) =>
              g.commands.filter((c) => c.shortcut).map((c): ShellRow => ({ title: c.title, sentence: `A command of ${g.name}.`, control: { kind: "key", keys: c.shortcut! } })),
            ),
          ],
        },
        {
          id: "recovery",
          name: "Recovery",
          icon: "restore",
          lede: "Safe mode, offline restore, and recent changes to this app.",
          rows: [],
        },
      ],
    },
    { name: "Products", pages: products.flatMap((g) => g.pages) },
    {
      name: "Connections",
      pages: [
        {
          id: "providers",
          name: "Providers",
          icon: "plug",
          lede: "Where models come from, how each one bills, and the defaults of a new thread. CLI providers manage their own sign-in and billing, which may charge a plan or an API key.",
          rows: [
            {
              title: "Default model",
              sentence: "A new thread starts with this model.",
              control: { kind: "select", key: "models.default", default: "", options: [{ value: "", label: "The first ready model" }, ...catalog.filter((m) => !m.legacy).map((m) => ({ value: m.ref, label: m.name }))] },
            },
            ...(efforts.length
              ? [{ title: "Default thinking level", sentence: "Used when the model has this level. Otherwise the model's default is used.", control: { kind: "select" as const, key: "models.effort", default: "", options: [{ value: "", label: "Model default" }, ...efforts.map((e) => ({ value: e, label: e }))] } }]
              : []),
            ...(providerRows.length ? providerRows : [{ head: "Providers", title: "Providers", sentence: "The server gave no provider.", control: { kind: "value" as const, text: "None" } }]),
          ],
        },
        // The panels of the shell draw the servers, the pairing code, and the paired devices under this page.
        { id: "servers", name: "Servers & Devices", icon: "server", lede: "The Helyx server that owns your sessions, and the phones and computers paired with it.", rows: [connection] },
      ],
    },
  ];
  return groups.filter((g) => g.pages.length > 0);
}
