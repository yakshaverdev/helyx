// The shell: one product-neutral frame with six named regions. It draws the
// sidebar, the new-thread hero, the transcript, the composer with its target
// strip, the asks, the Inspector rail, and the Settings modal. With no
// product it is the bare shell. The frame puts the parts together; each part
// that owns state is a hook in `src/shell/`.

import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import type { ChangesClient } from "../../../shared/changes";
import {
  canGoBackScreen,
  currentScreenRoute,
  initialScreenNav,
  openScreenRoute,
  popScreenRoute,
  reconcileScreenNav,
  screenRouteKey,
  selectScreenTab,
  type ScreenParams,
} from "../../../shared/screenNav";
import { version } from "../../package.json";
import type { Bridge } from "../lib/bridge";
import { attentionOf, formatDuration, sidebarSections } from "../lib/attention";
import { bootParams } from "../lib/boot";
import type { Cite } from "../lib/cites";
import { BUILTIN_SLASH_COMMANDS, commandScopeOf, fetchSlashCommands, mergeSlashCommands, type SlashCommand } from "../lib/commands";
import { formatContext, modelCatalog, providerEntries, unknownModel } from "../lib/models";
import type { ThemePref } from "../lib/prefs";
import { HEALTHY_DELAY_MS, markHealthy } from "../lib/safeMode";
import { foldTurns, type TurnView } from "../lib/turns";
import { contextUse, sessionUse, weekUse } from "../lib/usage";
import type { DesktopState, MenuId } from "../lib/types";
import { AskCard } from "./AskCard";
import { BrandMark } from "./BrandMark";
import { HandoffCard, SideChatCard } from "./Cards";
import { Composer, type ComposerHandle } from "./Composer";
import { ModeTrigger, TargetStrip } from "./ContextStrip";
import { Devices } from "./Devices";
import { Icon } from "./icons";
import { PluginSettings } from "./PluginSettings";
import { RecoveryPanel } from "./RecoveryPanel";
import { ServerMark, ServerMenu, serverName, serverPlace, serverState, type ServerChoice } from "./ServerMenu";
import { shellCommands, useKeys, useRunner } from "./shellCommands";
import { BlankCanvas, Hero, ServerGate } from "./Stages";
import { useDrafts } from "./useDrafts";
import { useInspector } from "./useInspector";
import { useMarks } from "./useMarks";
import { useMedia } from "./useMedia";
import { useModelChoice } from "./useModelChoice";
import { usePrefs } from "./usePrefs";
import { useSend } from "./useSend";
import { useTargetStrip } from "./useTargetStrip";
import { useToasts } from "./useToasts";
import { InspectorPane, InspectorProbes, InspectorRail } from "./Inspector";
import { Palette } from "./Palette";
import { RemoteServers } from "./RemoteServers";
import { applyStrip, createRegistry, inspectorBlocks, pathOpener, rowFacets, safely, threadFacts, turnFacts, visibleCommands, type OpenChatOptions, type Product, type ShellApi, type TurnFoot } from "./regions";
import { Settings } from "./Settings";
import { Sidebar } from "./Sidebar";
import { ThemePreviews } from "./ThemePreviews";
import { Titlebar } from "./Titlebar";
import { Toasts } from "./Toasts";
import { Transcript } from "./Transcript";
import { Usage } from "./Usage";
import { Dot, Guard, IconButton, Ring, copyText, isMac, useDismiss } from "./ui";

const NEW = "new";
const SHELL_NAME = "Helyx";
/** The heading of the new-thread stage of the bare shell. */
const HEADING = "What should we work on?";
/** The draft that the Scheduled surface gives to a new thread. */
const SCHEDULE_DRAFT = "Schedule a recurring task: ";

export interface ShellUiBanner {
  kind: "trust" | "error";
  message: string;
  actionLabel?: string;
  onAction?: () => void;
}

interface ShellProps {
  bridge: Bridge;
  /** Optional shared `changes.wait` client per connection (created by `App`). */
  changes?: ChangesClient;
  /** The products that fill the regions. None: the bare shell. */
  products: Product[];
  /** Changes whenever a dynamically loaded product UI bundle swaps so error guards reset. */
  bundleKey?: string | null;
  /** Optional status/action banner (e.g. remote UI trust prompt or UI build error). */
  uiBanner?: ShellUiBanner | null;
  /** True when booted into Safe Mode (product layer paused, repair chat kept, data safe). */
  safeMode?: boolean;
  /** Optional diagnostic reason shown in the Safe Mode banner (e.g. server last_error). */
  safeModeReason?: string | null;
  /** Optional Settings page to open immediately (e.g. `"recovery"` after native Restore). */
  initialSettings?: string | null;
  onEnterSafeMode?: () => void;
  onLeaveSafeMode?: () => void;
}

/** Waits for the first snapshot, then draws the frame. */
export function Shell({
  bridge,
  changes,
  products,
  bundleKey = null,
  uiBanner = null,
  safeMode = false,
  safeModeReason = null,
  initialSettings = null,
  onEnterSafeMode,
  onLeaveSafeMode,
}: ShellProps) {
  const [snapshot, setSnapshot] = useState<{ state: DesktopState; at: number } | null>(null);
  const menu = useRef<(id: MenuId) => void>(() => {});

  useEffect(() => {
    let live = true;
    let retries = 0;
    let retry: ReturnType<typeof setTimeout> | null = null;
    const offs: (() => void)[] = [];
    const take = (state: DesktopState) => live && setSnapshot({ state, at: Date.now() });
    const watchState = (refresh: boolean) => {
      bridge.onState(take).then(
        (off) => {
          if (!live) return off();
          offs.push(off);
          if (refresh) bridge.getSnapshot().then(take, () => {});
        },
        () => {
          if (live && retries < 5) {
            retries += 1;
            retry = setTimeout(() => { retry = null; watchState(true); }, 1_000);
          }
        },
      );
    };
    bridge.getSnapshot().then(take, () => {});
    watchState(false);
    bridge.onMenu((id) => menu.current(id)).then((off) => (live ? offs.push(off) : off()), () => {});
    return () => {
      live = false;
      if (retry !== null) clearTimeout(retry);
      offs.forEach((off) => off());
    };
  }, [bridge]);

  const hasSnapshot = snapshot !== null;
  useEffect(() => {
    if (!hasSnapshot || safeMode) return;
    const timer = setTimeout(() => safely(() => markHealthy(localStorage), undefined), HEALTHY_DELAY_MS);
    return () => clearTimeout(timer);
  }, [hasSnapshot, safeMode]);

  if (!snapshot) {
    if (safeMode) {
      const appName = products[0]?.name ?? SHELL_NAME;
      return (
        <div className="app" data-sb="0" data-right="0" data-workspace="threads">
          <Titlebar inset={isMac && !bridge.preview} place={null} title="Recovery" signal={null} sidebarOpen={false} showSidebarToggle={false} inspector={null} />
          <div className="safe-bar" role="status">
            <span>{appName} is resting. Your data is safe.</span>
            <div className="safe-bar-acts">
              {onLeaveSafeMode && (
                <button type="button" className="btn ink" onClick={onLeaveSafeMode}>
                  Resume full app
                </button>
              )}
            </div>
          </div>
          <div className="body">
            <main className="stage">
              <div className="canvas-empty">
                <BrandMark size={32} tone="brand" />
                <h1>Recovery</h1>
                <RecoveryPanel
                  safeMode={true}
                  onEnterSafeMode={() => onEnterSafeMode?.()}
                  onLeaveSafeMode={() => onLeaveSafeMode?.()}
                />
              </div>
            </main>
          </div>
        </div>
      );
    }
    return (
      <div className="app" data-sb="0">
        <header className="titlebar" data-tauri-drag-region />
        <div className="body"><main className="stage"><div className="gate"><BrandMark size={24} /><span className="move agent"><Ring />Starting</span></div></main></div>
      </div>
    );
  }
  return (
    <Frame
      key={JSON.stringify(snapshot.state.active_server)}
      bridge={bridge}
      changes={changes}
      products={products}
      bundleKey={bundleKey}
      uiBanner={uiBanner}
      state={snapshot.state}
      receivedAt={snapshot.at}
      menu={menu}
      onState={(state) => setSnapshot({ state, at: Date.now() })}
      safeMode={safeMode}
      safeModeReason={safeModeReason}
      initialSettings={initialSettings}
      onEnterSafeMode={onEnterSafeMode}
      onLeaveSafeMode={onLeaveSafeMode}
    />
  );
}

interface FrameProps extends ShellProps {
  state: DesktopState;
  /** When the snapshot came, in ms. */
  receivedAt: number;
  /** The frame puts its handler of the native menu here. */
  menu: { current: (id: MenuId) => void };
  onState: (state: DesktopState) => void;
}

/** The frame of the app for one snapshot. `Shell` draws it. A test draws it to markup. */
export function Frame({
  bridge,
  changes,
  products,
  bundleKey = null,
  uiBanner = null,
  state,
  receivedAt,
  menu,
  onState,
  safeMode = false,
  safeModeReason = null,
  initialSettings = null,
  onEnterSafeMode,
  onLeaveSafeMode,
}: FrameProps) {
  const registry = useMemo(() => createRegistry(products), [products]);
  const boot = useMemo(() => (bridge.preview ? bootParams(window.location.hash) : {}), [bridge]);
  // Safe Mode always keeps the built-in thread workspace so the user can repair the app.
  const isThreads = safeMode || registry.workspace === "threads";

  const visibleScreens = useMemo(() => registry.screens.filter((s) => !s.hidden), [registry.screens]);
  const tabIds = useMemo(() => visibleScreens.map((s) => s.id), [visibleScreens]);
  const allScreenIds = useMemo(() => registry.screens.map((s) => s.id), [registry.screens]);
  const tabIdsKey = tabIds.join("\u0000");
  const allScreenIdsKey = allScreenIds.join("\u0000");

  const [selected, setSelected] = useState<string | null>(boot.thread ?? null);
  const [stageView, setStageView] = useState<string | null>(null);
  const [rawScreenNav, setScreenNav] = useState(() => initialScreenNav(tabIds[0] ?? null));
  const screenNav = useMemo(
    () => reconcileScreenNav(rawScreenNav, tabIds, allScreenIds),
    [rawScreenNav, tabIds, allScreenIds],
  );
  useEffect(() => {
    // Skip persisting empty screen lists when no product is loaded (transient disconnect/reload),
    // while still reconciling when a loaded product intentionally removes all screens.
    if (products.length === 0) return;
    setScreenNav((prev) => reconcileScreenNav(prev, tabIds, allScreenIds));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [products.length, tabIdsKey, allScreenIdsKey]);
  const [chatOpen, setChatOpen] = useState(false);
  const [followError, setFollowError] = useState<string | null>(null);
  const [followNonce, setFollowNonce] = useState(0);
  /** Null: the sidebar follows the width of the window. */
  const [sidebar, setSidebar] = useState<boolean | null>(null);
  const [palette, setPalette] = useState(boot.open === "palette");
  const [settings, setSettings] = useState<string | null>(
    initialSettings ?? (boot.open?.startsWith("settings") ? boot.open.split(":")[1] ?? "appearance" : null),
  );
  const [picker, setPicker] = useState(boot.open === "model");
  const [now, setNow] = useState(Date.now);
  const [, setProductRev] = useState(0);
  const notifyProduct = useCallback(() => setProductRev((n) => n + 1), []);
  const narrow = useMedia("(max-width: 900px)");
  /** At 1100 px or less, the window has no room for the Inspector rail. */
  const tight = useMedia("(max-width: 1100px)");
  const composer = useRef<ComposerHandle>(null);

  // --- Derived state ---

  const thread = state.threads.find((t) => t.session === selected) ?? null;
  const view = state.followed && state.followed.session === selected ? state.followed : null;
  const running = !!view?.turn;
  const ask = view?.asks[0] ?? null;
  // While an ask is open the move is yours, also when its turn is open.
  const working = running && !ask;
  const connected = state.server.kind === "connected";
  const shellServerId =
    state.active_server.kind === "paired"
      ? `paired:${state.active_server.name}:${state.active_server.address}:${state.active_server.pin ?? ""}`
      : `local:${state.data_dir ?? ""}`;
  const [connectedServerId, setConnectedServerId] = useState<string | null>(
    connected ? shellServerId : null,
  );
  useEffect(() => {
    if (connected) {
      setConnectedServerId(shellServerId);
    } else if (connectedServerId !== null && connectedServerId !== shellServerId) {
      setConnectedServerId(null);
    }
  }, [connected, shellServerId, connectedServerId]);
  const keepCanvasMounted = connected || connectedServerId === shellServerId;

  const catalog = useMemo(() => modelCatalog(state.providers), [state.providers]);
  const providers = useMemo(() => providerEntries(state.providers), [state.providers]);

  const turns = useMemo(
    () =>
      view
        ? foldTurns(
            view.turn?.partial ? [...view.messages, view.turn.partial] : view.messages,
            new Set(view.asks.map((a) => a.call_id)),
            !!view.turn,
            view.tool_progress,
          )
        : [],
    [view],
  );
  const elapsed = view?.turn ? view.turn.elapsed_ms + Math.max(0, now - receivedAt) : 0;

  // The clock: each second while a turn runs, else each half minute for the times of the list.
  useEffect(() => {
    const id = setInterval(() => setNow(Date.now()), running ? 1000 : 30_000);
    return () => clearInterval(id);
  }, [running]);

  // --- The parts that own state ---

  const { toasts, toast, fail, dropToasts, runAction } = useToasts();

  useEffect(() => {
    setFollowError(null);
    if (!selected) return;
    let cancelled = false;
    bridge.followSession(selected).catch((e) => {
      if (cancelled) return;
      setFollowError(String(e instanceof Error ? e.message : e));
      fail(e);
    });
    return () => {
      cancelled = true;
    };
  }, [selected, bridge, followNonce, fail]);

  const { mark, undoLast } = useMarks({ bridge, selected, deselect: () => setSelected(null), toast, dropToasts, fail });
  const { pref, setPref, settingsGroups } = usePrefs({ boot, bridge, state, catalog, registry, isThreads, selected, toast, fail });
  const { model, effort, memory, pickModel, pickEffort, pin } = useModelChoice({ bridge, state, catalog, selected, thread, view, pref, fail });
  const strip = useTargetStrip({ bridge, registry, state, pref, selected, view, fail });
  const { modes, setMode } = strip;
  const drafts = useDrafts(selected ?? NEW, toast);
  const { draft, setDraft, cited } = drafts;
  const send = useSend({ bridge, registry, state, pref, selected, setSelected, running, model, effort, stripValues: strip.values, drafts, toast, fail });
  const { sideChat, handoff, abort } = send;
  const inspector = useInspector({ registry, selected, thread, connected, bootPane: boot.pane });

  // Slash commands and skills for `/` autocomplete: refresh when folder, provider, or turn settles.
  const commandScope = useMemo(() => {
    const req = applyStrip(registry, { state, values: strip.values, pref }, { prompt: "", model: model?.ref ?? "", effort, project: strip.values.project || null });
    return commandScopeOf(state, thread, req);
  }, [thread, registry, state, strip.values, pref, model?.ref, effort]);
  const activeProvider = model?.provider ?? null;
  const commandScopeKey = `${commandScope ?? ""}\0${activeProvider ?? ""}`;
  const prevCommandKey = useRef(commandScopeKey);
  const [remoteCommands, setRemoteCommands] = useState<SlashCommand[]>([]);

  useEffect(() => {
    if (!connected) {
      setRemoteCommands([]);
      return;
    }
    if (prevCommandKey.current !== commandScopeKey) {
      prevCommandKey.current = commandScopeKey;
      setRemoteCommands([]);
    }
    if (running) return;
    let cancelled = false;
    void fetchSlashCommands(bridge, commandScope, activeProvider).then((list) => {
      if (!cancelled) setRemoteCommands(list);
    });
    return () => {
      cancelled = true;
    };
  }, [bridge, connected, commandScope, activeProvider, commandScopeKey, running]);

  const slashCommands = useMemo(
    () => mergeSlashCommands(selected ? BUILTIN_SLASH_COMMANDS : [], remoteCommands),
    [selected, remoteCommands],
  );

  // --- Actions ---

  const newThread = (values?: Record<string, string>) => {
    setSelected(null);
    setStageView(null);
    inspector.close();
    setSettings(null);
    strip.reset(values);
    requestAnimationFrame(() => composer.current?.focus());
  };

  const openThread = (session: string) => {
    setSelected(session);
    setSettings(null);
    inspector.close();
    if (narrow) setSidebar(null);
  };

  const addCiteNow = (cite: Cite) => {
    drafts.cite(cite);
    composer.current?.focus();
  };

  const openInspector = (id: string, arg?: unknown) => {
    if (!inspector.open(id, arg)) return;
    setSettings(null);
    setStageView(null);
  };

  const chatEnabled = registry.chat;

  const activeFollowError =
    followError ?? (state.follow_error && state.follow_error.session === selected ? state.follow_error.message : null);

  const toggleChat = () => {
    const next = !chatOpen;
    setChatOpen(next);
    if (next) {
      if (activeFollowError && selected) setFollowNonce((n) => n + 1);
      requestAnimationFrame(() => composer.current?.focus());
    }
  };

  const openScreen = (id: string, params?: ScreenParams) => {
    if (!allScreenIds.includes(id)) return;
    setScreenNav((prev) => openScreenRoute(reconcileScreenNav(prev, tabIds, allScreenIds), id, tabIds, params, allScreenIds));
    setSettings(null);
  };

  const selectTab = (id: string) => {
    setScreenNav((prev) => selectScreenTab(reconcileScreenNav(prev, tabIds, allScreenIds), id, tabIds));
    setSettings(null);
  };

  const goBack = () => {
    setScreenNav((prev) => popScreenRoute(reconcileScreenNav(prev, tabIds, allScreenIds)));
  };

  const openChat = (opts?: OpenChatOptions) => {
    if (!isThreads && !chatEnabled) return;
    if (!isThreads) setChatOpen(true);
    setSettings(null);
    setStageView(null);
    const activeSession = opts?.newThread ? null : selected;
    if (opts?.newThread) {
      setSelected(null);
      inspector.close();
      strip.reset();
      drafts.clearCites(NEW);
    } else if (activeFollowError && activeSession) {
      setFollowNonce((n) => n + 1);
    }
    if (typeof opts?.prompt === "string") {
      drafts.editDraft(activeSession ?? NEW, (text) => text || opts.prompt!);
    }
    requestAnimationFrame(() => composer.current?.focus());
  };

  // --- The API that each contribution gets ---

  const runRef = useRef<(id: string) => void>(() => {});
  const openScreenRef = useRef(openScreen);
  openScreenRef.current = openScreen;
  const goBackRef = useRef(goBack);
  goBackRef.current = goBack;
  const openChatRef = useRef(openChat);
  openChatRef.current = openChat;
  const activeRoute = currentScreenRoute(screenNav);
  const canGoBack = canGoBackScreen(screenNav);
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
    openScreen: (id, params) => openScreenRef.current(id, params),
    goBack: () => goBackRef.current(),
    canGoBack,
    route: activeRoute,
    subscribeChanges: (topics, listener) => changes?.subscribe(topics, listener) ?? (() => {}),
    openChat: (opts) => openChatRef.current(opts),
    openInspector,
    newThread,
    setStripValue: strip.setValue,
    openSettings: (page) => setSettings(page ?? "appearance"),
    run: (id) => runRef.current(id),
  };

  const opener = pathOpener(registry);
  const hiddenBlocks = useMemo(() => inspectorBlocks(registry), [registry]);
  const openView = registry.stageView.find((v) => v.id === stageView) ?? null;
  const activeScreen =
    (activeRoute ? registry.screens.find((s) => s.id === activeRoute.screen) : null) ??
    visibleScreens[0] ??
    null;

  // --- Layout state ---

  // In canvas mode (0–1 screens): no sidebar at all. 2+ visible screens earn a screen nav sidebar.
  // In threads mode (opt-in thread-centric products): full thread sidebar + Inspector.
  const hasScreenNav = !isThreads && visibleScreens.length >= 2;
  const showCanvasChat = !isThreads && chatEnabled && chatOpen && connected;
  const chatVisible = isThreads || showCanvasChat;
  const inThread = isThreads && !!thread && connected && !openView;
  const showPane = inThread && !!inspector.pane;
  const showRail = inThread && !showPane && inspector.railOn && !tight;
  const hasRight = showPane || showRail || (isThreads && !!openView) || showCanvasChat;
  const sidebarMode: "1" | "0" | "overlay" = !isThreads && !hasScreenNav
    ? "0"
    : narrow && (showPane || !!openView || showCanvasChat)
      ? (sidebar ? "overlay" : "0")
      : sidebar === false
        ? "0"
        : "1";
  const toggleSidebar = () => setSidebar(sidebarMode === "0");

  // --- Commands, keys, and the native menu ---

  const commandGroups = visibleCommands(
    {
      name: SHELL_NAME,
      commands: shellCommands({
        isThreads,
        hasSidebar: isThreads || hasScreenNav,
        connected,
        chatEnabled,
        chatActive: showCanvasChat,
        toggleChat,
        thread,
        running,
        inView: !!openView,
        draft,
        setDraft,
        focusComposer: () => composer.current?.focus(),
        newThread: () => newThread(),
        toggleSidebar,
        toggleInspector: inspector.toggle,
        settings: (page) => setSettings(page ?? ((s) => (s ? null : "appearance"))),
        restore: onEnterSafeMode,
        scheduleDraft: () => (newThread(), drafts.editDraft(NEW, (text) => text || SCHEDULE_DRAFT)),
        toggleStash: drafts.toggleStash,
        attach: () => void bridge.pickFiles().then((paths) => paths.length && composer.current?.insert(paths.map((p) => `@${p}`).join(" ") + " "), fail),
        abort: () => void abort(),
        mark,
        undoLast,
        setPref,
      }),
    },
    registry,
    api,
  );
  const allCommands = commandGroups.flatMap((g) => g.commands);
  const run = useRunner(allCommands, api);
  runRef.current = run;

  useKeys(menu, {
    commands: allCommands,
    run,
    escapes: [
      [palette, () => setPalette(false)],
      [chatVisible && !!sideChat, send.closeSideChat],
      [chatVisible && !!handoff, send.closeHandoff],
      [!!inspector.pane, inspector.close],
      [sidebarMode === "overlay", () => setSidebar(null)],
      [chatVisible && !!ask && !!view, () => void bridge.answerAsk(view!.session, ask!.ask_id, null).catch(fail)],
      [chatVisible && running, () => void abort()],
      [showCanvasChat, () => setChatOpen(false)],
    ],
    togglePalette: (open) => setPalette(open ?? ((o) => !o)),
    canCycleMode: strip.canCycle,
    cycleMode: strip.cycleMode,
    composerFocused: () => !!composer.current?.isFocused(),
  });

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
  const context = contextUse(view?.usage);

  const server: ServerChoice = {
    active: state.active_server,
    paired: state.paired_servers,
    status: state.server,
    onSelect: (target) => void bridge.selectServer(target).catch(fail),
    onPair: () => setSettings("servers"),
  };

  const targetStrip = (
    <TargetStrip
      registry={registry}
      server={server}
      picking={selected ? null : { ctx: { ...strip.ctx, values: strip.values }, set: strip.setValue, run }}
      facts={thread ? threadFacts(registry, thread, state) : []}
      modes={modes}
      onMode={setMode}
      meter={selected && context ? `${context.percent}% of ${formatContext(context.window)}` : null}
    />
  );

  const composerEl = (hero: boolean) => (
    <Composer
      ref={composer}
      draft={draft}
      setDraft={setDraft}
      cites={drafts.cites}
      onCite={addCiteNow}
      onUncite={drafts.uncite}
      onSubmit={send.submit}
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
      onPin={pin}
      onProviders={() => setSettings("providers")}
      pickerOpen={picker}
      setPickerOpen={setPicker}
      stashed={drafts.stashed}
      queued={view ? view.queue.steers + view.queue.follow_ups : 0}
      onSaveLargePaste={(text) => bridge.saveLargePaste(text)}
      onAttach={() => run("draft.attach")}
      elevated={strip.elevated}
      pickerFoot={strip.footModes.map((mode) => <ModeTrigger key={mode.key} item={mode} modes={modes} onMode={setMode} className="perm" />)}
      tray={targetStrip}
      commands={slashCommands}
      hero={hero}
    />
  );

  const footOf = useCallback(
    (turn: TurnView) =>
      inspector.feet.map(({ id, foot }) => (
        <Guard key={`${bundleKey ?? "static"}:${id}`} silent>
          <TurnFootPart foot={foot} turn={turn} />
        </Guard>
      )),
    [inspector.feet, bundleKey],
  );

  const threadStage = activeFollowError ? (
    <div className="gate">
      <span>Could not open the thread: {activeFollowError}</span>
      <button type="button" className="btn quiet" onClick={() => setFollowNonce((n) => n + 1)}>
        Try again
      </button>
    </div>
  ) : view ? (
    <>
      <Transcript
        session={view.session}
        turns={turns}
        elapsed={elapsed}
        durations={view.durations}
        factsOf={(turn) => turnFacts(registry, turn, api)}
        onFact={openInspector}
        footOf={footOf}
        onCite={addCiteNow}
        cited={cited}
        onPath={opener ? (path) => openInspector(opener.id, path) : null}
        hiddenBlocks={hiddenBlocks}
      />
      <div className="dock">
        <div className="col">
          {sideChat && <SideChatCard question={sideChat.question} answer={sideChat.answer} onClose={send.closeSideChat} />}
          {handoff && <HandoffCard prompt={handoff.prompt} onStart={send.startHandoff} onClose={send.closeHandoff} onEdit={() => (newThread(), drafts.editDraft(NEW, () => handoff.prompt))} />}
          {ask && <AskCard key={ask.ask_id} ask={ask} onAnswer={(a) => bridge.answerAsk(view.session, ask.ask_id, a).catch(fail)} />}
          {composerEl(false)}
        </div>
      </div>
    </>
  ) : (
    <div className="gate"><span className="move agent"><Ring />Opening the thread</span></div>
  );

  // A product command comes before a shell command.
  const quickLinks = [...commandGroups.slice(1), ...commandGroups.slice(0, 1)].flatMap((g) => g.commands).filter((c) => c.quickLink);
  const hero = <Hero heading={registry.heading ?? HEADING} composer={composerEl(true)} links={quickLinks} onRun={run} />;
  const gate = <ServerGate server={state.server} onRetry={() => bridge.getSnapshot().then(onState, fail)} onShowLog={(path) => bridge.openInFinder(path).catch(fail)} />;

  const chatThreads = useMemo(
    () =>
      showCanvasChat
        ? state.threads.filter(
            (t) =>
              (t.parent?.kind !== "child" && t.inbox.state !== "archived" && t.inbox.archived_at === null) ||
              t.session === selected,
          )
        : [],
    [showCanvasChat, state.threads, selected],
  );
  const sections = isThreads ? sidebarSections(state.threads, state.projects, nowSeconds) : null;
  const project = thread ? state.projects.find((p) => p.id === thread.project)?.name ?? null : null;
  const appName = products[0]?.name ?? SHELL_NAME;
  const title = !isThreads
    ? activeScreen?.title ?? appName
    : openView
      ? openView.title
      : thread
        ? thread.title
        : selected
          ? "Thread"
          : "New thread";
  const View = openView?.component;
  const ScreenComp = activeScreen?.component;
  const openRecovery = () => setSettings("recovery");

  return (
    <div className="app" data-sb={sidebarMode} data-right={hasRight ? "1" : "0"} data-workspace={isThreads ? "threads" : "canvas"}>
      <Titlebar
        inset={isMac && !bridge.preview}
        place={isThreads && !openView ? project : null}
        title={title}
        signal={isThreads && !openView ? signal : null}
        sidebarOpen={sidebarMode !== "0"}
        showSidebarToggle={isThreads || hasScreenNav}
        onToggleSidebar={isThreads || hasScreenNav ? toggleSidebar : undefined}
        onBack={!isThreads && canGoBack ? goBack : undefined}
        onNewThread={isThreads ? () => newThread() : undefined}
        onSettings={!isThreads && !hasScreenNav ? () => setSettings("appearance") : undefined}
        chat={!isThreads && chatEnabled && connected ? { open: chatOpen, toggle: toggleChat } : null}
        inspector={inThread && (!tight || showPane) ? { open: showPane || showRail, toggle: inspector.toggle } : null}
      />
      {safeMode && (
        <div className="safe-bar" role="status">
          <span>
            {appName} is resting. Your data is safe.
            {safeModeReason ? ` (${safeModeReason})` : ""}
          </span>
          <div className="safe-bar-acts">
            <button type="button" className="btn quiet" onClick={openRecovery}>
              Recovery
            </button>
            {onLeaveSafeMode && (
              <button type="button" className="btn ink" onClick={onLeaveSafeMode}>
                Resume full app
              </button>
            )}
          </div>
        </div>
      )}
      {!safeMode && uiBanner && (
        <div className="safe-bar" role="status">
          <span>{uiBanner.message}</span>
          {uiBanner.actionLabel && uiBanner.onAction && (
            <div className="safe-bar-acts">
              <button type="button" className="btn ink" onClick={uiBanner.onAction}>
                {uiBanner.actionLabel}
              </button>
            </div>
          )}
        </div>
      )}
      <div className="body">
        {isThreads && sidebarMode !== "0" && sections && (
          <Sidebar
            sections={sections}
            selected={selected}
            now={nowSeconds}
            onSelect={openThread}
            onMark={mark}
            onNew={() => newThread()}
            onSearch={() => setPalette(true)}
            scheduled={{ count: null, open: () => setSettings("scheduled") }}
            onNewIn={(id) => newThread({ project: id })}
            facetsOf={(t) => rowFacets(registry, t, { state, pref })}
            groupSection={registry.threadGroups}
            onCommand={run}
            views={registry.stageView.map((v) => ({ view: v, count: v.count ? safely(() => v.count!(api), null) : null }))}
            openView={stageView}
            onView={setStageView}
            server={server}
            onSettings={() => setSettings("appearance")}
          />
        )}
        {hasScreenNav && sidebarMode !== "0" && (
          <ScreenNavSidebar
            screens={visibleScreens}
            activeId={screenNav.activeTabId}
            api={api}
            server={server}
            onSelect={selectTab}
            onSettings={() => setSettings("appearance")}
          />
        )}
        <main className="stage">
          {!connected && gate}
          {!isThreads && keepCanvasMounted && ScreenComp && activeScreen ? (
            <div
              style={connected ? { display: "contents" } : { display: "none" }}
              hidden={!connected}
              aria-hidden={!connected || undefined}
            >
              <Guard
                key={`${bundleKey ?? "static"}:${screenRouteKey(screenNav)}`}
                name={activeScreen.title}
                onSafeMode={onEnterSafeMode}
                onFix={openRecovery}
              >
                <ScreenComp api={api} />
              </Guard>
            </div>
          ) : connected ? (
            !isThreads ? (
              <BlankCanvas name={appName} onSettings={() => setSettings("appearance")} />
            ) : View ? (
              <Guard key={`${bundleKey ?? "static"}:${openView!.id}`} name={openView!.title} onSafeMode={onEnterSafeMode} onFix={openRecovery}>
                <View api={api} />
              </Guard>
            ) : selected ? (
              threadStage
            ) : (
              hero
            )
          ) : null}
        </main>
        {showCanvasChat && (
          <aside className="threaddock" aria-label="Chat">
            <div className="td-head">
              {chatThreads.length > 0 ? (
                <select
                  className="td-select"
                  aria-label="Conversation"
                  value={selected ?? ""}
                  onChange={(e) => (e.target.value ? openThread(e.target.value) : newThread())}
                >
                  <option value="">New conversation</option>
                  {chatThreads.map((t) => (
                    <option key={t.session} value={t.session}>
                      {t.title}
                    </option>
                  ))}
                </select>
              ) : (
                <b>Chat</b>
              )}
              <div className="td-acts">
                {attention === "needs" ? <Dot /> : attention === "working" ? <Ring /> : null}
                <IconButton icon="plus" label="New conversation" onClick={() => newThread()} />
                <IconButton icon="x" label="Close chat" shortcut="esc" onClick={() => setChatOpen(false)} />
              </div>
            </div>
            {selected ? threadStage : <><div className="transcript" /><div className="dock"><div className="col">{composerEl(false)}</div></div></>}
          </aside>
        )}
        {isThreads && connected && openView && (
          <aside className="threaddock" aria-label="Thread">
            <div className="td-head">
              <b>{thread?.title ?? "New thread"}</b>
              {attention === "needs" ? <Dot /> : attention === "working" ? <Ring /> : null}
            </div>
            {selected ? threadStage : <><div className="transcript" /><div className="dock"><div className="col">{composerEl(false)}</div></div></>}
          </aside>
        )}
        {showPane && <InspectorPane contribution={inspector.pane!.contribution} arg={inspector.pane!.arg} summary={inspector.pane!.summary} api={api} bundleKey={bundleKey} onClose={inspector.close} />}
        {showRail && <InspectorRail rows={inspector.rows} server={server} context={context} onOpen={(id) => openInspector(id)} onUsage={() => setSettings("usage")} />}
      </div>
      {products.map((p) => (p.useSync ? <Guard key={`${bundleKey ?? "static"}:${p.id}`} silent><ProductSync useSync={p.useSync} bridge={bridge} state={state} notify={notifyProduct} /></Guard> : null))}
      {isThreads && thread && connected && <InspectorProbes contributions={registry.inspector} api={api} bundleKey={bundleKey} onSummary={inspector.onSummary} onTurnFoot={inspector.onTurnFoot} />}
      {settings && (
        <Settings
          name={appName}
          version={version}
          groups={settingsGroups}
          page={settings}
          setPage={setSettings}
          api={{ state, pref, setPref, run }}
          extras={{
            usage: <Usage session={sessionUse(state)} week={weekUse(state.threads, nowSeconds)} nameOf={(ref) => catalog.find((m) => m.ref === ref)?.name ?? unknownModel(ref).name} />,
            plugins: <PluginSettings key={serverKey(state)} bridge={bridge} catalog={catalog} initialPlugins={registry.plugins} toast={toast} />,
            recovery: (
              <RecoveryPanel
                safeMode={safeMode}
                onEnterSafeMode={() => onEnterSafeMode?.()}
                onLeaveSafeMode={() => onLeaveSafeMode?.()}
              />
            ),
            servers: (
              <>
                <RemoteServers state={state} bridge={bridge} />
                {/* A new key for each server, so the panel asks the active server for its peers. */}
                <Devices key={serverKey(state)} bridge={bridge} copy={(text, done) => void copyText(text).then(() => toast(done), fail)} />
              </>
            ),
          }}
          slots={{ themePreviews: <ThemePreviews theme={pref<ThemePref>("appearance.theme")} onPick={(t) => setPref("appearance.theme", t)} /> }}
          onClose={() => setSettings(null)}
        />
      )}
      {palette && (
        <Palette
          groups={commandGroups}
          threads={isThreads ? state.threads : []}
          projects={isThreads ? state.projects : []}
          search={isThreads ? bridge.searchSessions : async () => []}
          onCommand={run}
          onOpenThread={openThread}
          onClose={() => setPalette(false)}
        />
      )}
      <Toasts toasts={toasts} onAction={runAction} />
    </div>
  );
}

/** Progressive screen-navigation sidebar shown in canvas mode when 2+ screens exist. */
function ScreenNavSidebar({
  screens,
  activeId,
  api,
  server,
  onSelect,
  onSettings,
}: {
  screens: ReturnType<typeof createRegistry>["screens"];
  activeId: string | null;
  api: ShellApi;
  server: ServerChoice;
  onSelect: (id: string) => void;
  onSettings: () => void;
}) {
  const [switching, setSwitching] = useState(false);
  const foot = useDismiss<HTMLDivElement>(switching, () => setSwitching(false));
  return (
    <aside className="sidebar screen-nav" aria-label="Screens">
      <nav className="sb-nav">
        {screens.map((s) => {
          const badge = s.badge ? safely(() => s.badge!(api), null) : null;
          return (
            <button
              key={s.id}
              type="button"
              aria-current={activeId === s.id ? "page" : undefined}
              onClick={() => onSelect(s.id)}
            >
              {s.icon && <Icon name={s.icon} />}
              {s.title}
              {badge !== null && badge !== "" && <span className="k num">{badge}</span>}
            </button>
          );
        })}
      </nav>
      <div className="sb-foot" ref={foot}>
        <button type="button" className="srv" aria-haspopup="menu" aria-expanded={switching} title="Switch server" onClick={() => setSwitching((o) => !o)}>
          <ServerMark active={server.active} status={server.status} />
          <span className="tx">
            <span className="nm">{serverName(server.active)}</span>
            <span className="q">{serverState(server.status)} · {serverPlace(server.active)}</span>
          </span>
          <Icon name="sort" small />
        </button>
        <IconButton icon="gear" label="Settings" shortcut="⌘," onClick={onSettings} />
        {switching && <ServerMenu choice={server} place="up" onClose={() => setSwitching(false)} />}
      </div>
    </aside>
  );
}

/** Runs a product's background sync hook inside an error boundary. */
function ProductSync({ useSync, bridge, state, notify }: { useSync: NonNullable<Product["useSync"]>; bridge: Bridge; state: DesktopState; notify: () => void }) {
  useSync(bridge, state, notify);
  return null;
}

/** The control of a product at the end of a turn. A control that fails draws nothing, and the shell goes on. */
function TurnFootPart({ foot, turn }: { foot: TurnFoot; turn: TurnView }) {
  return <>{foot(turn)}</>;
}

/** The active server, as a key: `local`, or `paired:` and its name. */
function serverKey(state: DesktopState): string {
  return state.active_server.kind === "local" ? "local" : `paired:${state.active_server.name}`;
}
