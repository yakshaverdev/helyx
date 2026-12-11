// The root of the companion: fonts, the store over the bridge (the native
// Rust module, or the mock server when it is not compiled in), the OTA boot
// and safe mode, the theme, deep links, and the stack of the shell.

import { HankenGrotesk_400Regular, HankenGrotesk_500Medium, HankenGrotesk_600SemiBold, useFonts } from "@expo-google-fonts/hanken-grotesk";
import { DarkTheme, DefaultTheme, NavigationContainer, createNavigationContainerRef, type Theme as NavTheme } from "@react-navigation/native";
import { createNativeStackNavigator } from "@react-navigation/native-stack";
import * as Linking from "expo-linking";
import { StatusBar } from "expo-status-bar";
import { useEffect, useMemo, useState } from "react";
import { AppState, View } from "react-native";
import { GestureHandlerRootView } from "react-native-gesture-handler";
import { SafeAreaProvider, useSafeAreaInsets } from "react-native-safe-area-context";
import { nativeBridge } from "../modules/helyx-ffi";
import { resolveBridge } from "./lib/bridge";
import { createMockBridge } from "./lib/mock";
import type { BootState } from "./lib/ota";
import { createOta, OtaProvider, useOta as useOtaBoot, type OtaState } from "./lib/otaRuntime";
import { secureStorage } from "./lib/secureStorage";
import { Store, StoreProvider, useAppState, useStore } from "./lib/store";
import { bootCodingAgent, PRODUCTS } from "./products/coding_agent";
import { BrandMark } from "./shell/BrandMark";
import { ProductsProvider } from "./shell/contributions";
import type { RootStack } from "./shell/navigation";
import { PairingScreen } from "./shell/PairingScreen";
import { ThreadScreen } from "./shell/ThreadScreen";
import { ThreadsScreen } from "./shell/ThreadsScreen";
import { Button, T } from "./shell/ui";
import { ThemeProvider, useTheme } from "./theme/ThemeProvider";

const Stack = createNativeStackNavigator<RootStack>();
const navigation = createNavigationContainerRef<RootStack>();

export default function App() {
  const [fontsLoaded] = useFonts({ HankenGrotesk_400Regular, HankenGrotesk_500Medium, HankenGrotesk_600SemiBold });
  const store = useMemo(() => new Store({ bridge: resolveBridge(nativeBridge(), () => createMockBridge()), storage: secureStorage }), []);
  const ota = useMemo(() => createOta(() => store.getState().server), [store]);
  const [boot, setBoot] = useState<BootState | null>(null);

  useEffect(() => {
    let live = true;
    void ota
      .boot()
      .catch(() => ({ safeMode: false, failedLaunches: 0 }))
      .then((b) => {
        if (!live) return;
        setBoot(b);
        if (!b.safeMode) bootCodingAgent();
        ota.startHeartbeat();
        void store.boot();
      });
    const sub = AppState.addEventListener("change", (s) => store.appStateChanged(s));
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
            <ProductsProvider value={boot && !boot.safeMode ? PRODUCTS : []}>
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

  // A `helyx://pair?link=` link pairs; a `helyx://thread/<id>` link opens the thread.
  const url = Linking.useURL();
  useEffect(() => {
    if (!url) return;
    if (url.startsWith("helyx://pair?")) void store.pair(url);
    const thread = /^helyx:\/\/thread\/([^/?#]+)/.exec(url);
    if (thread && navigation.isReady()) {
      void store.openThread(decodeURIComponent(thread[1]));
      navigation.navigate("Thread", { id: decodeURIComponent(thread[1]) });
    }
  }, [url, store]);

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
  if (!ota?.boot.safeMode) return null;
  return (
    <View style={{ paddingTop: insets.top + 8, paddingBottom: 10, paddingHorizontal: 16, backgroundColor: c.youSoft, gap: 8 }} accessibilityRole="alert">
      <T variant="ui" tone="ink">
        Safe mode. The last two starts failed, so the product layer is off.
      </T>
      <View style={{ flexDirection: "row", gap: 8 }}>
        <Button label="Roll back" kind="ink" onPress={() => void ota.controller.rollBack()} style={{ flex: 1 }} />
        <Button label="Repair chat" kind="quiet" onPress={() => store.draftNewThread("The last app update failed to start twice. Find the cause and fix it.")} style={{ flex: 1 }} />
      </View>
    </View>
  );
}


