import type { ExpoConfig } from "expo/config";
import pkg from "./package.json";

const easProjectId = process.env.EAS_PROJECT_ID;

const config: ExpoConfig = {
  name: "Helyx Code",
  slug: "helyx-code",
  scheme: "helyx",
  version: pkg.version,
  orientation: "portrait",
  icon: "./assets/icon.png",
  userInterfaceStyle: "automatic",
  backgroundColor: "#fdfcfc",
  ...(easProjectId ? { extra: { eas: { projectId: easProjectId } } } : {}),
  ios: {
    bundleIdentifier: "dev.helyx.mobile",
    supportsTablet: false,
    infoPlist: {
      NSCameraUsageDescription: "Helyx Code uses the camera to scan the pairing code of your server.",
      NSLocalNetworkUsageDescription: "Helyx Code connects to your Helyx server on the local network.",
      NSBonjourServices: ["_helyx._tcp"],
      ITSAppUsesNonExemptEncryption: false,
    },
  },
  android: {
    package: "dev.helyx.mobile",
    adaptiveIcon: { foregroundImage: "./assets/adaptive-icon.png", backgroundColor: "#83e4c4" },
    permissions: ["android.permission.CAMERA", "android.permission.INTERNET"],
    intentFilters: [
      {
        action: "VIEW",
        data: [{ scheme: "helyx", host: "pair" }, { scheme: "helyx", host: "thread" }],
        category: ["BROWSABLE", "DEFAULT"],
      },
    ],
  },
  plugins: [
    ["expo-splash-screen", { backgroundColor: "#83e4c4", image: "./assets/adaptive-icon.png", resizeMode: "contain" }],
    "expo-secure-store",
    "expo-font",
    "expo-notifications",
    ["expo-camera", { cameraPermission: "Helyx Code uses the camera to scan the pairing code of your server.", microphonePermission: false, recordAudioAndroid: false }],
  ],
};

export default config;
