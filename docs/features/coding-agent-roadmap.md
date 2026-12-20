# Coding Agent Roadmap

Accepted scope & sequencing for evolving Helyx and its reference `apps/coding_agent` into a daily-drivable, native control plane across desktop (Tauri v2, ADR 0017), mobile (Expo/React Native, ADR 0018), and TUI.

Grounded in [ADR 0015](../adr/0015-malleable-products.md) and [ADR 0016](../adr/0016-simplification-reset.md).

## Architectural Principles

- **Core stays small:** Only session/turn/event execution, `Helyx.Store` (SQLite WAL), OTP supervision, and the 6 interfaces (`Provider`, `Tool`, `ModelContext`, `Compaction`, `Memory`, `Hook`).
- **Bare Shell vs. Product Views:** `clients/rust/core` + `net` + `ffi` and the bare desktop (`clients/desktop`) / mobile (`clients/mobile`) shells own universal agent UX (inbox, transcript, multimodal composer, voice, asks, pairing, settings) and expose **4 concrete extension slots** (session card badges/actions, new-session options, composer bar controls, right/bottom drawer tabs). Coding-specific surfaces (worktrees, diff/Git/PR drawer, PTY terminal, device panel, file viewer) compose on top from `apps/coding_agent/`.
- **Unified Provider UX:** Users configure Providers once (CLI subscriptions *or* API keys). Every feature needing a fast/small model (voice cleanup, auto-titling, commit/PR summaries, handoff) picks from configured available models.
- **Generic Bundled Plugins:** Capabilities useful to all Helyx products (such as `Helyx.Voice` for STT/TTS, server `/mcp` bridge, Linked Environments & Device Nodes) live in `plugins/bundled/`.

---

## Milestone 1: Daily-Driver Control Plane (Desktop + Server + Wire)

Goal: Daily-drive `apps/coding_agent` on macOS for single-repo and worktree development.

1. **Unified Providers & `providers.list` wire op**
   - Bundle standard API-key providers (`OpenAI`, `Anthropic`, `OpenRouter`, custom OpenAI-compatible) alongside `ClaudeCode` and `Codex` subscriptions.
   - Expose `providers.list` over the wire returning configured providers and available models.
   - Add a small `utility_model` helper over `Helyx.Provider` for fast-model tasks (auto-titling, commit/PR messages, voice cleanup).
2. **Inbox Session Lifecycle & Actor Attribution (`Helyx.Hub` + Wire + `clients/rust/core`)**
   - Build on `#957` with inbox metadata: Working / Active / Waiting / Unread, **Pin / Snooze / Settle / Archive**, server auto-settle, and 5-second `Mod+Z` undo.
   - Add `actor` attribution metadata on prompts, steers, approvals, and events.
3. **Server `/mcp` Bridge & Harness Permission / Plan Modes**
   - Per-session bearer-token HTTP `/mcp` server with deferred `tool_search` so external harnesses (`ClaudeCode`, `Codex`) can invoke Helyx tools cleanly (ADR 0016 §3).
   - Map 4 runtime permission modes (`supervised`, `auto-accept-edits`, `auto`, `full-access`) and basic `plan` interaction mode to both harnesses.
4. **First-Class Worktrees (`apps/coding_agent` + Wire)**
   - Wire ops for creating, listing, inspecting dirty state, and cleaning up worktrees on settle (extending `Helyx.Worktree` with branch prefixes, base branch selection, and `.helyx/worktree-setup`).
5. **Bare Shell Extension Slots & Coding Agent Diff/Git Drawer**
   - Extract the 4 bare-shell extension slots from `helyx-desktop`.
   - Build the Coding Agent's **Diff & Git drawer** (turn-scoped, uncommitted, and branch diffs + one-click Commit / Push / Open PR).

---

## Milestone 2: Mobile Pairing, `Helyx.Voice` & Composer Micro-UX

Goal: Seamless desktop + iPhone workflow with local/hybrid dictation and fast triage.

- **QR / `helyx://pair` Deep-Link Pairing & Multi-Route Failover:** Build on `#956` with QR/deep-link onboarding in iOS + Desktop Settings, TLS cert pinning, and automatic LAN ↔ Tailscale failover in `helyx-client-net`.
- **Notification Webhook Hook:** Lightweight hook for self-hosters (ntfy/Pushover/etc.) + polished macOS desktop notifications.
- **`Helyx.Voice` Bundled Plugin (`Helyx.Voice.Transcriber` + `Helyx.Voice.Synthesizer`):**
  - Local OSS GGUF streaming ASR (Nemotron 3.5 ASR / Whisper + Silero VAD, `~/.helyx/speech/models/` verified cache, GPU→CPU fallback, idle auto-unload), on-device Apple Speech, and Cloud STT.
  - Composer UX: `Mod+Shift+D` (Auto/Hold/Toggle), send-while-recording auto-submit, explicit language override, 100-entry personal/project technical dictionaries, and optional fast-model transcript cleanup using any configured provider's small model.
- **Composer & Conversation Micro-UX:** `/btw` non-interrupting side chats, **Handoff** to fresh session, multimodal attachments (images/files, 32 KiB paste-to-file, HEIC→JPEG), Prompt Stash (`Mod+S`), Cite with comments, and `Cmd+K` Command Palette (SQLite FTS5 search).

---

## Milestone 3: Checkpoints, Embedded Terminal & Devices

Goal: Safe rewind, drop-in shell, and live simulator/browser verification.

- **Linked Helyx Servers & Device Nodes (`node.invoke`):** Complete ADR 0016 §2 pairing & forwarding using the existing Ed25519 pairing flow.
- **Extended Typed UI Blocks (ADR 0011):** `secret` (`request_secret`), `plan`, `diagram` (Mermaid), `media` (image/video).
- **Turn Checkpoints & Revert (`apps/coding_agent`):** Hidden Git ref checkpoints per turn; rewind conversation-only or files + conversation.
- **Per-Thread Embedded PTY Terminal (`apps/coding_agent`):** Interactive PTY bound to session cwd/worktree, streamed over the wire (GPUI via `alacritty_terminal`).
- **Device Panel (`apps/coding_agent`):** `device_list` / `device_open` / `device_screenshot` + live frame stream from any paired Mac Device Node hosting iOS Simulator / Android Emulator.
- **Basic Preview Browser (`preview_*`):** Local browser verification MCP toolkit.

---

## Milestone 4: Polish & Phase-2 Voice

- `Helyx.Voice` **TTS / Read Aloud** (Kokoro / Qwen3-TTS local GGUF + system/cloud voices + mobile background playback).
- **File Tree & Quick Viewer** drawer tab in `apps/coding_agent`.
- **`clients/mobile/src/products/coding_agent`:** Product views (Changes/Diff sheet, Worktree/branch controls, Context strip, Settings) composed over the Expo/React Native bare shell (ADR 0018).
