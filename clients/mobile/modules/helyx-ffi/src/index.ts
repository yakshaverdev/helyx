// Thin Expo native module face for `HelyxFfi`:
// exposes raw transport lifecycle and ordered `TunnelEvent` delivery over
// UniFFI `Tunnel`, then wraps it in `createWireMobileBridge` (`clients/shared/wire/`).

import { requireOptionalNativeModule, type EventSubscription } from "expo-modules-core";
import type { TunnelEvent } from "../../../../shared/wire";
import { createWireMobileBridge, type Bridge, type MobileTunnelTransport } from "../../../src/lib/bridge";
import type { Route } from "../../../src/lib/types";

type Events = { onEvent: (payload: { connId: number; json: string }) => void };

export interface HelyxFfiNative {
  connectLocal(connId: number, address: string, port: number, token: string, fallbacks: Route[]): Promise<void>;
  connectPair(connId: number, link: string, fallbacks: Route[]): Promise<string>;
  connectPaired(connId: number, name: string, fallbacks: Route[]): Promise<void>;
  disconnect(connId: number | null): Promise<void>;
  forgetPairing(name: string): Promise<void>;
  pairingName(link: string): Promise<string>;
  pairingPin?(name: string): Promise<string | null>;
  send(connId: number, epoch: number, frames: string[]): Promise<void>;
  breakConnection(connId: number, epoch: number, reason: string): Promise<void>;
  becameActive(connId: number): Promise<void>;
  hasOtaCodeSigning(): boolean;
  verifyEd25519(publicKey: string, message: string, signature: string): boolean;
  addListener<E extends keyof Events>(event: E, listener: Events[E]): EventSubscription;
}

/** The native module, or null when the app runs without it (Expo Go, web). */
export const HelyxFfi = requireOptionalNativeModule<HelyxFfiNative>("HelyxFfi");

/** Thin native tunnel transport adapter, or null when not compiled in. */
export function nativeTransport(): MobileTunnelTransport | null {
  const m = HelyxFfi;
  if (!m) return null;
  return {
    connectLocal: (connId, address, port, token, fallbacks) => m.connectLocal(connId, address, port, token, fallbacks),
    connectPair: (connId, link, fallbacks) => m.connectPair(connId, link, fallbacks),
    connectPaired: (connId, name, fallbacks) => m.connectPaired(connId, name, fallbacks),
    disconnect: (connId) => m.disconnect(connId),
    forgetPairing: (name) => m.forgetPairing(name),
    pairingName: (link) => m.pairingName(link),
    pairingPin: (name) => (typeof m.pairingPin === "function" ? m.pairingPin(name) : Promise.resolve(null)),
    send: (connId, epoch, frames) => m.send(connId, epoch, frames),
    breakConnection: (connId, epoch, reason) => m.breakConnection(connId, epoch, reason),
    becameActive: (connId) => m.becameActive(connId),
    addEventListener: (listener) => {
      const sub = m.addListener("onEvent", ({ connId, json }) => {
        let parsed: TunnelEvent;
        try {
          parsed = JSON.parse(json) as TunnelEvent;
        } catch {
          return;
        }
        listener(connId, parsed);
      });
      return () => sub.remove();
    },
  };
}

/** Full Mobile `Bridge` over the native `HelyxFfi` tunnel + `WireClient`, or null when not compiled in. */
export function nativeBridge(): Bridge | null {
  const transport = nativeTransport();
  return transport ? createWireMobileBridge(transport) : null;
}

/** True when the native binary embeds an Expo code-signing certificate for OTA bundles. */
export function hasOtaCodeSigning(): boolean {
  try {
    return HelyxFfi?.hasOtaCodeSigning() ?? false;
  } catch {
    return false;
  }
}

/** Verifies an Ed25519 signature over UTF-8 `message` (base64url public key and signature) via native Rust `ring`. */
export function verifyEd25519(publicKey: string, message: string, signature: string): boolean {
  try {
    return HelyxFfi?.verifyEd25519(publicKey, message, signature) ?? false;
  } catch {
    return false;
  }
}
