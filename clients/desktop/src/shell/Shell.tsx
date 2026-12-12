// The shell: one product-neutral frame with six named regions. It draws the
// thread list, the transcript, the composer, the asks, and the settings.
// With no product it is the bare shell.

import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import type { Bridge } from "../lib/bridge";
import { attentionOf, formatDuration, sidebarSections } from "../lib/attention";
import { bootParams } from "../lib/boot";
import { addCite, composeMessage, type Cite } from "../lib/cites";
import { parseComposerCommand } from "../lib/commands";
import { defaultModel, effortFor, loadModelMemory, modelCatalog, providerEntries, saveModelMemory, togglePin, touchRecent, withThreadModels, type ModelEntry } from "../lib/models";
import { loadPrefs, readPref, resolveTheme, savePrefs, type Prefs, type ThemePref } from "../lib/prefs";
import { markHealthy } from "../lib/safeMode";
import { matchesShortcut, parseShortcut } from "../lib/shortcuts";
import { PromptStash } from "../lib/stash";
import { assignCheckpoints, foldTurns, type TurnCheckpoint, type TurnView } from "../lib/turns";
import { UNDO_WINDOW_MS, UndoStack, type Undoable } from "../lib/undo";
import type { Checkpoint, DesktopState, MenuId, OrganizeAction, Thread } from "../lib/types";
import { AskCard } from "./AskCard";
import { BrandMark } from "./BrandMark";
import { HandoffCard, SideChatCard } from "./Cards";
import { Composer, type ComposerHandle } from "./Composer";
import { ContextStrip } from "./ContextStrip";
import { InspectorCard, InspectorPane, InspectorProbes, type InspectorRow } from "./Inspector";
import { Palette } from "./Palette";
import { Devices } from "./Devices";
import { RemoteServers } from "./RemoteServers";
import {
  INSPECTOR_ROWS,
  applyStrip,
  createRegistry,
  initialStripValues,
  inspectorBlocks,
  pathOpener,
  prefDefaults,
  rowFacets,
  safely,
  stripModes,
  threadFacts,
  turnFacts,
  visibleCommands,
  type CommandContribution,
  type InspectorSummary,
  type Product,
  type ShellApi,
} from "./regions";
import { Settings } from "./Settings";
import { shellSettings } from "./settingsPages";
import { Sidebar } from "./Sidebar";
import { Titlebar } from "./Titlebar";
import { Toasts, type Toast } from "./Toasts";
import { Transcript } from "./Transcript";
import { Dot, Guard, Ring, copyText, isMac, keys } from "./ui";


const NEW = "new";
const SHELL_NAME = "Helyx";

const MARK_LABEL: Record<OrganizeAction["action"], string> = {
  pin: "Pinned",
  unpin: "Unpinned",
  snooze: "Snoozed",
  unsnooze: "The snooze ended",
  settle: "Settled",
  reopen: "Reopened",
  archive: "Archived",
  mark_read: "Marked as read",
};

function inverse(thread: Thread, action: OrganizeAction): OrganizeAction | null {
  switch (action.action) {
    case "pin":
      return { action: "unpin" };
    case "unpin":
      return { action: "pin" };
    case "snooze":
      return { action: "unsnooze" };
    case "settle":
    case "archive":
      return { action: "reopen" };
    case "reopen":
      return thread.inbox.archived_at !== null ? { action: "archive" } : { action: "settle" };
    default:
      return null;
  }
}

const isEditable = (el: Element | null) => !!el && (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || (el as HTMLElement).isContentEditable);

function useMedia(query: string): boolean {
  const [matches, setMatches] = useState(() => window.matchMedia(query).matches);
  useEffect(() => {
    const media = window.matchMedia(query);
    const onChange = () => setMatches(media.matches);
    media.addEventListener("change", onChange);
    return () => media.removeEventListener("change", onChange);
  }, [query]);
  return matches;
}

interface ShellProps {
  bridge: Bridge;
  /** The products that fill the regions. None: the bare shell. */
  products: Product[];
}

/** Waits for the first snapshot, then draws the frame. */
export function Shell({ bridge, products }: ShellProps) {
  const [snapshot, setSnapshot] = useState<{ state: DesktopState; at: number } | null>(null);
  const menu = useRef<(id: MenuId) => void>(() => {});

  useEffect(() => {
    let live = true;
    const offs: (() => void)[] = [];
    const take = (state: DesktopState) => live && setSnapshot({ state, at: Date.now() });
    bridge.getSnapshot().then(take, () => {});
    bridge.onState(take).then((off) => (live ? offs.push(off) : off()));
    bridge.onMenu((id) => menu.current(id)).then((off) => (live ? offs.push(off) : off()));
    return () => {
      live = false;
      offs.forEach((off) => off());
    };
  }, [bridge]);

  useEffect(() => {
    if (snapshot) safely(() => markHealthy(localStorage), undefined);
  }, [snapshot !== null]);

  if (!snapshot) {
    return (
      <div className="app" data-sb="0">
        <header className="titlebar" data-tauri-drag-region />
        <div className="body"><main className="stage"><div className="gate"><BrandMark size={24} /><span className="move agent"><Ring />Starting</span></div></main></div>
      </div>
    );
  }
  return <Frame bridge={bridge} products={products} state={snapshot.state} receivedAt={snapshot.at} menu={menu} onState={(state) => setSnapshot({ state, at: Date.now() })} />;
}

interface FrameProps extends ShellProps {
  state: DesktopState;
  /** When the snapshot came, in ms. */
  receivedAt: number;
  /** The frame puts its handler of the native menu here. */
  menu: { current: (id: MenuId) => void };
  onState: (state: DesktopState) => void;
}

function Frame({ bridge, products, state, receivedAt, menu, onState }: FrameProps) {
  const registry = useMemo(() => createRegistry(products), [products]);
  const boot = useMemo(() => (bridge.preview ? bootParams(window.location.hash) : {}), [bridge]);

  const [prefs, setPrefs] = useState<Prefs>(() => ({
    ...loadPrefs(),
    ...(boot.theme ? { "appearance.theme": boot.theme } : {}),
    ...(boot.accent ? { "appearance.accent": boot.accent } : {}),
  }));
  const [selected, setSelected] = useState<string | null>(boot.thread ?? null);
  const [stageView, setStageView] = useState<string | null>(null);
  const [strip, setStrip] = useState<Record<string, string> | null>(null);
  const [newModel, setNewModel] = useState<string | null>(null);
  const [newEffort, setNewEffort] = useState<string | null>(null);
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [citesBy, setCitesBy] = useState<Record<string, Cite[]>>({});
  const [toasts, setToasts] = useState<Toast[]>([]);
  /** Null: the sidebar follows the width of the window. */
  const [sidebar, setSidebar] = useState<boolean | null>(null);
  const [cardHidden, setCardHidden] = useState(false);
  const [pane, setPane] = useState<{ id: string; arg?: unknown } | null>(boot.pane ? { id: boot.pane } : null);
  const [palette, setPalette] = useState(boot.open === "palette");
  const [settings, setSettings] = useState<string | null>(boot.open?.startsWith("settings") ? boot.open.split(":")[1] ?? "appearance" : null);
  const [picker, setPicker] = useState(boot.open === "model");
  const [sideChat, setSideChat] = useState<{ question: string; answer: string | null } | null>(null);
  const [handoff, setHandoff] = useState<{ prompt: string; source: string } | null>(null);
  const [stored, setStored] = useState(loadModelMemory);
  const [summaries, setSummaries] = useState<Record<string, InspectorSummary | null>>({});
  const [checkpoints, setCheckpoints] = useState<Checkpoint[]>([]);
  const [restored, setRestored] = useState<string | null>(null);
  const [now, setNow] = useState(Date.now);
  const [, setStashTick] = useState(0);
  const narrow = useMedia("(max-width: 900px)");
  const systemDark = useMedia("(prefers-color-scheme: dark)");

  const stash = useRef(new PromptStash());
  const undo = useRef(new UndoStack());
  const composer = useRef<ComposerHandle>(null);
  const toastId = useRef(0);
  const lastRun = useRef({ id: "", at: 0 });

  useEffect(() => {
    if (selected) bridge.followSession(selected).catch(() => {});
    setSideChat(null);
    setHandoff(null);
    setRestored(null);
  }, [selected, bridge]);

  // --- Derived state ---

  const thread = state.threads.find((t) => t.session === selected) ?? null;
  const view = state.followed && state.followed.session === selected ? state.followed : null;
  const running = !!view?.turn;
  const ask = view?.asks[0] ?? null;
  // While an ask is open the move is yours, also when its turn is open.
  const working = running && !ask;
  const connected = state.server.kind === "connected";
  const draftKey = selected ?? NEW;
  const draft = drafts[draftKey] ?? "";
  const cites = citesBy[draftKey] ?? [];
  const cited = useMemo(() => new Set(cites.map((c) => c.ref)), [cites]);
  const setDraft = useCallback((text: string) => setDrafts((d) => ({ ...d, [draftKey]: text })), [draftKey]);

  const catalog = useMemo(() => modelCatalog(state.providers), [state.providers]);
  const providers = useMemo(() => providerEntries(state.providers), [state.providers]);

  const turns = useMemo(
    () => (view ? foldTurns(view.turn?.partial ? [...view.messages, view.turn.partial] : view.messages, new Set(view.asks.map((a) => a.call_id)), !!view.turn) : []),
    [view],
  );
  const turnCheckpoints = useMemo(() => assignCheckpoints(turns, checkpoints), [turns, checkpoints]);
  const elapsed = view?.turn ? view.turn.elapsed_ms + Math.max(0, now - receivedAt) : 0;

  // The clock: each second while a turn runs, else each half minute for the times of the list.
  useEffect(() => {
    const id = setInterval(() => setNow(Date.now()), running ? 1000 : 30_000);
    return () => clearInterval(id);
  }, [running]);

  // The checkpoints of the thread, again after each turn that ends.
  const finished = turns.filter((t) => !t.open).length;
  useEffect(() => {
    if (!selected || !connected) return setCheckpoints([]);
    let live = true;
    bridge.checkpointsList(selected).then((list) => live && setCheckpoints(list), () => live && setCheckpoints([]));
    return () => {
      live = false;
    };
  }, [bridge, selected, connected, finished]);

  // --- Toasts ---

  const toast = useCallback((message: string, undoable?: Undoable) => {
    const id = ++toastId.current;
    setToasts((all) => [...all.slice(-2), { id, message, undo: undoable }]);
    setTimeout(() => setToasts((all) => all.filter((t) => t.id !== id)), UNDO_WINDOW_MS);
  }, []);
  const fail = useCallback((e: unknown) => toast(String(e instanceof Error ? e.message : e)), [toast]);

  // --- Preferences and settings ---

  const settingsGroups = useMemo(
    () => [
      ...shellSettings({
        state,
        catalog,
        commands: registry.commands,
        preview: bridge.preview,
        copy: (text, done) => copyText(text).then(() => toast(done), fail),
        reveal: (path) => bridge.openInFinder(path).catch(fail),
      }),
      ...registry.settings,
    ],
    [state, catalog, registry, bridge, now, toast, fail],
  );
  const defaults = useMemo(() => prefDefaults(settingsGroups as Parameters<typeof prefDefaults>[0]), [settingsGroups]);
  const pref = useCallback(<T,>(key: string) => readPref<T>(prefs, defaults, key), [prefs, defaults]);
  const setPref = useCallback((key: string, value: unknown) => {
    setPrefs((p) => {
      const next = { ...p, [key]: value };
      savePrefs(next);
      return next;
    });
  }, []);

  const theme = resolveTheme(pref<ThemePref>("appearance.theme"), systemDark);
  const accent = pref<string>("appearance.accent");
  const textSize = pref<string>("appearance.textSize");
  const motion = pref<boolean>("appearance.motion");
  useEffect(() => {
    const root = document.documentElement;
    root.dataset.theme = theme;
    root.dataset.accent = accent;
    root.dataset.text = textSize;
    root.dataset.motion = motion ? "on" : "off";
  }, [theme, accent, textSize, motion]);

  // --- The model and the effort ---

  const modelRef = view?.model ?? thread?.model ?? defaultModel(state.providers, newModel ?? pref<string>("models.default"));
  const model: ModelEntry | null = useMemo(() => {
    if (!modelRef) return null;
    const known = catalog.find((m) => m.ref === modelRef);
    if (known) return known;
    const [provider, ...rest] = modelRef.split("/");
    return { ref: modelRef, name: rest.join("/") || modelRef, provider, providerName: provider, context: null, efforts: [], limited: false };
  }, [catalog, modelRef]);
  const effort = effortFor(model ?? undefined, selected ? view?.effort : newEffort ?? pref<string>("models.effort"));

  // The recent list of the picker: what the person picked, then the models of the threads.
  const memory = useMemo(() => withThreadModels(stored, state.threads), [stored, state.threads]);
  const remember = (next: typeof stored) => {
    setStored(next);
    saveModelMemory(next);
  };
  const pickModel = (m: ModelEntry) => {
    remember(touchRecent(stored, m.ref));
    if (selected) bridge.setModel(selected, m.ref, effortFor(m, effort)).catch(fail);
    else setNewModel(m.ref);
  };
  const pickEffort = (level: string) => {
    if (selected && model) bridge.setModel(selected, model.ref, level).catch(fail);
    else setNewEffort(level);
  };

  // --- The Context strip ---

  const stripCtx = useMemo(() => ({ state, pref }), [state, pref]);
  useEffect(() => {
    if (strip === null) setStrip(initialStripValues(registry, stripCtx));
  }, [stripCtx, strip, registry]);
  const stripValues = strip ?? {};
  const modes = selected ? view?.modes ?? {} : Object.fromEntries(stripModes(registry).flatMap((m) => (stripValues[m.key] ? [[m.key, stripValues[m.key]]] : [])));
  const setMode = (key: string, value: string) => {
    if (selected) bridge.setMode(selected, { [key]: value }).catch(fail);
    else setStrip((s) => ({ ...s, [key]: value }));
  };
  const cycleMode = () => {
    const item = stripModes(registry).find((m) => m.cycle && modes[m.key] !== undefined);
    if (!item) return;
    const at = item.options.findIndex((o) => o.id === modes[item.key]);
    setMode(item.key, item.options[(at + 1) % item.options.length].id);
  };

  // --- Actions ---

  const newThread = (values?: Record<string, string>) => {
    setSelected(null);
    setStageView(null);
    setPane(null);
    setSettings(null);
    setStrip(initialStripValues(registry, stripCtx, { ...values }));
    requestAnimationFrame(() => composer.current?.focus());
  };

  const openThread = (session: string) => {
    setSelected(session);
    setSettings(null);
    setPane(null);
    if (narrow) setSidebar(null);
  };

  const addCiteNow = (cite: Cite) => {
    setCitesBy((all) => ({ ...all, [draftKey]: addCite(all[draftKey] ?? [], cite) }));
    composer.current?.focus();
  };

  const openInspector = (id: string, arg?: unknown) => {
    if (!registry.inspector.some((c) => c.id === id)) return;
    setPane({ id, arg });
    setSettings(null);
    setStageView(null);
  };
  const closePane = () => {
    setPane(null);
    setCardHidden(false);
  };

  const mark = (t: Thread, action: OrganizeAction) => {
    const back = inverse(t, action);
    bridge.organizeSession(t.session, action).then(() => {
      const entry: Undoable | undefined = back ? { label: MARK_LABEL[action.action], undo: () => bridge.organizeSession(t.session, back) } : undefined;
      if (entry) undo.current.push(entry);
      toast(`${MARK_LABEL[action.action]}: ${t.title}`, entry);
      if ((action.action === "settle" || action.action === "archive" || action.action === "snooze") && selected === t.session) setSelected(null);
    }, fail);
  };

  const runUndo = (entry: Undoable | undefined) => {
    if (!entry) return toast("Nothing to undo");
    setToasts((all) => all.filter((t) => t.undo !== entry));
    Promise.resolve(entry.undo()).then(() => toast(`Undone: ${entry.label}`), fail);
  };

  const startThread = async (prompt: string, given?: { model: string; effort: string | null }) => {
    const use = given ?? (model ? { model: model.ref, effort } : null);
    if (!use) return toast("No model is ready. Add a provider in Settings.");
    // The project of the thread is a fact of the shell. A product adds what it needs to it.
    const request = applyStrip(registry, { state, values: stripValues, pref }, { prompt, model: use.model, effort: use.effort, project: stripValues.project ?? null });
    try {
      const { session } = await bridge.startSession(request);
      remember(touchRecent(stored, use.model));
      setDrafts((d) => ({ ...d, [NEW]: "" }));
      setCitesBy((c) => ({ ...c, [NEW]: [] }));
      setSelected(session);
    } catch (e) {
      fail(e);
    }
  };

  const submit = (text: string, followUp: boolean) => {
    const command = parseComposerCommand(text);
    if (command.kind !== "message" && !selected) return toast(`Open a thread to use ${command.kind === "btw" ? "/btw" : "/handoff"}`);
    setDraft("");
    if (command.kind === "btw") {
      setSideChat({ question: command.question, answer: null });
      bridge.sendMessage(selected!, command.question, "aside").then((r) => r.kind === "aside" && setSideChat({ question: command.question, answer: r.answer }), (e) => (setSideChat(null), fail(e)));
      return;
    }
    if (command.kind === "handoff") {
      bridge.sendMessage(selected!, command.goal, "handoff").then((r) => r.kind === "handoff" && setHandoff({ prompt: r.prompt, source: r.source_session }), fail);
      return;
    }
    const message = composeMessage(command.text, cites);
    setCitesBy((c) => ({ ...c, [draftKey]: [] }));
    if (!selected) return void startThread(message);
    bridge.sendMessage(selected, message, running ? (followUp ? "follow_up" : "steer") : "prompt").catch(fail);
  };

  const toggleStash = () => {
    const result = stash.current.toggle(draftKey, draft);
    setDraft(result.draft);
    setStashTick((n) => n + 1);
    toast({ stashed: "The draft is in the stash", restored: "The draft is back", swapped: "The draft and the stash changed places", empty: "The stash is empty" }[result.action]);
  };

  const abort = () => selected && bridge.abortTurn(selected).catch(fail);

  const restore = (turn: TurnView, found: TurnCheckpoint) => {
    if (!selected) return;
    bridge.checkpointsRestore(selected, found.checkpoint.turn_id).then(() => {
      setRestored(found.checkpoint.turn_id);
      toast(`Restored the files to the end of turn ${turn.index}`);
    }, fail);
  };

  const startHandoff = () => {
    if (!handoff || !model) return;
    const prompt = handoff.prompt;
    setHandoff(null);
    void startThread(prompt, { model: model.ref, effort });
  };

  // --- The API that each contribution gets ---

  const runRef = useRef<(id: string) => void>(() => {});
  const api: ShellApi = {
    bridge,
    state,
    thread,
    view,
    turns,
    pref,
    setPref,
    cite: addCiteNow,
    cited,
    toast,
    openInspector,
    newThread,
    setStripValue: (key, value) => setStrip((s) => ({ ...s, [key]: value })),
    openSettings: (page) => setSettings(page ?? "appearance"),
    run: (id) => runRef.current(id),
  };

  // --- The Inspector ---

  const summaryKey = (id: string) => `${selected}:${id}`;
  const onSummary = (id: string, summary: InspectorSummary | null) => setSummaries((all) => ({ ...all, [summaryKey(id)]: summary }));
  const rows: InspectorRow[] = thread
    ? registry.inspector.flatMap((c) => (summaries[summaryKey(c.id)] ? [{ contribution: c, summary: summaries[summaryKey(c.id)]! }] : [])).slice(0, INSPECTOR_ROWS)
    : [];
  const paneContribution = pane && thread ? registry.inspector.find((c) => c.id === pane.id) ?? null : null;
  const opener = pathOpener(registry);
  const hiddenBlocks = useMemo(() => inspectorBlocks(registry), [registry]);
  const openView = registry.stageView.find((v) => v.id === stageView) ?? null;

  // --- Commands ---

  const shellCommands: CommandContribution[] = [
    { id: "thread.new", title: "New thread", shortcut: "⌘N", menu: ["new_thread"], run: () => newThread() },
    { id: "sidebar.toggle", title: "Show or hide the sidebar", shortcut: "⌘B", menu: ["toggle_sidebar"], run: () => toggleSidebar() },
    { id: "inspector.toggle", title: "Show or hide the Inspector", shortcut: "⌘I", when: () => rows.length > 0 || !!paneContribution, run: () => toggleInspector() },
    { id: "settings.open", title: "Settings", shortcut: "⌘,", menu: ["settings"], run: () => setSettings((s) => (s ? null : "appearance")) },
    { id: "settings.providers", title: "Providers and models", menu: ["providers"], run: () => setSettings("providers") },
    { id: "settings.devices", title: "Pair a device", menu: ["pairing"], run: () => setSettings("devices") },
    { id: "settings.shortcuts", title: "Keyboard shortcuts", menu: ["shortcuts"], run: () => setSettings("shortcuts") },
    { id: "draft.stash", title: "Stash or restore the draft", shortcut: "⌘S", menu: ["stash"], run: toggleStash },
    { id: "draft.attach", title: "Attach files", shortcut: "⌥⌘A", run: () => bridge.pickFiles().then((paths) => paths.length && composer.current?.insert(paths.map((p) => `@${p}`).join(" ") + " "), fail) },
    { id: "thread.aside", title: "Side chat (/btw)", shortcut: "⌘/", menu: ["side_chat"], when: () => !!thread, run: () => (draft.startsWith("/btw ") || setDraft("/btw " + draft), composer.current?.focus()) },
    { id: "thread.handoff", title: "Hand off to a new thread (/handoff)", menu: ["handoff"], when: () => !!thread, run: () => (setDraft("/handoff "), composer.current?.focus()) },
    { id: "thread.interrupt", title: "Interrupt the turn", shortcut: "esc", menu: ["interrupt"], when: () => running, run: () => void abort() },
    { id: "thread.pin", title: thread?.inbox.pinned ? "Unpin the thread" : "Pin the thread", shortcut: "⌘P", menu: ["pin"], when: () => !!thread, run: () => thread && mark(thread, { action: thread.inbox.pinned ? "unpin" : "pin" }) },
    { id: "thread.settle", title: "Settle the thread", shortcut: "⇧⌘E", menu: ["settle"], when: () => !!thread, run: () => thread && mark(thread, { action: "settle" }) },
    { id: "thread.archive", title: "Archive the thread", menu: ["archive"], when: () => !!thread, run: () => thread && mark(thread, { action: "archive" }) },
    { id: "thread.read", title: "Mark the thread as read", menu: ["mark_read"], when: () => !!thread?.inbox.unread, run: () => thread && mark(thread, { action: "mark_read" }) },
    { id: "mark.undo", title: "Undo the last mark", shortcut: "⌘Z", menu: ["undo"], run: () => runUndo(undo.current.pop()) },
    { id: "theme.system", title: "Theme: follow the system", menu: ["appearance_system"], run: () => setPref("appearance.theme", "system") },
    { id: "theme.light", title: "Theme: light", menu: ["appearance_light"], run: () => setPref("appearance.theme", "light") },
    { id: "theme.dark", title: "Theme: dark", menu: ["appearance_dark"], run: () => setPref("appearance.theme", "dark") },
  ];
  const commandGroups = visibleCommands({ name: SHELL_NAME, commands: shellCommands }, registry, api);
  const allCommands = commandGroups.flatMap((g) => g.commands);

  const run = (id: string) => {
    // A native menu key and the same key in the web view can come together: run once.
    const at = Date.now();
    if (lastRun.current.id === id && at - lastRun.current.at < 80) return;
    lastRun.current = { id, at };
    const command = allCommands.find((c) => c.id === id);
    if (command) safely(() => command.run(api), undefined);
  };
  runRef.current = run;

  // --- Layout state ---

  const hasRight = !!paneContribution || !!openView;
  const sidebarMode: "1" | "0" | "overlay" = settings ? "1" : narrow && hasRight ? (sidebar ? "overlay" : "0") : sidebar === false ? "0" : "1";
  const toggleSidebar = () => setSidebar(sidebarMode === "0");
  const toggleInspector = () => (paneContribution ? closePane() : setCardHidden((h) => !h));

  // --- Keys and the native menu ---

  const onMenu = (id: MenuId) => {
    if (id === "command_palette") return setPalette(true);
    if (id === "voice") return toast("Dictation is not part of this build");
    if (id === "toggle_plan") return cycleMode();
    const command = allCommands.find((c) => c.menu?.includes(id));
    if (command) run(command.id);
  };

  const onKey = (e: KeyboardEvent) => {
    const editing = isEditable(document.activeElement);
    if (e.key === "Escape") {
      if (palette) setPalette(false);
      else if (settings) setSettings(null);
      else if (sideChat) setSideChat(null);
      else if (handoff) setHandoff(null);
      else if (paneContribution) closePane();
      else if (sidebarMode === "overlay") setSidebar(null);
      else if (ask && view) bridge.answerAsk(view.session, ask.ask_id, null).catch(fail);
      else if (running) void abort();
      else if (editing) (document.activeElement as HTMLElement).blur();
      else return;
      e.preventDefault();
      return;
    }
    const mod = isMac ? e.metaKey : e.ctrlKey;
    if (e.key === "Tab" && e.shiftKey && !mod && (composer.current?.isFocused() || !editing)) {
      if (stripModes(registry).some((m) => m.cycle && modes[m.key] !== undefined)) {
        e.preventDefault();
        cycleMode();
      }
      return;
    }
    if (!mod) return;
    if (e.key.toLowerCase() === "k" && !e.shiftKey && !e.altKey) {
      e.preventDefault();
      return setPalette((o) => !o);
    }
    const hit = allCommands.find((c) => c.shortcut?.includes("⌘") && matchesShortcut(parseShortcut(c.shortcut), e, isMac));
    if (!hit) return;
    // ⌘Z in a text field is the undo of the text.
    if (hit.id === "mark.undo" && editing) return;
    e.preventDefault();
    run(hit.id);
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

  // --- Render ---

  const attention = thread ? (view?.asks.length ? "needs" : running ? "working" : attentionOf(thread)) : "idle";
  const signal: ReactNode =
    attention === "needs" ? (
      <span className="move you"><Dot />Your move</span>
    ) : attention === "working" ? (
      <span className="move agent"><Ring />Working <span className="num">{formatDuration(elapsed)}</span></span>
    ) : null;
  const sendKey = pref<string>("keyboard.send");
  const nowSeconds = Math.floor(now / 1000);

  const composerEl = (compact: boolean) => (
    <Composer
      ref={composer}
      draft={draft}
      setDraft={setDraft}
      cites={cites}
      onCite={addCiteNow}
      onUncite={(ref) => setCitesBy((all) => ({ ...all, [draftKey]: (all[draftKey] ?? []).filter((c) => c.ref !== ref) }))}
      onSubmit={submit}
      onStop={() => void abort()}
      running={working}
      disabled={!connected}
      placeholder={!selected ? "Describe the work" : ask ? "Tell Helyx what to do instead" : running ? "Steer this turn, or queue a follow-up" : "Reply"}
      sendKey={sendKey}
      catalog={catalog}
      providers={providers}
      memory={memory}
      model={model}
      effort={effort}
      onModel={pickModel}
      onEffort={pickEffort}
      onPin={(ref) => remember(togglePin(stored, ref))}
      onProviders={() => setSettings("providers")}
      pickerOpen={picker}
      setPickerOpen={setPicker}
      stashed={stash.current.has(draftKey)}
      queued={view ? view.queue.steers + view.queue.follow_ups : 0}
      usage={view?.usage ?? null}
      onSaveLargePaste={(text) => bridge.saveLargePaste(text)}
      compact={compact}
    />
  );

  const stripEl = (
    <ContextStrip
      registry={registry}
      picking={selected ? null : { ctx: { ...stripCtx, values: stripValues }, set: (key, value) => setStrip((s) => ({ ...s, [key]: value })), run }}
      facts={thread ? threadFacts(registry, thread, state) : []}
      modes={modes}
      onMode={setMode}
      hint={selected ? (working ? "esc interrupts" : `${sendKey === "mod-enter" ? keys("⌘⏎") : "⏎"} sends`) : undefined}
    />
  );

  const threadStage = (compact: boolean) => {
    const card = !compact && !paneContribution && !cardHidden && rows.length > 0;
    return view ? (
      <>
        <Transcript
          session={view.session}
          turns={turns}
          elapsed={elapsed}
          durations={view.durations}
          checkpoints={turnCheckpoints}
          restored={restored}
          onRestore={restore}
          factsOf={(turn) => turnFacts(registry, turn, api)}
          onFact={openInspector}
          onCite={addCiteNow}
          cited={cited}
          onPath={opener ? (path) => openInspector(opener.id, path) : null}
          hiddenBlocks={hiddenBlocks}
          hasCard={card}
        />
        {card && <InspectorCard rows={rows} onOpen={(id) => openInspector(id)} />}
        <div className={`dock ${card ? "has-card" : ""}`}>
          <div className="col">
            {sideChat && <SideChatCard question={sideChat.question} answer={sideChat.answer} onClose={() => setSideChat(null)} />}
            {handoff && <HandoffCard prompt={handoff.prompt} onStart={startHandoff} onClose={() => setHandoff(null)} onEdit={() => (newThread(), setDrafts((d) => ({ ...d, [NEW]: handoff.prompt })))} />}
            {ask && <AskCard key={ask.ask_id} ask={ask} onAnswer={(a) => bridge.answerAsk(view.session, ask.ask_id, a).catch(fail)} />}
            {composerEl(compact)}
            {stripEl}
          </div>
        </div>
      </>
    ) : (
      <div className="gate"><span className="move agent"><Ring />Opening the thread</span></div>
    );
  };

  const newStage = (
    <div className="newstage">
      <div className="dock">
        <div className="col">
          {composerEl(false)}
          {stripEl}
          <div className="strip hints">
            <span><kbd>{sendKey === "mod-enter" ? keys("⌘⏎") : "⏎"}</kbd> send</span>
            <span><kbd>{sendKey === "mod-enter" ? "⏎" : "⇧⏎"}</kbd> new line</span>
            <span><kbd>{keys("⌘K")}</kbd> search and commands</span>
          </div>
        </div>
      </div>
    </div>
  );

  const gate = (
    <div className="gate">
      <BrandMark size={24} />
      {state.server.kind === "error" ? (
        <>
          <p className="gate-title">The server stopped</p>
          <p className="gate-text">{state.server.reason}</p>
          <div className="ask-acts">
            <button type="button" className="btn ink" onClick={() => bridge.getSnapshot().then(onState, fail)}>Try again</button>
            {state.server.log_path && <button type="button" className="btn quiet" onClick={() => bridge.openInFinder((state.server as { log_path: string }).log_path).catch(fail)}>Show the log</button>}
          </div>
        </>
      ) : (
        <span className="move agent"><Ring />{state.server.kind === "reconnecting" ? "Reconnecting to the server" : "Starting the server"}</span>
      )}
    </div>
  );

  const sections = sidebarSections(state.threads, state.projects, nowSeconds);
  const project = thread ? state.projects.find((p) => p.id === thread.project)?.name ?? null : null;
  const title = settings ? "Settings" : openView ? openView.title : thread ? thread.title : selected ? "Thread" : "New thread";
  const View = openView?.component;

  return (
    <div className="app" data-sb={sidebarMode} data-right={hasRight ? "1" : "0"}>
      <Titlebar
        inset={isMac && !bridge.preview}
        plain={!!settings}
        place={!settings && !openView ? project : null}
        title={title}
        signal={!settings && !openView ? signal : null}
        sidebarOpen={sidebarMode !== "0"}
        onToggleSidebar={toggleSidebar}
        onNewThread={() => newThread()}
        inspector={thread && !openView && (rows.length > 0 || paneContribution) ? { open: !!paneContribution || !cardHidden, toggle: toggleInspector } : null}
        onSettings={() => setSettings("appearance")}
      />
      <div className="body">
        {settings ? (
          <Settings
            name={products[0]?.name ?? SHELL_NAME}
            groups={settingsGroups}
            page={settings}
            setPage={setSettings}
            api={{ state, pref, setPref, run }}
            extras={{
              connection: <RemoteServers state={state} bridge={bridge} />,
              // A new key for each server, so the panel asks the active server for its peers.
              devices: <Devices key={serverKey(state)} bridge={bridge} copy={(text, done) => void copyText(text).then(() => toast(done), fail)} />,
            }}
            onClose={() => setSettings(null)}
          />
        ) : (
          <>
            {sidebarMode !== "0" && (
              <Sidebar
                sections={sections}
                projects={state.projects}
                selected={selected}
                now={nowSeconds}
                onSelect={openThread}
                onMark={mark}
                onSearch={() => setPalette(true)}
                onNewIn={(id) => newThread({ project: id })}
                facetsOf={(t) => rowFacets(registry, t, { state, pref })}
                headCommands={allCommands.filter((c) => c.sidebar)}
                onCommand={run}
                views={registry.stageView.map((v) => ({ view: v, count: v.count ? safely(() => v.count!(api), null) : null }))}
                openView={stageView}
                onView={setStageView}
              />
            )}
            <main className="stage">
              {!connected ? gate : View ? <Guard fallback={<div className="gate"><p className="gate-text">This view failed. Your threads are not affected.</p></div>}><View api={api} /></Guard> : selected ? threadStage(false) : newStage}
            </main>
            {connected && openView && (
              <aside className="threaddock" aria-label="Thread">
                <div className="td-head">
                  <b>{thread?.title ?? "New thread"}</b>
                  {attention === "needs" ? <Dot /> : attention === "working" ? <Ring /> : null}
                </div>
                {selected ? threadStage(true) : <><div className="transcript" /><div className="dock"><div className="col">{composerEl(true)}{stripEl}</div></div></>}
              </aside>
            )}
            {connected && !openView && paneContribution && <InspectorPane contribution={paneContribution} arg={pane!.arg} summary={summaries[summaryKey(paneContribution.id)] ?? null} api={api} onClose={closePane} />}
          </>
        )}
      </div>
      {thread && connected && <InspectorProbes contributions={registry.inspector} api={api} onSummary={onSummary} />}
      {palette && (
        <Palette groups={commandGroups} threads={state.threads} projects={state.projects} search={bridge.searchSessions} onCommand={run} onOpenThread={openThread} onClose={() => setPalette(false)} />
      )}
      <Toasts
        toasts={toasts}
        onUndo={(t) => {
          if (t.undo && undo.current.remove(t.undo)) runUndo(t.undo);
          setToasts((all) => all.filter((x) => x.id !== t.id));
        }}
      />
    </div>
  );
}

/** The active server, as a key: `local`, or `paired:` and its name. */
function serverKey(state: DesktopState): string {
  return state.active_server.kind === "local" ? "local" : `paired:${state.active_server.name}`;
}
