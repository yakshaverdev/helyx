// The root of the companion: fonts, the store over the bridge (the native
// Rust module, or the mock server when it is not compiled in), the OTA boot
// and safe mode, the theme, deep links, and the stack of the shell.

import { HankenGrotesk_400Regular, HankenGrotesk_500Medium, HankenGrotesk_600SemiBold, useFonts } from "@expo-google-fonts/hanken-grotesk";
import { DarkTheme, DefaultTheme, NavigationContainer, createNavigationContainerRef, type Theme as NavTheme } from "@react-navigation/native";
import { createNativeStackNavigator } from "@react-navigation/native-stack";
import Constants from "expo-constants";
import * as Linking from "expo-linking";
import { StatusBar } from "expo-status-bar";
import { useEffect, useMemo, useRef, useState } from "react";
import { Alert, AppState, Platform, View } from "react-native";
import { GestureHandlerRootView } from "react-native-gesture-handler";
import { SafeAreaProvider, useSafeAreaInsets } from "react-native-safe-area-context";
import { onThreadTap, registrationPayload, requestPushToken, threadIdOf } from "./lib/push";
import { nativeBridge } from "../modules/helyx-ffi";
import { resolveBridge } from "./lib/bridge";
import { createMockBridge } from "./lib/mock";
import type { BootState } from "./lib/ota";
import { createOta, OtaProvider, useOta as useOtaBoot, type OtaState } from "./lib/otaRuntime";
import { parsePairLink } from "./lib/pairing";
import { secureStorage } from "./lib/secureStorage";
import { Store, StoreProvider, useAppState, useStore } from "./lib/store";
import { bootCodingAgent, PRODUCTS } from "./products/coding_agent";
import { BrandMark } from "./shell/BrandMark";
import { followTurnEnds, type Product, ProductsProvider, useProducts } from "./shell/contributions";
import type { RootStack } from "./shell/navigation";
import { PairingScreen } from "./shell/PairingScreen";
import { ThreadScreen } from "./shell/ThreadScreen";
import { ThreadsScreen } from "./shell/ThreadsScreen";
import { Button, T } from "./shell/ui";
import { ThemeProvider, useTheme } from "./theme/ThemeProvider";

const Stack = createNativeStackNavigator<RootStack>();
const navigation = createNavigationContainerRef<RootStack>();
const NO_PRODUCTS: Product[] = [];

export default function App() {
  const [fontsLoaded] = useFonts({ HankenGrotesk_400Regular, HankenGrotesk_500Medium, HankenGrotesk_600SemiBold });
  const store = useMemo(() => new Store({ bridge: resolveBridge(nativeBridge(), () => createMockBridge()), storage: secureStorage }), []);
  const ota = useMemo(() => createOta(store), [store]);
  const [boot, setBoot] = useState<BootState | null>(null);

  useEffect(() => {
    let live = true;
    void ota
      .boot(true)
      .catch(() => ({ safeMode: false, failedLaunches: 0 }))
      .then((b) => {
        if (!live) return;
        setBoot(b);
        if (!b.safeMode) bootCodingAgent(store);
        if (!b.safeMode) ota.startHeartbeat();
        void store.boot();
      });
    const sub = AppState.addEventListener("change", (s) => {
      store.appStateChanged(s);
      if (s === "background" || s === "inactive") void ota.markCleanBackground().catch(() => {});
    });
    return () => {
      live = false;
      sub.remove();
      ota.stopHeartbeat();
    };
  }, [store, ota]);

  const otaState: OtaState | null = boot ? { controller: ota, boot } : null;

  return (
    <GestureHandlerRootView style={{ flex: 1 }}>
      <SafeAreaProvider>
        <StoreProvider value={store}>
          <OtaProvider value={otaState}>
            <ProductsProvider value={boot && !boot.safeMode ? PRODUCTS : NO_PRODUCTS}>
              <Themed ready={fontsLoaded && boot !== null} />
            </ProductsProvider>
          </OtaProvider>
        </StoreProvider>
      </SafeAreaProvider>
    </GestureHandlerRootView>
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
  const products = useProducts();

  useEffect(() => followTurnEnds(store, products), [store, products]);

  useEffect(() => {
    if (!connected || !ota?.boot.safeMode || reported.current) return;
    reported.current = true;
    void ota.controller.reportHealth("failed", "Repeated launch failure");
  }, [connected, ota]);

  useEffect(() => {
    if (!connected || !state.server || ota?.boot.safeMode) return;
    let live = true;
    const stop = onThreadTap((url) => {
      const id = threadIdOf(url);
      if (live && id && navigation.isReady()) {
        void store.openThread(id);
        navigation.navigate("Thread", { id });
      }
    });
    async function register() {
      const extra = Constants.expoConfig?.extra as { eas?: { projectId?: string } } | undefined;
      const projectId = extra?.eas?.projectId ?? Constants.easConfig?.projectId;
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
    return () => { live = false; stop(); };
  }, [connected, store, state.server, ota?.boot.safeMode]);

  // A `helyx://pair?link=` link asks for confirmation before pairing; a `helyx://thread/<id>` link opens the thread.
  // Wait until `store.boot()` finishes so we know whether we are replacing an existing server.
  const url = Linking.useURL();
  const lastPairUrl = useRef<string | null>(null);
  useEffect(() => {
    if (!url || state.phase === "booting") return;
    if (url.startsWith("helyx://pair?") && lastPairUrl.current !== url) {
      lastPairUrl.current = url;
      const parsed = parsePairLink(url);
      if (!parsed.ok) {
        Alert.alert("Invalid pairing link", parsed.reason);
      } else {
        const current = store.getState().server;
        const target = `${parsed.value.name} (${parsed.value.host}:${parsed.value.port})`;
        const body = current
          ? `Replace your current server (${current.name}) and pair with ${target}?`
          : `Pair this device with ${target}?`;
        Alert.alert("Pair with server?", body, [
          { text: "Cancel", style: "cancel" },
          { text: "Pair", style: current ? "destructive" : "default", onPress: () => void store.pair(url) },
        ]);
      }
    }
    const thread = /^helyx:\/\/thread\/([^/?#]+)/.exec(url);
    if (thread && navigation.isReady()) {
      try {
        const id = decodeURIComponent(thread[1]);
        void store.openThread(id);
        navigation.navigate("Thread", { id });
      } catch {
        // Ignore malformed percent-encoding in deep links.
      }
    }
  }, [url, store, state.phase]);

  const navTheme: NavTheme = useMemo(() => {
    const base = dark ? DarkTheme : DefaultTheme;
    return { ...base, colors: { ...base.colors, primary: c.ink, background: c.shell, card: c.shell, text: c.ink, border: c.rule, notification: c.you } };
  }, [c, dark]);

  if (!ready || state.phase === "booting") {
    return (
      <View style={{ flex: 1, backgroundColor: c.stage, alignItems: "center", justifyContent: "center" }}>
        <StatusBar style={dark ? "light" : "dark"} />
        <BrandMark size={40} tone="ink" />
      </View>
    );
  }

  return (
    <View style={{ flex: 1, backgroundColor: c.shell }}>
      <StatusBar style={dark ? "light" : "dark"} />
      <SafeModeBanner />
      {state.phase === "unpaired" ? (
        <PairingScreen />
      ) : (
        <NavigationContainer ref={navigation} theme={navTheme}>
          <Stack.Navigator screenOptions={{ headerShown: false, contentStyle: { backgroundColor: c.shell } }}>
            <Stack.Screen name="Threads" component={ThreadsScreen} />
            <Stack.Screen name="Thread" component={ThreadScreen} />
          </Stack.Navigator>
        </NavigationContainer>
      )}
    </View>
  );
}

/** Safe mode: the bare shell after two failed starts, with one tap to roll back or to repair. */
function SafeModeBanner() {
  const { c } = useTheme();
  const store = useStore();
  const insets = useSafeAreaInsets();
  const ota = useOtaBoot();
  const [rollbackFailed, setRollbackFailed] = useState(false);
  if (!ota?.boot.safeMode) return null;
  return (
    <View style={{ paddingTop: insets.top + 8, paddingBottom: 10, paddingHorizontal: 16, backgroundColor: c.youSoft, gap: 8 }} accessibilityRole="alert">
      <T variant="ui" tone="ink">
        Safe mode. The last two starts failed, so the product layer is off.
      </T>
      {rollbackFailed && <T variant="ui" tone="ink">Roll back failed. Check the connection and try again.</T>}
      <View style={{ flexDirection: "row", gap: 8 }}>
        <Button label="Roll back" kind="ink" onPress={() => void ota.controller.rollBack().then((ok) => setRollbackFailed(!ok))} style={{ flex: 1 }} />
        <Button label="Repair chat" kind="quiet" onPress={() => store.draftNewThread("The last app update failed to start twice. Find the cause and fix it.")} style={{ flex: 1 }} />
      </View>
    </View>
  );
}


