// The key-value store of the device: the iOS Keychain or the Android
// Keystore, through expo-secure-store. It holds the paired server, its
// routes, the token of a local server, and small preferences.

import * as SecureStore from "expo-secure-store";

export interface KeyValue {
  get(key: string): Promise<string | null>;
  set(key: string, value: string): Promise<void>;
}

export const secureStorage: KeyValue = {
  get: (key) => SecureStore.getItemAsync(key),
  set: (key, value) => (value ? SecureStore.setItemAsync(key, value) : SecureStore.deleteItemAsync(key)),
};
