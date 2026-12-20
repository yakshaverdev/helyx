// The pairing of a phone or another computer with the server: the URL that
// the QR code carries, the rule of a device name, and the line that a person
// reads for each error of `pair.create`, `pair.list`, and `pair.revoke`.

import { readPairLink, type PairLinkFault } from "../../../shared/pairing";

export { PAIR_LINK_PREFIX, validPeerName } from "../../../shared/pairing";

/** The prefix of the URL that the mobile app reads (`parse_link` of `clients/rust/ffi`). */
export const PAIR_URL_PREFIX = "helyx://pair?link=";

/** The line of a server that cannot pair, because it has no public listener. */
export const NO_PUBLIC_LISTENER = "Start the server with --public host:port to pair remote devices.";

/** The URL of a pairing link, for the QR code and the clipboard. */
export function pairUrl(link: string): string {
  return PAIR_URL_PREFIX + encodeURIComponent(link);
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

const PIN = /^[A-Za-z0-9_-]{43}$/;

/** What a pasted pairing link holds, or the line of its fault. */
export type ParsedPairLink = { ok: true; link: string; name: string; address: string } | { ok: false; error: string };

const FAULTS: Record<PairLinkFault, string> = {
  no_link: "the URL has no link",
  bad_escape: "the link is not valid",
  too_long: "the link is over its size",
  prefix: "the link does not start with helyx-pair:1:",
  base64: "the link body is not base64url",
  json: "the link body is not JSON",
  not_object: "the link is missing a field",
  field: "the link is missing a field",
  kind: "the link is not for a client",
  name: "the link name is not 1 to 64 bytes of a-z, 0-9, and _",
};

/**
 * Reads a pasted `helyx-pair:1:` link or `helyx://pair?link=` URL with the
 * rules of `parse_link` of `clients/rust/ffi`, so the field shows a fault
 * before the link goes to the server. The bridge checks the link again.
 */
export function parsePairLink(text: string): ParsedPairLink {
  const read = readPairLink(text);
  if (!read.ok) return { ok: false, error: FAULTS[read.fault] };
  if (!PIN.test(read.pin)) return { ok: false, error: "the link pin is not the base64url of 32 bytes" };
  const port = Number(/:(\d+)$/.exec(read.address)?.[1]);
  if (!(port >= 1 && port <= 65_535)) return { ok: false, error: "the link port is not 1 to 65535" };
  return { ok: true, link: read.link, name: read.name, address: read.address };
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
