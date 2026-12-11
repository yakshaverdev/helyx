import type { ExpoConfig } from "expo/config";

// The Helyx Code companion. The OTA bundles come from the self-hosted Helyx
// server: set HELYX_UPDATES_URL to its manifest endpoint at build time.
const updatesUrl = process.env.HELYX_UPDATES_URL ?? "https://helyx.local/ota/manifest";

const config: ExpoConfig = {
  name: "Helyx Code",
  slug: "helyx-code",
  scheme: "helyx",
  version: "0.1.0",
  orientation: "portrait",
  icon: "./assets/icon.png",
  userInterfaceStyle: "automatic",
  newArchEnabled: true,
  backgroundColor: "#fdfcfc",
  splash: { backgroundColor: "#fdfcfc", image: "./assets/icon.png", resizeMode: "contain" },
  runtimeVersion: { policy: "appVersion" },
  updates: {
    url: updatesUrl,
    enabled: true,
    checkAutomatically: "NEVER",
    fallbackToCacheTimeout: 0,
  },
  ios: {
    bundleIdentifier: "dev.helyx.mobile",
    supportsTablet: false,
    infoPlist: {
      NSCameraUsageDescription: "Helyx Code uses the camera to scan the pairing code of your server.",
      NSMicrophoneUsageDescription: "Helyx Code records your voice to dictate a prompt.",
      NSLocalNetworkUsageDescription: "Helyx Code connects to your Helyx server on the local network.",
      NSBonjourServices: ["_helyx._tcp"],
      ITSAppUsesNonExemptEncryption: false,
    },
  },
  android: {
    package: "dev.helyx.mobile",
    adaptiveIcon: { foregroundImage: "./assets/adaptive-icon.png", backgroundColor: "#fdfcfc" },
    permissions: ["android.permission.CAMERA", "android.permission.RECORD_AUDIO", "android.permission.INTERNET"],
    intentFilters: [
      {
        action: "VIEW",
        data: [{ scheme: "helyx", host: "pair" }, { scheme: "helyx", host: "thread" }],
        category: ["BROWSABLE", "DEFAULT"],
      },
    ],
  },
  plugins: [
    "expo-secure-store",
    "expo-font",
    "expo-updates",
    "expo-notifications",
    ["expo-camera", { cameraPermission: "Helyx Code uses the camera to scan the pairing code of your server.", recordAudioAndroid: false }],
    ["expo-audio", { microphonePermission: "Helyx Code records your voice to dictate a prompt." }],
  ],
};

export default config;
