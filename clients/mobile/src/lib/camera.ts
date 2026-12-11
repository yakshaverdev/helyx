// The camera of the pairing scan. The app asks for the camera only when the
// person taps Scan QR code.

import { CameraView, useCameraPermissions } from "expo-camera";

export { CameraView };

export interface CameraAccess {
  /** Null until the system answers. */
  granted: boolean | null;
  /** The system will not ask again: the person must open the Settings app. */
  blocked: boolean;
  request: () => Promise<boolean>;
}

export function useCameraAccess(): CameraAccess {
  const [status, request] = useCameraPermissions();
  return {
    granted: status ? status.granted : null,
    blocked: !!status && !status.granted && !status.canAskAgain,
    request: async () => (await request()).granted,
  };
}

/** True when a scanned code is a Helyx pairing link. */
export function isPairCode(data: string): boolean {
  const text = data.trim();
  return text.startsWith("helyx://pair?") || text.startsWith("helyx-pair:1:");
}
