// The settings groups of the shell: General, Agent, and Server. Each row is
// one title, one sentence, and one control. A product adds one more group
// through the Settings region.

import { relativeTime } from "../lib/attention";
import type { ModelEntry } from "../lib/models";
import { providerName, visibleProviders } from "../lib/models";
import type { DesktopState } from "../lib/types";
import type { CommandGroup, SettingsControl, StripOption } from "./regions";

/** A control that only a page of the shell uses. */
export type ShellControl = SettingsControl | { kind: "action"; label: string; run: () => void } | { kind: "value"; text: string };

export interface ShellRow {
  title: string;
  sentence: string;
  control: ShellControl;
  /** The id of a provider: the row shows its logo before the title. */
  provider?: string;
}

export interface ShellPage {
  id: string;
  name: string;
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
  ["Sidebar", "⌘B", "Shows or hides the thread list."],
  ["Inspector", "⌘I", "Shows or hides the Inspector of the thread."],
  ["Stash the draft", "⌘S", "Puts the draft away. The same key gets it back."],
  ["Side chat", "⌘/", "Asks a question that does not enter the thread."],
  ["Undo", "⌘Z", "Takes back the last mark for 5 seconds."],
];

interface Input {
  state: DesktopState | null;
  catalog: ModelEntry[];
  /** The command groups of the products, for the Shortcuts page. */
  commands: CommandGroup[];
  preview: boolean;
  now: number;
  copy: (text: string, done: string) => void;
  reveal: (path: string) => void;
}

export function shellSettings({ state, catalog, commands, preview, now, copy, reveal }: Input): ShellGroup[] {
  const efforts = [...new Set(catalog.flatMap((m) => m.efforts))];
  const server = state?.server;
  const pairing = state?.pairing ?? null;

  const providerRows = visibleProviders(state?.providers ?? []).map((p): ShellRow => {
    const ready = p.available && p.models.length > 0;
    const billing = p.billing ?? (p.harness ? "Subscription" : "Pay per token");
    const setup = p.setup_command;
    return {
      provider: p.id,
      title: providerName(p),
      sentence: ready ? `${billing}.${p.limit ? ` ${p.limit.text}.` : ""}` : setup ? "Not set up. Run the setup command in a terminal, then start Helyx again." : "Not set up on this server.",
      control: ready
        ? { kind: "value", text: `${p.models.length} ${p.models.length === 1 ? "model" : "models"}` }
        : setup
          ? { kind: "action", label: "Copy the setup command", run: () => copy(setup, "The setup command is on the clipboard") }
          : { kind: "value", text: "Not available" },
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
          sentence: preview ? "Browser Preview Mode. An in-memory server with demo data owns the sessions." : "The Helyx server on this machine owns your sessions.",
          control: { kind: "value", text: server?.kind === "connected" ? "Connected" : server?.kind === "reconnecting" ? "Reconnecting" : "Starting" },
        };

  return [
    {
      name: "General",
      pages: [
        {
          id: "appearance",
          name: "Appearance",
          lede: "How Helyx looks on this device.",
          rows: [
            { title: "Theme", sentence: "System follows the appearance of this device.", control: { kind: "segmented", key: "appearance.theme", default: "system", options: [{ value: "system", label: "System" }, { value: "light", label: "Light" }, { value: "dark", label: "Dark" }] } },
            { title: "Accent", sentence: "The two inks that show whose move it is: yours, then the agent's.", control: { kind: "swatches", key: "appearance.accent", default: "marigold", options: ACCENTS } },
            { title: "Text size", sentence: "The size of the transcript, the composer, and code.", control: { kind: "select", key: "appearance.textSize", default: "default", options: [{ value: "small", label: "Small" }, { value: "default", label: "Default" }, { value: "large", label: "Large" }] } },
            { title: "Motion", sentence: "State changes move for 120 to 180 ms. Off removes the movement.", control: { kind: "switch", key: "appearance.motion", default: true } },
          ],
        },
        {
          id: "shortcuts",
          name: "Shortcuts",
          lede: "The keys that send, search, and interrupt.",
          rows: [
            { title: "Send", sentence: "The other key starts a new line.", control: { kind: "select", key: "keyboard.send", default: "enter", options: [{ value: "enter", label: "Enter" }, { value: "mod-enter", label: "⌘ Enter" }] } },
            ...KEY_ROWS.map(([title, keys, sentence]): ShellRow => ({ title, sentence, control: { kind: "key", keys } })),
            ...commands.flatMap((g) =>
              g.commands.filter((c) => c.shortcut).map((c): ShellRow => ({ title: c.title, sentence: `A command of ${g.name}.`, control: { kind: "key", keys: c.shortcut! } })),
            ),
          ],
        },
      ],
    },
    {
      name: "Agent",
      pages: [
        {
          id: "providers",
          name: "Providers",
          lede: "Where models come from, and how each one bills.",
          rows: providerRows.length ? providerRows : [{ title: "Providers", sentence: "The server gave no provider.", control: { kind: "value", text: "None" } }],
        },
        {
          id: "models",
          name: "Models",
          lede: "The defaults of a new thread.",
          rows: [
            {
              title: "Default model",
              sentence: "A new thread starts with this model.",
              control: { kind: "select", key: "models.default", default: "", options: [{ value: "", label: "The first ready model" }, ...catalog.map((m) => ({ value: m.ref, label: m.name }))] },
            },
            ...(efforts.length
              ? [{ title: "Default effort", sentence: "Used when the model has this level. If not, its highest level is used.", control: { kind: "select" as const, key: "models.effort", default: efforts.includes("High") ? "High" : "", options: [{ value: "", label: "The highest level" }, ...efforts.map((e) => ({ value: e, label: e }))] } }]
              : []),
          ],
        },
      ],
    },
    {
      name: "Server",
      pages: [
        { id: "connection", name: "Connection", lede: "The Helyx server that owns your sessions.", rows: [connection] },
        {
          id: "devices",
          name: "Devices",
          lede: "The phones and computers paired with this server.",
          rows: pairing
            ? [
                { title: "Pair a device", sentence: "Scan the code with the Helyx app, then enter this PIN.", control: { kind: "value", text: pairing.pin } },
                { title: "Pairing link", sentence: "The same link as the code, for a device that cannot scan.", control: { kind: "action", label: "Copy the link", run: () => copy(pairing.link, "The pairing link is on the clipboard") } },
                ...pairing.devices.map((d): ShellRow => ({ title: d.name, sentence: "This device can read and answer your threads.", control: { kind: "value", text: `Paired ${relativeTime(d.paired_at, now)} ago` } })),
              ]
            : [{ title: "Pair a device", sentence: "This server does not offer pairing.", control: { kind: "value", text: "Not available" } }],
        },
      ],
    },
  ];
}
