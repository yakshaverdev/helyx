// Deterministic in-memory `Tunnel` for unit tests and mock/preview modes.
// Pure TypeScript, zero external imports.

import type { JsonObject, Tunnel, TunnelEvent, TunnelStatus } from "./types";

export interface OutboundBatch {
  epoch: number;
  frames: string[];
}

export interface BrokenConnection {
  epoch: number;
  reason: string;
}

/**
 * In-memory `Tunnel` that records outbound frames & protocol breaks and lets
 * tests or local preview modes emit ordered `TunnelEvent`s with explicit epochs.
 * Replays the active epoch's current status on `onEvent` attach (ADR 0019 §2).
 */
export class FakeTunnel implements Tunnel {
  private readonly listeners = new Set<(event: TunnelEvent) => void>();
  private currentEpoch = 0;
  private lastStatus: TunnelStatus | null = null;
  readonly sent: OutboundBatch[] = [];
  readonly broken: BrokenConnection[] = [];
  /** Optional handler invoked synchronously whenever `send(epoch, frames)` is called. */
  onSend?: (epoch: number, frames: string[]) => void;

  get epoch(): number {
    return this.currentEpoch;
  }

  onEvent(listener: (event: TunnelEvent) => void): () => void {
    this.listeners.add(listener);
    if (this.currentEpoch > 0 && this.lastStatus !== null) {
      listener({ epoch: this.currentEpoch, kind: "status", status: this.lastStatus });
    }
    return () => {
      this.listeners.delete(listener);
    };
  }

  send(epoch: number, frames: string[]): void {
    this.sent.push({ epoch, frames: frames.slice() });
    this.onSend?.(epoch, frames);
  }

  breakConnection(epoch: number, reason: string): void {
    this.broken.push({ epoch, reason });
  }

  /** Starts a new connection epoch and emits `{ kind: "connected", extensions, remote }`. */
  connect(extensions: string[] = [], remote: string | null = null): number {
    this.currentEpoch++;
    this.emitStatus({ kind: "connected", extensions, remote }, this.currentEpoch);
    return this.currentEpoch;
  }

  emitStatus(status: TunnelStatus, epoch = this.currentEpoch): void {
    if (epoch >= this.currentEpoch) {
      this.currentEpoch = epoch;
      this.lastStatus = status;
    }
    this.emit({ epoch, kind: "status", status });
  }

  emitFrames(frames: (string | JsonObject)[], epoch = this.currentEpoch): void {
    const encoded = frames.map((f) => (typeof f === "string" ? f : JSON.stringify(f)));
    this.emit({ epoch, kind: "frames", frames: encoded });
  }

  emit(event: TunnelEvent): void {
    for (const listener of [...this.listeners]) {
      listener(event);
    }
  }

  /** All outbound frames sent so far, flattened and JSON-parsed. */
  sentJson(): JsonObject[] {
    const out: JsonObject[] = [];
    for (const batch of this.sent) {
      for (const frame of batch.frames) {
        out.push(JSON.parse(frame) as JsonObject);
      }
    }
    return out;
  }

  /** Clears recorded outbound batches and returns the parsed frames that were queued. */
  drainSentJson(): JsonObject[] {
    const out = this.sentJson();
    this.sent.length = 0;
    return out;
  }
}
