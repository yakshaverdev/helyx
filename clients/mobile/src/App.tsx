// The root of the companion: fonts, the store over the native `HelyxFfi`
// tunnel + `clients/shared/wire/` (`WireClient`), the OTA boot and safe mode,
// the theme, deep links, and the stack of the shell.

import { HankenGrotesk_400Regular, HankenGrotesk_500Medium, HankenGrotesk_600SemiBold, useFonts } from "@expo-google-fonts/hanken-grotesk";
import { DarkTheme, DefaultTheme, NavigationContainer, StackActions, createNavigationContainerRef, type Theme as NavTheme } from "@react-navigation/native";
import { createNativeStackNavigator } from "@react-navigation/native-stack";
import Constants from "expo-constants";
import * as Linking from "expo-linking";
import { StatusBar } from "expo-status-bar";
import { useEffect, useMemo, useRef, useState } from "react";
import { Alert, AppState, Platform, View } from "react-native";
import { GestureHandlerRootView } from "react-native-gesture-handler";
import { SafeAreaProvider, useSafeAreaInsets } from "react-native-safe-area-context";
import { nativeBridge } from "../modules/helyx-ffi";
import { findServerByDeepLink, parseDeepLink } from "./lib/deepLinks";
import { loadProductsSafely, type BootState, type OtaController } from "./lib/ota";
import { createOta, OtaProvider, useOta as useOtaBoot, type OtaState } from "./lib/otaRuntime";
import { parsePairLink } from "./lib/pairing";
import { onThreadTap, registrationPayload, requestPushToken, threadIdOf } from "./lib/push";
import { secureStorage } from "./lib/secureStorage";
import { serverKeyOf, Store, StoreProvider, useAppState, useStore } from "./lib/store";
import { BrandMark } from "./shell/BrandMark";
import { CanvasRoot } from "./shell/CanvasRoot";
import { followTurnEnds, type Product, ProductsProvider, useProducts, workspaceOf } from "./shell/contributions";
import { HomeLauncherScreen } from "./shell/HomeLauncherScreen";
import type { RootStack } from "./shell/navigation";
import { PairingScreen } from "./shell/PairingScreen";
import { AddServerModal } from "./shell/ServerSwitcherSheet";
import { ThreadScreen } from "./shell/ThreadScreen";
import { ThreadsScreen } from "./shell/ThreadsScreen";
import { Button, T } from "./shell/ui";
import { mergeMobileProducts, useDeclarativeUi } from "./shell/useDeclarativeUi";
import { ThemeProvider, useTheme } from "./theme/ThemeProvider";

const Stack = createNativeStackNavigator<RootStack>();
const navigation = createNavigationContainerRef<RootStack>();
const NO_PRODUCTS: Product[] = [];

/** Single store + OTA controller per native app process (safe under React StrictMode). */
let appRuntime: { store: Store; ota: OtaController } | null = null;
function getAppRuntime(): { store: Store; ota: OtaController } | null {
  if (appRuntime) return appRuntime;
  const bridge = nativeBridge();
  if (!bridge) return null;
  const store = new Store({ bridge, storage: secureStorage });
  const ota = createOta(store);
  appRuntime = { store, ota };
  return appRuntime;
}

export type ProductLoader = (store: Store) => { products: Product[]; boot?: () => void };

export interface AppProps {
  loadProducts?: ProductLoader;
}

const emptyProducts: ProductLoader = () => ({ products: NO_PRODUCTS });

export default function App() {
  return <HelyxApp />;
}

export function HelyxApp({ loadProducts = emptyProducts }: AppProps = {}) {
  const [fontsLoaded] = useFonts({ HankenGrotesk_400Regular, HankenGrotesk_500Medium, HankenGrotesk_600SemiBold });
  const runtime = getAppRuntime();
  const [boot, setBoot] = useState<BootState | null>(null);
  const [products, setProducts] = useState<Product[]>(NO_PRODUCTS);
  const bootRef = useRef<BootState | null>(null);
  bootRef.current = boot;

  useEffect(() => {
    if (!runtime) return;
    const { store, ota } = runtime;
    let live = true;
    void ota
      .boot(true)
      .catch(() => ({ safeMode: false, failedLaunches: 0 }))
      .then((b) => {
        if (!live) return;
        // Load product modules lazily ONLY after `ota.boot(true)` persists the
        // launch counter and decides safe mode. In release Metro builds a
        // module-init error triggers a fatal crash on launches 1–2, after which
        // launch 3 enters safe mode without ever evaluating the product module.
        const loaded = loadProductsSafely<Product>(b, () => loadProducts(store));
        setBoot(loaded.boot);
        setProducts(loaded.products);
        void Linking.getInitialURL()
          .catch(() => null)
          .then((initialUrl) => {
            if (!live) return;
            const parsed = initialUrl ? parseDeepLink(initialUrl) : null;
            const skipLauncher = parsed?.kind === "server" || parsed?.kind === "thread";
            return store.boot({ skipLauncher });
          });
      });
    const sub = AppState.addEventListener("change", (s) => {
      store.appStateChanged(s);
      if (s === "background" && !bootRef.current?.safeMode) {
        void ota.markCleanBackground().catch(() => {});
      }
    });
    return () => {
      live = false;
      sub.remove();
    };
  }, [runtime, loadProducts]);

  // Only start the 30s healthy-boot heartbeat once the shell is actually ready
  // (fonts loaded + boot finished + not in safe mode) so a stuck splash screen
  // can never mark a broken bundle healthy.
  const ready = fontsLoaded && boot !== null;
  const safeMode = boot?.safeMode ?? true;
  useEffect(() => {
    if (!runtime || !ready || safeMode) return;
    runtime.ota.startHeartbeat();
    return () => runtime.ota.stopHeartbeat();
  }, [runtime, ready, safeMode]);

  if (!runtime) {
    return (
      <GestureHandlerRootView style={{ flex: 1 }}>
        <SafeAreaProvider>
          <ThemeProvider appearance="system">
            <NativeRequired />
          </ThemeProvider>
        </SafeAreaProvider>
      </GestureHandlerRootView>
    );
  }

  const otaState: OtaState | null = boot ? { controller: runtime.ota, boot } : null;

  return (
    <GestureHandlerRootView style={{ flex: 1 }}>
      <SafeAreaProvider>
        <StoreProvider value={runtime.store}>
          <OtaProvider value={otaState}>
            <ProductsProvider value={products}>
              <Themed ready={ready} />
            </ProductsProvider>
          </OtaProvider>
        </StoreProvider>
      </SafeAreaProvider>
    </GestureHandlerRootView>
  );
}

function NativeRequired() {
  const { c, dark } = useTheme();
  return (
    <View style={{ flex: 1, backgroundColor: c.stage, alignItems: "center", justifyContent: "center", padding: 32, gap: 16 }}>
      <StatusBar style={dark ? "light" : "dark"} />
      <BrandMark size={40} tone="ink" />
      <T variant="title">Native build required</T>
      <T variant="body" tone="ink2" style={{ textAlign: "center" }}>
        Helyx Mobile requires a development or release build with the HelyxFfi native module.
      </T>
    </View>
  );
}

function Themed({ ready }: { ready: boolean }) {
  const state = useAppState();
  return (
    <ThemeProvider appearance={state.appearance}>
      <Root ready={ready} />
    </ThemeProvider>
  );
}

function Root({ ready }: { ready: boolean }) {
  const { c, dark } = useTheme();
  const store = useStore();
  const state = useAppState();
  const ota = useOtaBoot();
  const connected = ready && state.phase === "ready" && state.snapshot.line === "connected";
  const reported = useRef(false);
  const reporting = useRef(false);
  const staticProducts = useProducts();
  const declarativeProduct = useDeclarativeUi(store, state, !ota?.boot.safeMode);
  const products = useMemo(
    () => (ota?.boot.safeMode ? staticProducts : mergeMobileProducts(staticProducts, declarativeProduct)),
    [ota?.boot.safeMode, staticProducts, declarativeProduct],
  );

  useEffect(() => followTurnEnds(store, products), [store, products]);

  useEffect(() => {
    if (!connected || !ota) return;
    void ota.controller.reportPendingFailure();
    if (!ota.boot.safeMode || reported.current || reporting.current) return;
    reporting.current = true;
    void ota.controller
      .reportHealth("failed", "Repeated launch failure")
      .then((ok) => {
        if (ok) reported.current = true;
      })
      .finally(() => {
        reporting.current = false;
      });
  }, [connected, ota]);

  useEffect(() => {
    if (!connected || !state.server || ota?.boot.safeMode) return;
    let live = true;
    const stop = onThreadTap((url) => {
      const id = threadIdOf(url);
      if (live && id) {
        store.setLauncherOpen(false);
        void store.openThread(id);
        if (navigation.isReady()) navigation.navigate("Thread", { id });
      }
    });
    async function register() {
      const extra = Constants.expoConfig?.extra as { eas?: { projectId?: string } } | undefined;
      const projectId =
        extra?.eas?.projectId ?? Constants.easConfig?.projectId ?? process.env.EXPO_PUBLIC_EAS_PROJECT_ID;
      const result = await requestPushToken(undefined, projectId ? { projectId } : {});
      if (!live || result.status !== "granted") return;
      let id = await secureStorage.get("helyx.push.device");
      if (!id) {
        id = Platform.OS + "-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2);
        await secureStorage.set("helyx.push.device", id);
      }
      const payload = registrationPayload(id, result.token, Platform.OS);
      if (live && payload) await store.registerPush(payload.deviceId, payload.token, payload.platform);
    }
    void register().catch(() => {});
    return () => {
      live = false;
      stop();
    };
  }, [connected, store, state.server, ota?.boot.safeMode]);

  // Deep links (`helyx://pair?link=`, `helyx://server/<name>[?screen=]`, `helyx://thread/<id>`).
  // Uses `getInitialURL()` + `addEventListener("url")` so repeated taps on the same Shortcut always fire.
  const pendingUrlRef = useRef<string | null>(null);
  const pendingScreenRef = useRef<{ serverGen: number; screen: string } | null>(null);
  const handleDeepLinkRef = useRef<(rawUrl: string) => void>(() => {});

  handleDeepLinkRef.current = (rawUrl: string) => {
    const link = parseDeepLink(rawUrl);
    if (!link) return;

    if (link.kind === "pair") {
      const parsed = parsePairLink(link.url);
      if (!parsed.ok) {
        Alert.alert("Invalid pairing link", parsed.reason);
        return;
      }
      const existing = store.getState().servers;
      const replacing = existing.some((s) => s.kind === "paired" && s.name === parsed.value.name);
      const target = `${parsed.value.name} (${parsed.value.host}:${parsed.value.port})`;
      const body = replacing
        ? `Update saved pairing for ${target}?`
        : existing.length > 0
          ? `Add ${target} to your paired servers?`
          : `Pair this device with ${target}?`;
      Alert.alert("Pair with server?", body, [
        { text: "Cancel", style: "cancel" },
        {
          text: "Pair",
          style: replacing ? "destructive" : "default",
          onPress: () =>
            void store.pair(link.url).then((ok) => {
              if (!ok && store.getState().phase === "ready") {
                Alert.alert("Invalid pairing link", store.getState().connectError ?? "The pairing link is not valid.");
              }
            }),
        },
      ]);
      return;
    }

    if (link.kind === "server") {
      const currentState = store.getState();
      const match = findServerByDeepLink(currentState.servers, link.name);
      if (!match) {
        Alert.alert("Server not found", `No paired server named "${link.name}" was found on this device.`);
        if (currentState.servers.length >= 2) store.setLauncherOpen(true);
        return;
      }
      const key = serverKeyOf(match);
      const isCurrentReady =
        currentState.server !== null &&
        serverKeyOf(currentState.server) === key &&
        currentState.phase === "ready" &&
        currentState.connectError === null;
      const expectedGen = isCurrentReady ? currentState.serverGen : currentState.serverGen + 1;
      pendingScreenRef.current = link.screen ? { serverGen: expectedGen, screen: link.screen } : null;
      void store.selectServer(key).then((ok) => {
        if (!ok) {
          if (pendingScreenRef.current?.serverGen === expectedGen) pendingScreenRef.current = null;
          return;
        }
        if (link.screen && store.getState().serverGen === expectedGen) {
          store.getShellNav()?.openScreen(link.screen);
        }
      });
      return;
    }

    if (link.kind === "thread") {
      store.setLauncherOpen(false);
      void store.openThread(link.id);
      if (navigation.isReady()) {
        navigation.navigate("Thread", { id: link.id });
      }
    }
  };

  useEffect(() => {
    let live = true;
    void Linking.getInitialURL()
      .catch(() => null)
      .then((initialUrl) => {
        if (!live || !initialUrl) return;
        if (store.getState().phase === "booting") {
          pendingUrlRef.current = initialUrl;
        } else {
          handleDeepLinkRef.current(initialUrl);
        }
      });
    const sub = Linking.addEventListener("url", ({ url: nextUrl }) => {
      if (store.getState().phase === "booting") {
        pendingUrlRef.current = nextUrl;
      } else {
        handleDeepLinkRef.current(nextUrl);
      }
    });
    return () => {
      live = false;
      sub.remove();
    };
  }, [store]);

  useEffect(() => {
    if (state.phase === "booting") return;
    if (pendingUrlRef.current) {
      const queued = pendingUrlRef.current;
      pendingUrlRef.current = null;
      handleDeepLinkRef.current(queued);
    }
  }, [state.phase]);

  // Apply an optional `?screen=` target from `helyx://server/<name>?screen=<id>` once screens load.
  useEffect(() => {
    const pending = pendingScreenRef.current;
    if (!pending) return;
    if (pending.serverGen !== state.serverGen) {
      pendingScreenRef.current = null;
      return;
    }
    const hasScreen = products.some((p) => p.screens?.some((s) => s.id === pending.screen));
    if (hasScreen) {
      pendingScreenRef.current = null;
      store.getShellNav()?.openScreen(pending.screen);
    }
  }, [products, state.serverGen, store]);

  const navTheme: NavTheme = useMemo(() => {
    const base = dark ? DarkTheme : DefaultTheme;
    return { ...base, colors: { ...base.colors, primary: c.ink, background: c.shell, card: c.shell, text: c.ink, border: c.rule, notification: c.you } };
  }, [c, dark]);

  // Safe mode always keeps the thread stack so "Ask to fix" repair chat works.
  const isThreads = Boolean(ota?.boot.safeMode) || workspaceOf(products) === "threads";

  useEffect(() => {
    if (!isThreads) return;
    store.setShellNav({
      openScreen: () => {},
      openChat: (opts) => {
        const followed = opts?.newThread ? null : store.getState().snapshot.followed;
        if (opts?.newThread || !followed) {
          store.draftNewThread(opts?.prompt ?? "");
          if (navigation.isReady() && navigation.canGoBack()) {
            navigation.dispatch(StackActions.popToTop());
          }
          return;
        }
        if (typeof opts?.prompt === "string" && !store.getState().drafts[followed]) {
          store.setDraft(followed, opts.prompt);
        }
        if (navigation.isReady()) navigation.navigate("Thread", { id: followed });
      },
    });
    return () => store.setShellNav(null);
  }, [isThreads, store]);

  if (!ready || state.phase === "booting") {
    return (
      <View style={{ flex: 1, backgroundColor: c.stage, alignItems: "center", justifyContent: "center" }}>
        <StatusBar style={dark ? "light" : "dark"} />
        <BrandMark size={40} tone="ink" />
      </View>
    );
  }

  const showLauncher = !ota?.boot.safeMode && state.servers.length >= 2 && state.launcherOpen && state.phase !== "unpaired";

  return (
    <ProductsProvider value={products}>
      <View style={{ flex: 1, backgroundColor: c.shell }}>
        <StatusBar style={dark ? "light" : "dark"} />
        <SafeModeBanner />
        {state.phase === "unpaired" ? (
          <PairingScreen />
        ) : showLauncher ? (
          <HomeLauncherScreen />
        ) : !isThreads ? (
          <CanvasRoot key={state.serverGen} />
        ) : (
          <NavigationContainer ref={navigation} theme={navTheme}>
            <Stack.Navigator screenOptions={{ headerShown: false, contentStyle: { backgroundColor: c.shell } }}>
              <Stack.Screen name="Threads" component={ThreadsScreen} />
              <Stack.Screen name="Thread" component={ThreadScreen} />
            </Stack.Navigator>
          </NavigationContainer>
        )}
        <AddServerModal />
      </View>
    </ProductsProvider>
  );
}

/** Safe mode: calm bare shell after two failed starts, with one tap to roll back or repair. */
function SafeModeBanner() {
  const { c } = useTheme();
  const store = useStore();
  const insets = useSafeAreaInsets();
  const ota = useOtaBoot();
  const [rollbackFailed, setRollbackFailed] = useState(false);
  if (!ota?.boot.safeMode) return null;
  return (
    <View style={{ paddingTop: insets.top + 8, paddingBottom: 10, paddingHorizontal: 16, backgroundColor: c.block, borderBottomWidth: 1, borderBottomColor: c.rule, gap: 8 }} accessibilityRole="alert">
      <T variant="ui" tone="ink">
        Helyx is resting. Your data is safe.
      </T>
      {rollbackFailed && <T variant="meta" tone="ink2">Roll back failed. Check the connection and try again.</T>}
      <View style={{ flexDirection: "row", gap: 8 }}>
        <Button label="Go back to before last change" kind="ink" onPress={() => void ota.controller.rollBack().then((ok) => setRollbackFailed(!ok))} style={{ flex: 1 }} />
        <Button label="Ask to fix" kind="quiet" onPress={() => store.draftNewThread("The last app update failed to start twice. Find the cause and fix it.")} style={{ flex: 1 }} />
      </View>
    </View>
  );
}
