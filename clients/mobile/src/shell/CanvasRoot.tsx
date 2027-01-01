// Progressive canvas shell for Mobile:
// - 0 screens: calm blank canvas + top header with Chat & Settings (no tab bar).
// - 1 screen: full-screen product view wrapped in ErrorGuard + minimal header (no tab bar).
// - 2–4 screens: bottom tab bar, one tab per screen.
// - 5+ screens: 4 primary tabs + "More" sheet.

import { useEffect, useReducer, useRef, useState } from "react";
import { BackHandler, Modal, Platform, Pressable, View } from "react-native";
import { GestureHandlerRootView } from "react-native-gesture-handler";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { screenRouteKey } from "../../../shared/screenNav";
import { useOta } from "../lib/otaRuntime";
import { serverDisplayName, useAppState, useStore } from "../lib/store";
import { useTheme } from "../theme/ThemeProvider";
import { TOUCH } from "../theme/tokens";
import { BrandMark } from "./BrandMark";
import {
  canGoBackCanvas,
  canvasNavReducer,
  currentCanvasRoute,
  initialCanvasNav,
} from "./canvasNav";
import {
  chatEnabledOf,
  createShellContext,
  partitionMobileScreens,
  screensOf,
  useProducts,
  type OpenChatOptions,
  type ScreenParams,
} from "./contributions";
import { ErrorGuard } from "./FailedPartCard";
import { Icon } from "./Icon";
import { ServerSwitcherSheet } from "./ServerSwitcherSheet";
import { SettingsSheet } from "./SettingsSheet";
import { ThreadScreen } from "./ThreadScreen";
import { ThreadsScreen } from "./ThreadsScreen";
import { Button, IconButton, Rule, Sheet, T, ToastView } from "./ui";

export { partitionMobileScreens };

export function CanvasRoot() {
  const { c } = useTheme();
  const insets = useSafeAreaInsets();
  const store = useStore();
  const state = useAppState();
  const products = useProducts();
  const ota = useOta();
  const screens = screensOf(products);
  const visibleScreens = screens.filter((s) => !s.hidden);
  const tabIds = visibleScreens.map((s) => s.id);
  const allScreenIds = screens.map((s) => s.id);
  const tabIdsKey = tabIds.join("\u0000");
  const allScreenIdsKey = allScreenIds.join("\u0000");
  const chatEnabled = chatEnabledOf(products);
  const [nav, dispatch] = useReducer(canvasNavReducer, tabIds[0] ?? null, initialCanvasNav);
  const [switcherOpen, setSwitcherOpen] = useState(false);
  const navRef = useRef(nav);
  navRef.current = nav;
  const switcherOpenRef = useRef(switcherOpen);
  switcherOpenRef.current = switcherOpen;
  const afterChatDismissRef = useRef<null | "add" | "launcher">(null);
  const wasChatOpenRef = useRef(nav.chatOpen);

  const flushAfterChatDismiss = () => {
    const action = afterChatDismissRef.current;
    if (!action) return;
    afterChatDismissRef.current = null;
    if (action === "add") store.setAddServerOpen(true);
    else if (action === "launcher") store.setLauncherOpen(true);
  };

  useEffect(() => {
    if (wasChatOpenRef.current && !nav.chatOpen && Platform.OS !== "ios") {
      flushAfterChatDismiss();
    }
    wasChatOpenRef.current = nav.chatOpen;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [nav.chatOpen]);

  // Keep per-tab stacks in sync when screens hot-reload or change across servers.
  useEffect(() => {
    dispatch({ type: "reconcile_screens", screenIds: tabIds, allScreenIds });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [tabIdsKey, allScreenIdsKey]);

  // Open the chat modal when a handoff or scheduled-task draft arrives.
  useEffect(() => {
    if (chatEnabled && state.handoff) {
      dispatch({ type: "handoff_received", enabled: true });
    }
  }, [chatEnabled, state.handoff]);

  // Handle Android hardware Back button to pop the active tab's screen stack.
  useEffect(() => {
    const sub = BackHandler.addEventListener("hardwareBackPress", () => {
      const cur = navRef.current;
      if (cur.chatOpen || cur.settingsOpen || cur.moreOpen || switcherOpenRef.current) return false;
      if (!canGoBackCanvas(cur)) return false;
      dispatch({ type: "pop_screen" });
      return true;
    });
    return () => sub.remove();
  }, []);

  const openScreen = (id: string, params?: ScreenParams) => {
    dispatch({ type: "open_screen", id, params, screenIds: tabIds, allScreenIds });
  };

  const selectTab = (id: string) => {
    dispatch({ type: "select_tab", id, screenIds: tabIds });
  };

  const goBack = () => {
    dispatch({ type: "pop_screen" });
  };

  const openChat = (opts?: OpenChatOptions) => {
    if (!chatEnabled) return;
    dispatch({ type: "open_chat", enabled: true, newThread: opts?.newThread });
    const currentThread = opts?.newThread ? null : navRef.current.chatThreadId;
    if (opts?.newThread) {
      store.draftNewThread(opts.prompt ?? "");
    } else if (typeof opts?.prompt === "string") {
      if (currentThread) {
        if (!store.getState().drafts[currentThread]) store.setDraft(currentThread, opts.prompt);
      } else {
        store.draftNewThread(opts.prompt);
      }
    }
  };

  const openThread = (id: string) => {
    if (!chatEnabled) return;
    dispatch({ type: "open_chat", enabled: true });
    dispatch({ type: "select_thread", id });
    void store.openThread(id);
  };

  const openScreenRef = useRef(openScreen);
  openScreenRef.current = openScreen;
  const goBackRef = useRef(goBack);
  goBackRef.current = goBack;
  const openChatRef = useRef(openChat);
  openChatRef.current = openChat;
  const openThreadRef = useRef(openThread);
  openThreadRef.current = openThread;

  useEffect(() => {
    store.setShellNav({
      openScreen: (id, params) => openScreenRef.current(id, params),
      openChat: (opts) => openChatRef.current(opts),
      openThread: (id) => openThreadRef.current(id),
      goBack: () => goBackRef.current(),
      canGoBack: () => canGoBackCanvas(navRef.current),
      currentRoute: () => currentCanvasRoute(navRef.current),
    });
    return () => store.setShellNav(null);
  }, [store]);

  const activeRoute = currentCanvasRoute(nav);
  const canGoBack = canGoBackCanvas(nav);
  const active =
    (activeRoute ? screens.find((s) => s.id === activeRoute.screen) : null) ??
    visibleScreens[0] ??
    null;
  const appName = products[0]?.word ? `Helyx ${products[0].word}` : "Helyx";
  const title = active?.title ?? appName;

  const ctx = createShellContext(store, state, null, {
    openScreen: (id, params) => openScreenRef.current(id, params),
    openChat: (opts) => openChatRef.current(opts),
    goBack: () => goBackRef.current(),
    canGoBack: () => canGoBack,
    currentRoute: () => activeRoute,
  });
  const { showTabs, tabs, overflow } = partitionMobileScreens(screens);
  const ScreenComp = active?.component;

  return (
    <View style={{ flex: 1, backgroundColor: c.stage }}>
      <View
        style={{
          paddingTop: insets.top + 4,
          paddingHorizontal: 14,
          height: insets.top + 52,
          flexDirection: "row",
          alignItems: "center",
          justifyContent: "space-between",
          backgroundColor: c.shell,
          borderBottomWidth: 1,
          borderBottomColor: c.rule,
        }}
      >
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flex: 1 }}>
          {canGoBack ? (
            <>
              <IconButton name="back" label="Back" onPress={goBack} />
              <T variant="title" numberOfLines={1} style={{ flex: 1 }}>
                {title}
              </T>
            </>
          ) : state.servers.length >= 2 ? (
            <Pressable
              accessibilityRole="button"
              accessibilityLabel={`Switch app (${state.server ? serverDisplayName(state.server) : title})`}
              onPress={() => setSwitcherOpen(true)}
              style={{ flexDirection: "row", alignItems: "center", gap: 6, minHeight: TOUCH, flexShrink: 1 }}
            >
              <BrandMark size={18} tone="brand" />
              <T variant="title" numberOfLines={1} style={{ flexShrink: 1 }}>
                {title}
              </T>
              <Icon name="chevronDown" size={14} color={c.ink3} />
            </Pressable>
          ) : (
            <>
              <BrandMark size={18} tone="brand" />
              <T variant="title" numberOfLines={1}>
                {title}
              </T>
            </>
          )}
        </View>
        <View style={{ flexDirection: "row", alignItems: "center" }}>
          {chatEnabled ? <IconButton name="chat" label="Chat" onPress={() => openChat()} /> : null}
          <IconButton name="gear" label="Settings" onPress={() => dispatch({ type: "set_settings", open: true })} />
        </View>
      </View>

      <View style={{ flex: 1 }}>
        {ScreenComp && active ? (
          <ErrorGuard
            key={screenRouteKey(nav.screenNav)}
            name={active.title}
            onUndo={
              ota
                ? () =>
                    void ota.controller.rollBack().then((ok) => {
                      if (!ok) store.showToast("Could not roll back. Check your connection and try again.");
                    })
                : undefined
            }
            onFix={() => dispatch({ type: "set_settings", open: true })}
          >
            <ScreenComp ctx={ctx} />
          </ErrorGuard>
        ) : (
          <View style={{ flex: 1, alignItems: "center", justifyContent: "center", padding: 32, gap: 12 }}>
            <BrandMark size={40} tone="brand" />
            <T variant="title">{appName}</T>
            <T variant="body" tone="ink2" style={{ textAlign: "center" }}>
              Your app is ready. Add a screen, or open Settings to configure providers and plugins.
            </T>
            <Button label="Settings" icon="gear" kind="quiet" onPress={() => dispatch({ type: "set_settings", open: true })} />
          </View>
        )}
      </View>

      {showTabs ? (
        <View
          accessibilityRole="tablist"
          style={{
            flexDirection: "row",
            backgroundColor: c.shell,
            borderTopWidth: 1,
            borderTopColor: c.rule,
            paddingBottom: insets.bottom,
          }}
        >
          {tabs.map((screen) => {
            const selected = nav.screenNav.activeTabId === screen.id;
            let badge: string | number | null = null;
            if (screen.badge) {
              try {
                badge = screen.badge(ctx);
              } catch {
                badge = null;
              }
            }
            return (
              <Pressable
                key={screen.id}
                accessibilityRole="tab"
                accessibilityState={{ selected }}
                onPress={() => selectTab(screen.id)}
                style={{ flex: 1, minHeight: TOUCH + 6, alignItems: "center", justifyContent: "center", gap: 2, paddingHorizontal: 4 }}
              >
                {screen.icon ? <Icon name={screen.icon} color={selected ? c.ink : c.ink3} /> : null}
                <T variant="meta" tone={selected ? "ink" : "ink3"} numberOfLines={1}>
                  {badge !== null && badge !== "" ? `${screen.title} (${badge})` : screen.title}
                </T>
              </Pressable>
            );
          })}
          {overflow.length > 0 ? (
            <Pressable
              accessibilityRole="tab"
              accessibilityLabel="More screens"
              onPress={() => dispatch({ type: "set_more", open: true })}
              style={{ flex: 1, minHeight: TOUCH + 6, alignItems: "center", justifyContent: "center", gap: 2, paddingHorizontal: 4 }}
            >
              <Icon name="more" color={overflow.some((s) => s.id === nav.screenNav.activeTabId) ? c.ink : c.ink3} />
              <T variant="meta" tone={overflow.some((s) => s.id === nav.screenNav.activeTabId) ? "ink" : "ink3"}>
                More
              </T>
            </Pressable>
          ) : null}
        </View>
      ) : null}

      <Sheet visible={nav.moreOpen} onClose={() => dispatch({ type: "set_more", open: false })} title="More">
        <View style={{ paddingHorizontal: 16 }}>
          {overflow.map((screen, idx) => (
            <View key={screen.id}>
              {idx > 0 ? <Rule /> : null}
              <Pressable
                onPress={() => selectTab(screen.id)}
                style={{ minHeight: TOUCH, flexDirection: "row", alignItems: "center", gap: 10 }}
              >
                {screen.icon ? <Icon name={screen.icon} /> : null}
                <T variant="ui">{screen.title}</T>
              </Pressable>
            </View>
          ))}
        </View>
      </Sheet>

      {chatEnabled ? (
        <Modal
          visible={nav.chatOpen}
          onRequestClose={() => dispatch({ type: "chat_back" })}
          onDismiss={Platform.OS === "ios" ? flushAfterChatDismiss : undefined}
          animationType="slide"
          presentationStyle="fullScreen"
        >
          <GestureHandlerRootView style={{ flex: 1 }}>
            {nav.chatThreadId ? (
              <ThreadScreen
                route={{ params: { id: nav.chatThreadId } }}
                navigation={{ goBack: () => dispatch({ type: "chat_back" }) }}
              />
            ) : (
              <ThreadsScreen
                navigation={{ navigate: (_screen, params) => dispatch({ type: "select_thread", id: params.id }) }}
                onClose={() => dispatch({ type: "close_chat" })}
                onRequestAddServer={() => {
                  afterChatDismissRef.current = "add";
                  dispatch({ type: "close_chat" });
                }}
                onRequestLauncher={() => {
                  afterChatDismissRef.current = "launcher";
                  dispatch({ type: "close_chat" });
                }}
              />
            )}
          </GestureHandlerRootView>
        </Modal>
      ) : null}

      <ServerSwitcherSheet visible={switcherOpen} onClose={() => setSwitcherOpen(false)} />
      <SettingsSheet visible={nav.settingsOpen} onClose={() => dispatch({ type: "set_settings", open: false })} />
      <ToastView
        toast={state.toast}
        onUndo={() => void store.undo()}
        onAction={(t) => void store.runToastAction(t.id)}
        onDismiss={() => store.dismissToast()}
        bottom={insets.bottom + (showTabs ? 68 : 16)}
      />
    </View>
  );
}
