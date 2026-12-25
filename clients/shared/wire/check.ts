// Schema value checks for wire protocol 1 (`docs/features/wire-protocol.md`).
// Every violation throws `ProtocolBreakError`.

import { MAX_ID_BYTES, MAX_UI_BLOCK_BYTES, utf8ByteLength } from "./bounds";
import { ProtocolBreakError, type JsonObject } from "./types";

export function broken(what: string): never {
  throw new ProtocolBreakError(what);
}

export function isPlainObject(value: unknown): value is JsonObject {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function asObject(value: unknown, what: string): JsonObject {
  if (!isPlainObject(value)) broken(what);
  return value;
}

export function hasKey(map: JsonObject, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(map, key);
}

/** Required key: must exist on `map` (value may be `null`). */
export function reqField(map: JsonObject, key: string, what: string): unknown {
  if (!hasKey(map, key)) broken(what);
  return map[key];
}

/** Optional key: absent and `null` are both treated as `undefined`. */
export function optional(map: JsonObject, key: string): unknown {
  if (!hasKey(map, key)) return undefined;
  const v = map[key];
  return v === null ? undefined : v;
}

export function reqString(map: JsonObject, key: string, what: string): string {
  const v = reqField(map, key, what);
  if (typeof v !== "string") broken(what);
  return v;
}

export function optString(map: JsonObject, key: string, what: string): string | null {
  const v = optional(map, key);
  if (v === undefined) return null;
  if (typeof v !== "string") broken(what);
  return v;
}

export function reqStringOrNull(map: JsonObject, key: string, what: string): string | null {
  const v = reqField(map, key, what);
  if (v === null) return null;
  if (typeof v !== "string") broken(what);
  return v;
}

/** Wire `id`: a UTF-8 string of 1 to 64 bytes. */
export function reqId(map: JsonObject, key: string, what: string): string {
  const s = reqString(map, key, what);
  const len = utf8ByteLength(s);
  if (len < 1 || len > MAX_ID_BYTES) broken(what);
  return s;
}

/** Wire non-negative integer (`int` of the schema). Normalizes `-0` to `0`. */
export function asNonNegInt(value: unknown, what: string): number {
  if (typeof value !== "number" || !Number.isFinite(value) || !Number.isInteger(value) || value < 0) {
    broken(what);
  }
  return value === 0 ? 0 : value;
}

/** Exact sequence number: non-negative safe integer so `seq + 1` is exact. */
export function reqSeq(map: JsonObject, key: string, what: string): number {
  const v = reqField(map, key, what);
  if (typeof v !== "number" || !Number.isSafeInteger(v) || v < 0) {
    broken(what);
  }
  return v === 0 ? 0 : v;
}

export function reqInt(map: JsonObject, key: string, what: string): number {
  return asNonNegInt(reqField(map, key, what), what);
}

export function reqIntOrNull(map: JsonObject, key: string, what: string): number | null {
  const v = reqField(map, key, what);
  if (v === null) return null;
  return asNonNegInt(v, what);
}

export function optInt(map: JsonObject, key: string, what: string): number | null {
  const v = optional(map, key);
  if (v === undefined) return null;
  return asNonNegInt(v, what);
}

/** Wire non-negative finite number (`number` of the schema, e.g. cost). */
export function asNonNegNumber(value: unknown, what: string): number {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) {
    broken(what);
  }
  return value === 0 ? 0 : value;
}

export function reqBool(map: JsonObject, key: string, what: string): boolean {
  const v = reqField(map, key, what);
  if (typeof v !== "boolean") broken(what);
  return v;
}

export function optBool(map: JsonObject, key: string, what: string): boolean {
  const v = optional(map, key);
  if (v === undefined) return false;
  if (typeof v !== "boolean") broken(what);
  return v;
}

export function reqOneOf<const T extends string>(
  map: JsonObject,
  key: string,
  allowed: readonly T[],
  what: string,
): T {
  const v = reqString(map, key, what);
  if (!(allowed as readonly string[]).includes(v)) broken(what);
  return v as T;
}

export function optOneOf<const T extends string>(
  map: JsonObject,
  key: string,
  allowed: readonly T[],
  what: string,
): T | null {
  const v = optional(map, key);
  if (v === undefined) return null;
  if (typeof v !== "string" || !(allowed as readonly string[]).includes(v)) broken(what);
  return v as T;
}

export function reqArray(map: JsonObject, key: string, what: string): unknown[] {
  const v = reqField(map, key, what);
  if (!Array.isArray(v)) broken(what);
  return v;
}

export function reqListOf<T>(
  map: JsonObject,
  key: string,
  what: string,
  parseItem: (item: unknown) => T,
): T[] {
  return reqArray(map, key, what).map(parseItem);
}

export function reqStrings(map: JsonObject, key: string, what: string): string[] {
  return reqListOf(map, key, what, (item) => {
    if (typeof item !== "string") broken(what);
    return item;
  });
}

const UI_BLOCK_KIND_RE = /^[a-z0-9_]{1,64}$/;

/** Checks a UI block envelope (`kind`, `text`, optional boolean `cut`). */
export function checkUiBlockEnvelope(value: unknown): JsonObject {
  const map = asObject(value, "ui block");
  const kind = reqString(map, "kind", "ui block kind");
  if (!UI_BLOCK_KIND_RE.test(kind)) broken("ui block kind");
  reqString(map, "text", "ui block text");
  if (hasKey(map, "cut") && typeof map.cut !== "boolean") {
    broken("ui block cut");
  }
  return map;
}

/** Checks a result UI block envelope and its 65,536-byte JSON bound. */
export function checkUiBlock(value: unknown): JsonObject {
  const map = checkUiBlockEnvelope(value);
  const encoded = JSON.stringify(map);
  if (utf8ByteLength(encoded) > MAX_UI_BLOCK_BYTES) {
    broken("ui block size");
  }
  return map;
}
