import type { ExpoConfig } from "expo/config";
import pkg from "./package.json";

// The Helyx Code companion. expo-updates marks a downloaded bundle ready in
// SQLite before JS runs, so only enable OTA when both HELYX_UPDATES_URL (HTTPS
// with a CA-trusted cert) and HELYX_UPDATES_CODE_SIGNING_CERT (local file path
// to the build-pinned PEM certificate file for native pre-commit manifest
// verification) are configured.
const updatesUrl = process.env.HELYX_UPDATES_URL;
const updatesCodeSigningCert = process.env.HELYX_UPDATES_CODE_SIGNING_CERT;
const updatesCodeSigningKeyId = process.env.HELYX_UPDATES_CODE_SIGNING_KEYID ?? "main";
const updatesEnabled = Boolean(updatesUrl && updatesCodeSigningCert);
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
  runtimeVersion: { policy: "appVersion" },
  updates: {
    url: updatesUrl ?? "https://helyx.local/ota/manifest",
    enabled: updatesEnabled,
    checkAutomatically: "NEVER",
    fallbackToCacheTimeout: 0,
    ...(updatesEnabled
      ? {
          codeSigningCertificate: updatesCodeSigningCert,
          codeSigningMetadata: {
            keyid: updatesCodeSigningKeyId,
            alg: "rsa-v1_5-sha256" as const,
          },
        }
      : {}),
  },
  ...(easProjectId ? { extra: { eas: { projectId: easProjectId } } } : {}),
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
    adaptiveIcon: { foregroundImage: "./assets/adaptive-icon.png", backgroundColor: "#83e4c4" },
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
    ["expo-splash-screen", { backgroundColor: "#83e4c4", image: "./assets/adaptive-icon.png", resizeMode: "contain" }],
    "expo-secure-store",
    "expo-font",
    "expo-updates",
    "expo-notifications",
    ["expo-camera", { cameraPermission: "Helyx Code uses the camera to scan the pairing code of your server.", recordAudioAndroid: false }],
    ["expo-audio", { microphonePermission: "Helyx Code records your voice to dictate a prompt." }],
  ],
};

export default config;
