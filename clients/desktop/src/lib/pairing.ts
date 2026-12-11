// The pairing of a phone or another computer with the server: the URL that
// the QR code carries, the rule of a device name, and the line that a person
// reads for each error of `pair.create`, `pair.list`, and `pair.revoke`.

/** The prefix of the URL that the mobile app reads (`parse_link` of `clients/rust/ffi`). */
export const PAIR_URL_PREFIX = "helyx://pair?link=";

/** A peer name, as `Pairing.name?/1` checks it: 1 to 64 bytes of a-z, 0-9, and `_`. */
const PEER_NAME = /^[a-z0-9_]{1,64}$/;

/** The line of a server that cannot pair, because it has no public listener. */
export const NO_PUBLIC_LISTENER = "Start the server with --public host:port to pair remote devices.";

/** The URL of a pairing link, for the QR code and the clipboard. */
export function pairUrl(link: string): string {
  return PAIR_URL_PREFIX + encodeURIComponent(link);
}

export function validPeerName(name: string): boolean {
  return PEER_NAME.test(name);
}

/** `iphone` while no peer has that name, else `mobile_` and 4 hex digits that no peer has. */
export function defaultPeerName(taken: readonly string[], random: () => number = Math.random): string {
  if (!taken.includes("iphone")) return "iphone";
  for (;;) {
    const name = `mobile_${Math.floor(random() * 0x10000).toString(16).padStart(4, "0")}`;
    if (!taken.includes(name)) return name;
  }
}

const LINES: Record<string, string> = {
  no_public_listener: NO_PUBLIC_LISTENER,
  unauthorized: NO_PUBLIC_LISTENER,
  not_paired: NO_PUBLIC_LISTENER,
  forbidden: "Only the owner of this server can pair devices. Connect with the server token.",
  unknown_op: "This server cannot pair devices. Update the Helyx server.",
  too_many_links: "Too many pairing codes wait. Let one expire, then try again.",
  bad_params: "The device name must be 1 to 64 characters of a-z, 0-9, and _.",
  timeout: "The server did not answer. Try again.",
  busy: "The server is busy. Try again.",
};

/** The line of an error of a pair op. A failed send gives its reason as `code: text`. */
export function pairingError(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  const code = /^([a-z_]+)(?::|$)/.exec(message)?.[1];
  return (code && LINES[code]) ?? message;
}

/** Whether the error says that the server has no public listener. */
export function needsPublicListener(error: unknown): boolean {
  return pairingError(error) === NO_PUBLIC_LISTENER;
}

/** `Expires in 9:42`, or `Expired`, for a link that expires at `expiresAt` (POSIX ms). */
export function expiryLabel(expiresAt: number, now: number): string {
  const left = Math.ceil((expiresAt - now) / 1000);
  if (left <= 0) return "Expired";
  const minutes = Math.floor(left / 60);
  const seconds = left % 60;
  return `Expires in ${minutes}:${String(seconds).padStart(2, "0")}`;
}
