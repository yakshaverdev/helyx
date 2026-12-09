import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Archive,
  CircleCheck,
  FileDiff,
  FolderOpen,
  FolderTree,
  GitFork,
  Hammer,
  History,
  Keyboard,
  MessageCircleQuestion,
  Moon,
  PanelLeft,
  Pin,
  Plus,
  Settings,
  Smartphone,
  Square,
  SquareTerminal,
  Sun,
  ArrowRightLeft,
} from "lucide-react";
import { createBridge } from "./lib/bridge";
import type { DesktopState, InteractionMode, MenuId, OrganizeAction, PermissionMode, Thread } from "./lib/types";
import { parseComposerCommand } from "./lib/commands";
import { defaultModel } from "./lib/providers";
import { PromptStash } from "./lib/stash";
import { UndoStack, UNDO_WINDOW_MS, type Undoable } from "./lib/undo";
import { loadPrefs, savePrefs, type Prefs } from "./lib/prefs";
import { createSlotRegistry, applyNewSessionOptions, type ShellApi } from "./shell/slots";
import { codingAgentPlugin } from "./shell/codingAgent";
import { Titlebar } from "./components/Titlebar";
import { Sidebar, type TriageAction } from "./components/Sidebar";
import { ServerGate, WelcomeView } from "./components/WelcomeView";
import { HandoffCard, SideChatCard, TranscriptView } from "./components/TranscriptView";
import { AskCard } from "./components/AskCard";
import { Composer, type ComposerHandle } from "./components/Composer";
import { InspectorDrawer } from "./components/InspectorDrawer";
import { TerminalPane } from "./components/TerminalPane";
import { CommandPalette, type PaletteCommand } from "./components/CommandPalette";
import { SettingsModal, type SettingsTab } from "./components/SettingsModal";
import { Toasts, type Toast } from "./components/Toasts";
import { Spinner, modKey } from "./components/ui";

const slots = createSlotRegistry([codingAgentPlugin]);
const NEW = "new";

const TRIAGE_LABEL: Record<OrganizeAction["action"], string> = {
  pin: "Thread pinned",
  unpin: "Thread unpinned",
  snooze: "Thread snoozed",
  unsnooze: "Snooze ended",
  settle: "Thread settled",
  reopen: "Thread reopened",
  archive: "Thread archived",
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
      return thread.inbox.state === "archived" ? { action: "archive" } : { action: "settle" };
    default:
      return null;
  }
}

function isEditable(el: Element | null): boolean {
  return !!el && (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || (el as HTMLElement).isContentEditable);
}

export function App() {
  const bridge = useMemo(createBridge, []);
  const [state, setState] = useState<DesktopState | null>(null);
  const [prefs, setPrefsState] = useState<Prefs>(loadPrefs);
  const [selected, setSelected] = useState<string | null>(null);
  const [newCwd, setNewCwd] = useState<string | null>(null);
  const [newOptions, setNewOptions] = useState<Record<string, unknown>>({});
  const [newModel, setNewModel] = useState<string | null>(null);
  const [newPermission, setNewPermission] = useState<PermissionMode>(prefs.defaultPermission);
  const [newInteraction, setNewInteraction] = useState<InteractionMode>("default");
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [, setTick] = useState(0);
  const [toasts, setToasts] = useState<Toast[]>([]);
  const [sidebarOpen, setSidebarOpen] = useState(() => window.innerWidth >= 900);
  const [drawer, setDrawer] = useState<string | null>(null);
  const [terminalOpen, setTerminalOpen] = useState(false);
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [settingsTab, setSettingsTab] = useState<SettingsTab | null>(null);
  const [sideChat, setSideChat] = useState<{ question: string; answer: string | null } | null>(null);
  const [handoff, setHandoff] = useState<{ prompt: string; cwd: string; model: string } | null>(null);
  const [recordStart, setRecordStart] = useState<number | null>(null);
  const [diffStat, setDiffStat] = useState<{ added: number; removed: number } | null>(null);
  const stash = useRef(new PromptStash());
  const undo = useRef(new UndoStack());
  const composer = useRef<ComposerHandle>(null);
  const toastId = useRef(0);

  const setPrefs = (p: Prefs) => {
    setPrefsState(p);
    savePrefs(p);
  };

  // State and menu events from the Rust side (or the preview server).
  useEffect(() => {
    let live = true;
    const offs: (() => void)[] = [];
    bridge.getSnapshot().then((s) => live && setState(s));
    bridge.onState((s) => live && setState(s)).then((off) => (live ? offs.push(off) : off()));
    bridge.onMenu((id) => actions.current.menu(id)).then((off) => (live ? offs.push(off) : off()));
    return () => {
      live = false;
      offs.forEach((off) => off());
    };
  }, [bridge]);

  useEffect(() => {
    if (state && newCwd === null) setNewCwd(state.initial_cwd ?? state.recent_projects[0] ?? null);
  }, [state, newCwd]);

  useEffect(() => {
    if (selected) bridge.followSession(selected).catch(() => {});
    setSideChat(null);
    setHandoff(null);
  }, [selected, bridge]);

  useEffect(() => {
    const root = document.documentElement;
    if (prefs.appearance === "system") delete root.dataset.theme;
    else root.dataset.theme = prefs.appearance;
  }, [prefs.appearance]);

  // Voice dictation timer.
  useEffect(() => {
    if (recordStart === null) return;
    const id = setInterval(() => setTick((n) => n + 1), 250);
    return () => clearInterval(id);
  }, [recordStart]);
  const recording = recordStart === null ? null : Date.now() - recordStart;

  const thread = state?.threads.find((t) => t.session === selected) ?? null;
  const view = state?.followed && state.followed.session === selected ? state.followed : null;
  const cwd = thread?.cwd ?? newCwd;
  const draftKey = selected ?? NEW;
  const draft = drafts[draftKey] ?? "";
  const setDraft = useCallback((text: string) => setDrafts((d) => ({ ...d, [draftKey]: text })), [draftKey]);
  const running = !!view?.turn;
  const connected = state?.server.kind === "connected";
  const pickedModel = defaultModel(state?.providers ?? [], newModel ?? prefs.defaultModel);

  // The `+N -M` badge of the titlebar follows the work tree after each turn.
  const turnKey = view ? `${view.session}:${view.turn ? "run" : view.messages.length}` : cwd;
  useEffect(() => {
    if (!cwd || !connected) return setDiffStat(null);
    let live = true;
    bridge.gitDiff(cwd, "uncommitted").then(
      (d) => live && setDiffStat(d.files.reduce((s, f) => ({ added: s.added + (f.added ?? 0), removed: s.removed + (f.removed ?? 0) }), { added: 0, removed: 0 })),
      () => live && setDiffStat(null),
    );
    return () => {
      live = false;
    };
  }, [bridge, cwd, connected, turnKey]);

  const toast = useCallback((message: string, undoable?: Undoable) => {
    const id = ++toastId.current;
    setToasts((all) => [...all.slice(-2), { id, message, undo: undoable }]);
    setTimeout(() => setToasts((all) => all.filter((t) => t.id !== id)), UNDO_WINDOW_MS);
  }, []);

  const fail = (e: unknown) => toast(String(e instanceof Error ? e.message : e));

  const api: ShellApi = {
    bridge,
    thread,
    view,
    cwd,
    cite: (text) => composer.current?.insert(text),
    toast,
  };

  const triage = (t: Thread, action: TriageAction) => {
    if (action.action === "open_in_finder") return void bridge.openInFinder(t.cwd).catch(fail);
    const back = inverse(t, action);
    bridge.organizeSession(t.session, action).then(() => {
      const entry: Undoable | undefined = back ? { label: TRIAGE_LABEL[action.action], undo: () => bridge.organizeSession(t.session, back) } : undefined;
      if (entry) undo.current.push(entry);
      toast(TRIAGE_LABEL[action.action], entry);
      if ((action.action === "settle" || action.action === "archive") && selected === t.session) setSelected(null);
    }, fail);
  };

  const runUndo = (entry: Undoable | undefined) => {
    if (!entry) return toast("Nothing to undo");
    setToasts((all) => all.filter((t) => t.undo !== entry));
    Promise.resolve(entry.undo()).then(() => toast(`Undone: ${entry.label}`), fail);
  };

  const startThread = async (prompt: string) => {
    if (!cwd) return toast("Choose a project folder first");
    if (!pickedModel) return toast("No model is ready");
    const request = applyNewSessionOptions(slots.newSessionOptions, newOptions, {
      cwd,
      prompt,
      model: pickedModel,
      permissionMode: newPermission,
      interactionMode: newInteraction,
      worktree: null,
    });
    try {
      const { session } = await bridge.startSession(request);
      setDrafts((d) => ({ ...d, [NEW]: "" }));
      setNewOptions({});
      setSelected(session);
    } catch (e) {
      fail(e);
    }
  };

  const submit = (text: string, followUp: boolean) => {
    const command = parseComposerCommand(text);
    if (command.kind !== "message" && !selected) return toast("Open a thread to use " + (command.kind === "btw" ? "/btw" : "/handoff"));
    setDraft("");
    if (command.kind === "btw") {
      setSideChat({ question: command.question, answer: null });
      bridge.sendMessage(selected!, command.question, "aside").then((r) => r.kind === "aside" && setSideChat({ question: command.question, answer: r.answer }), fail);
      return;
    }
    if (command.kind === "handoff") {
      bridge.sendMessage(selected!, command.goal, "handoff").then(
        (r) => r.kind === "handoff" && thread && setHandoff({ prompt: r.prompt, cwd: thread.cwd, model: view?.model ?? thread.model }),
        fail,
      );
      return;
    }
    if (!selected) return void startThread(command.text);
    bridge.sendMessage(selected, command.text, running ? (followUp ? "follow_up" : "steer") : "prompt").catch(fail);
  };

  const toggleStash = () => {
    const result = stash.current.toggle(draftKey, draft);
    setDraft(result.draft);
    setTick((n) => n + 1);
    const label = { stashed: "Draft stashed · ⌘S to restore", restored: "Draft restored", swapped: "Draft swapped with the stash", empty: "No stashed draft" }[result.action];
    toast(label);
  };

  const toggleVoice = () => {
    if (recordStart === null) {
      setRecordStart(Date.now());
    } else {
      setRecordStart(null);
      toast("Dictation needs Helyx.Voice; nothing was transcribed");
    }
  };

  const newThread = (worktree = false) => {
    setSelected(null);
    setNewOptions(worktree ? { worktree: true } : {});
    requestAnimationFrame(() => composer.current?.focus());
  };

  const chooseFolder = () => bridge.pickFolder(cwd).then((p) => p && (setNewCwd(p), setSelected(null)), fail);
  const toggleDrawer = (id: string) => setDrawer((d) => (d === id ? null : id));
  const setInteraction = (mode: InteractionMode) => (selected ? bridge.setMode(selected, { interactionMode: mode }).catch(fail) : setNewInteraction(mode));
  const togglePlan = () => setInteraction((view?.interaction_mode ?? newInteraction) === "plan" ? "default" : "plan");
  const sideChatShortcut = () => {
    if (!draft.startsWith("/btw ")) setDraft("/btw " + draft);
    composer.current?.focus();
  };
  const startHandoff = () => {
    if (!handoff || !pickedModel) return;
    bridge
      .startSession({ cwd: handoff.cwd, prompt: handoff.prompt, model: handoff.model, permissionMode: view?.permission_mode ?? newPermission, interactionMode: "default", worktree: null })
      .then(({ session }) => (setHandoff(null), setSelected(session)), fail);
  };

  const triageSelected = (action: OrganizeAction) => thread && triage(thread, action);

  const commands: PaletteCommand[] = [
    { id: "new", label: "New Thread", icon: Plus, shortcut: "⌘N", run: () => newThread() },
    { id: "new_wt", label: "New Worktree Thread", icon: GitFork, shortcut: "⇧⌘N", run: () => newThread(true) },
    { id: "open", label: "Open Project Folder…", icon: FolderOpen, shortcut: "⌘O", run: chooseFolder },
    { id: "diff", label: "Open Diff & Git Drawer", icon: FileDiff, shortcut: "⌘D", run: () => setDrawer("diff") },
    { id: "files", label: "Open Files Drawer", icon: FolderTree, shortcut: "⌘E", run: () => setDrawer("files") },
    { id: "ckpt", label: "Restore Checkpoint…", icon: History, shortcut: "⇧⌘H", run: () => setDrawer("checkpoints") },
    { id: "term", label: "Toggle Terminal", icon: SquareTerminal, shortcut: "⌘J", run: () => setTerminalOpen((o) => !o) },
    { id: "plan", label: "Toggle Plan Mode", icon: Hammer, shortcut: "⇧Tab", run: togglePlan },
    { id: "btw", label: "Side Chat (/btw)", icon: MessageCircleQuestion, shortcut: "⌘/", run: sideChatShortcut },
    { id: "handoff", label: "Handoff Thread", icon: ArrowRightLeft, run: () => (setDraft("/handoff "), composer.current?.focus()) },
    { id: "sidebar", label: "Toggle Sidebar", icon: PanelLeft, shortcut: "⌘B", run: () => setSidebarOpen((o) => !o) },
    ...(thread
      ? [
          { id: "pin", label: thread.inbox.pinned ? "Unpin Thread" : "Pin Thread", icon: Pin, run: () => triageSelected({ action: thread.inbox.pinned ? "unpin" : "pin" }) },
          { id: "settle", label: "Settle Thread", icon: CircleCheck, run: () => triageSelected({ action: "settle" }) },
          { id: "archive", label: "Archive Thread", icon: Archive, run: () => triageSelected({ action: "archive" }) },
          ...(running ? [{ id: "stop", label: "Interrupt Turn", icon: Square, shortcut: "Esc", run: () => bridge.abortTurn(thread.session).catch(fail) }] : []),
        ]
      : []),
    { id: "theme", label: "Toggle Theme", icon: prefs.appearance === "light" ? Moon : Sun, run: () => setPrefs({ ...prefs, appearance: prefs.appearance === "light" ? "dark" : "light" }) },
    { id: "settings", label: "Open Settings", icon: Settings, shortcut: "⌘,", run: () => setSettingsTab("general") },
    { id: "pair", label: "Pair Mobile Device", icon: Smartphone, run: () => setSettingsTab("server") },
    { id: "keys", label: "Keyboard Shortcuts", icon: Keyboard, run: () => setSettingsTab("shortcuts") },
  ];

  const menu = (id: MenuId) => {
    const map: Record<MenuId, () => void> = {
      new_thread: () => newThread(),
      new_worktree_thread: () => newThread(true),
      open_project: chooseFolder,
      settings: () => setSettingsTab("general"),
      providers: () => setSettingsTab("providers"),
      pairing: () => setSettingsTab("server"),
      toggle_sidebar: () => setSidebarOpen((o) => !o),
      group_inbox: () => setPrefs({ ...prefs, grouping: "inbox" }),
      group_projects: () => setPrefs({ ...prefs, grouping: "projects" }),
      diff_drawer: () => toggleDrawer("diff"),
      files_drawer: () => toggleDrawer("files"),
      checkpoints_drawer: () => toggleDrawer("checkpoints"),
      terminal: () => setTerminalOpen((o) => !o),
      command_palette: () => setPaletteOpen(true),
      stash: toggleStash,
      voice: toggleVoice,
      interrupt: () => selected && running && bridge.abortTurn(selected).catch(fail),
      side_chat: sideChatShortcut,
      handoff: () => (setDraft("/handoff "), composer.current?.focus()),
      toggle_plan: togglePlan,
      pin: () => thread && triageSelected({ action: thread.inbox.pinned ? "unpin" : "pin" }),
      settle: () => triageSelected({ action: "settle" }),
      archive: () => triageSelected({ action: "archive" }),
      mark_read: () => triageSelected({ action: "mark_read" }),
      undo: () => runUndo(undo.current.pop()),
      appearance_system: () => setPrefs({ ...prefs, appearance: "system" }),
      appearance_dark: () => setPrefs({ ...prefs, appearance: "dark" }),
      appearance_light: () => setPrefs({ ...prefs, appearance: "light" }),
      shortcuts: () => setSettingsTab("shortcuts"),
    };
    map[id]?.();
  };

  const onKey = (e: KeyboardEvent) => {
    const mod = modKey(e);
    const key = e.key.toLowerCase();
    const editing = isEditable(document.activeElement);
    const inComposer = composer.current?.isFocused() ?? false;
    if (e.key === "Escape") {
      if (paletteOpen) setPaletteOpen(false);
      else if (settingsTab) setSettingsTab(null);
      else if (sideChat) setSideChat(null);
      else if (handoff) setHandoff(null);
      else if (editing) (document.activeElement as HTMLElement).blur();
      else if (drawer && window.innerWidth < 1200) setDrawer(null);
      else if (selected && running) bridge.abortTurn(selected).catch(fail);
      else return;
      e.preventDefault();
      return;
    }
    if (e.key === "Tab" && e.shiftKey && !mod && (inComposer || !editing)) {
      e.preventDefault();
      return togglePlan();
    }
    if (!mod) return;
    const handled = (() => {
      if (key === "k") return setPaletteOpen((o) => !o), true;
      if (key === "n") return newThread(e.shiftKey), true;
      if (key === "b") return setSidebarOpen((o) => !o), true;
      if (key === "d" && e.shiftKey) return toggleVoice(), true;
      if (key === "d") return toggleDrawer("diff"), true;
      if (key === "e") return toggleDrawer("files"), true;
      if (key === "h" && e.shiftKey) return toggleDrawer("checkpoints"), true;
      if (key === "j") return setTerminalOpen((o) => !o), true;
      if (key === ",") return setSettingsTab((t) => (t ? null : "general")), true;
      if (key === "s") return toggleStash(), true;
      if (key === "/") return sideChatShortcut(), true;
      if (key === "o") return chooseFolder(), true;
      if (key === "z" && !e.shiftKey && !editing) return runUndo(undo.current.pop()), true;
      return false;
    })();
    if (handled) e.preventDefault();
  };

  // Global handlers read the newest closures through a ref.
  const actions = useRef({ onKey, menu });
  actions.current = { onKey, menu };
  useEffect(() => {
    const handler = (e: KeyboardEvent) => actions.current.onKey(e);
    window.addEventListener("keydown", handler);
    return () => window.removeEventListener("keydown", handler);
  }, []);

  if (!state) {
    return (
      <div className="app">
        <div className="gate"><div className="gate-splash"><Spinner size={18} /> Loading…</div></div>
      </div>
    );
  }

  const ask = view?.asks[0] ?? null;
  const composerEl = (
    <Composer
      ref={composer}
      draft={draft}
      setDraft={setDraft}
      onSubmit={submit}
      onStop={() => selected && bridge.abortTurn(selected).catch(fail)}
      running={running}
      disabled={!connected || (!selected && !pickedModel)}
      placeholder={!selected ? "Describe the task for a new thread…" : running ? "Steer the running turn, or ⌥↵ to queue a follow-up" : undefined}
      providers={state.providers}
      model={view?.model ?? pickedModel}
      onModel={(m) => (selected ? bridge.setModel(selected, m).catch(fail) : setNewModel(m))}
      permission={view?.permission_mode ?? newPermission}
      onPermission={(m) => (selected ? bridge.setMode(selected, { permissionMode: m }).catch(fail) : setNewPermission(m))}
      interaction={view?.interaction_mode ?? newInteraction}
      onInteraction={setInteraction}
      stashed={stash.current.has(draftKey)}
      onSaveLargePaste={(text) => bridge.saveLargePaste(text)}
      onAttach={() => bridge.pickFiles().then((paths) => paths.length && composer.current?.insert(paths.map((p) => `@${p}`).join(" ") + " "), fail)}
      recording={recording}
      onVoice={toggleVoice}
      controls={slots.composerControls}
      api={api}
      usage={view?.usage}
      queued={view ? view.queue.steers + view.queue.follow_ups : 0}
    />
  );

  const stage = !connected ? (
    <ServerGate state={state} onRetry={() => bridge.getSnapshot().then(setState, fail)} onOpenLog={(p) => bridge.openInFinder(p).catch(fail)} />
  ) : selected ? (
    view ? (
      <div className="thread-stage">
        <TranscriptView view={view} onCite={api.cite} />
        <div className="dock">
          {sideChat && <SideChatCard question={sideChat.question} answer={sideChat.answer} onClose={() => setSideChat(null)} />}
          {handoff && <HandoffCard prompt={handoff.prompt} onStart={startHandoff} onClose={() => setHandoff(null)} onEdit={() => (newThread(), setDrafts((d) => ({ ...d, [NEW]: handoff.prompt })), setHandoff(null))} />}
          {ask && <AskCard key={ask.ask_id} ask={ask} onAnswer={(a) => bridge.answerAsk(view.session, ask.ask_id, a).catch(fail)} />}
          {composerEl}
        </div>
      </div>
    ) : (
      <div className="gate"><div className="gate-splash"><Spinner /> Opening thread…</div></div>
    )
  ) : (
    <WelcomeView
      state={state}
      cwd={newCwd}
      onChooseFolder={chooseFolder}
      onPickRecent={setNewCwd}
      onRecheck={() => bridge.getSnapshot().then(setState, fail)}
      optionSlots={slots.newSessionOptions}
      options={newOptions}
      setOption={(k, v) => setNewOptions((o) => ({ ...o, [k]: v }))}
      composer={composerEl}
    />
  );

  return (
    <div className={`app ${drawer ? "has-drawer" : ""}`}>
      <Titlebar
        preview={bridge.preview}
        sidebarOpen={sidebarOpen}
        onToggleSidebar={() => setSidebarOpen((o) => !o)}
        onNew={() => newThread()}
        thread={thread}
        cwd={cwd}
        onProjectClick={chooseFolder}
        tabs={slots.drawerTabs}
        drawer={drawer}
        onToggleDrawer={toggleDrawer}
        diffStat={diffStat}
        terminalOpen={terminalOpen}
        onToggleTerminal={() => setTerminalOpen((o) => !o)}
      />
      <div className="app-body">
        {sidebarOpen && (
          <Sidebar
            state={state}
            grouping={prefs.grouping}
            setGrouping={(g) => setPrefs({ ...prefs, grouping: g })}
            selected={selected}
            onSelect={setSelected}
            onTriage={triage}
            onSearch={() => setPaletteOpen(true)}
            onOpenProject={chooseFolder}
            onSettings={() => setSettingsTab("general")}
            cardSlots={slots.sessionCard}
            api={api}
          />
        )}
        <main className="stage">
          <div className="stage-main">{stage}</div>
          {terminalOpen && <TerminalPane cwd={cwd} onClose={() => setTerminalOpen(false)} />}
        </main>
        {drawer && <InspectorDrawer tabs={slots.drawerTabs} active={drawer} onTab={setDrawer} onClose={() => setDrawer(null)} api={api} />}
      </div>
      <Toasts
        toasts={toasts}
        onUndo={(t) => {
          if (t.undo && undo.current.remove(t.undo)) runUndo(t.undo);
          setToasts((all) => all.filter((x) => x.id !== t.id));
        }}
        onDismiss={(id) => setToasts((all) => all.filter((t) => t.id !== id))}
      />
      {paletteOpen && <CommandPalette commands={commands} threads={state.threads} bridge={bridge} onOpenThread={setSelected} onClose={() => setPaletteOpen(false)} />}
      {settingsTab && (
        <SettingsModal
          tab={settingsTab}
          setTab={setSettingsTab}
          prefs={prefs}
          setPrefs={setPrefs}
          state={state}
          onOpenLog={() => bridge.openInFinder("~/.helyx/logs").catch(fail)}
          onClose={() => setSettingsTab(null)}
        />
      )}
    </div>
  );
}
