# Coworker Agent Landscape & Architecture Research

Research date: 2026-12-11. Grounded in DeepWiki code exploration of public open-source coworker-agent repositories (`elie222/rakazo`, `milind-soni/OpenMausBot`, `CopilotKit/OpenBot`, `NousResearch/hermes-agent`, `understudy-ai/understudy`, `leeguooooo/chrome-use`, `fayazara/coworkers`) and public documentation/reviews of Grok Bot.

## Why Grok Bot Resonates

Grok Bot shifts the interaction model from a request-response chatbot to a **persistent, screen-bearing team of digital coworkers**:

1. **Always-on computer with a real logged-in browser:** Each bot operates against a persistent Linux filesystem, terminal, and stateful Chromium profile. It works while the user's laptop is closed and operates SaaS portals that expose no API.
2. **Live View + Take Control:** A live screen view streams beside the conversation. When the bot hits SSO, 2FA, passkeys, or a CAPTCHA, it pauses and asks the user to take control, complete the step directly, and hand control back.
3. **Teach-by-Demonstration → Skills & Routines:** Performing a multi-step workflow once produces a reusable skill that can be invoked manually or triggered on a schedule or external event.
4. **Named Team Bots:** Persistent named peers with distinct personas and roles that collaborate in group threads rather than disposable subagents.
5. **Auto Review & Approvals:** An independent safety pass evaluates external side effects before execution, prompting with *Allow once*, *Always allow* (durable rule), or *Deny*.

Known pain points in Grok Bot where a self-hosted BEAM architecture can be stronger:

- **Shared trust boundary:** Bots on one account share a single VM and login state; an inbox bot reading untrusted email is not isolated from sensitive browser sessions.
- **Runaway routine token spend:** Short-interval triggers and polling routines can exhaust weekly limits silently.
- **Model lock-in & closed channels:** Tied to one model family without native self-hosted gateways (Telegram, Discord, custom webhooks).

## DeepWiki Code Findings Across 2026 OSS Implementations

### 1. Computers, Screen Streaming & Exclusive Takeover Leases

| Project | Implementation pattern |
|---|---|
| `elie222/rakazo` | Separates agent execution from computer runtimes behind `SandboxProvider` (Docker, E2B, Daytona, Boat). Explicitly distinguishes **Team Computer** (shared workspace & OS user, separate X11 display + bot-keyed Chrome profile = *organization, not isolation*) from **Private Computer** (isolated VM/container). Screen viewing and screen control use **separate revocable capabilities**; teardown disconnects viewers before reusing a display slot. Takeover acquires an exclusive control lease and is rejected during an active execution lease except when the run state is `waiting_takeover` (`request_takeover`). |
| `CopilotKit/OpenBot` | Runs isolated `agent-computer` containers (Chromium + workspace + profile), deriving per-computer tokens from `COMPUTER_TOKEN` so one bot's token cannot access another computer, and stripping DB/server secrets from the container. Supports `COMPUTER_RUNTIME=runsc` (gVisor). Passive preview polling is separate from a low-latency Chrome screencast socket (`live-screen.tsx`) for human driving. While a human holds control, mutating bot actions are **refused rather than queued** (`shared/bot-browser.ts`). |
| `milind-soni/OpenMausBot` | Supports local VM containers, host computer, browser, and cloud desktops (`server/container-computer.ts`, `server/local-computer.ts`, `server/vps-computer.ts`). In Cloud home, `server/bot-box/` runs engines, shell commands, and MCP servers inside unprivileged **bubblewrap (`bwrap`)**, while `server/bot-box/broker.ts` substitutes short-lived per-process tokens so real provider keys remain on the host. |
| `fayazara/coworkers` | Per-bot persistent Chromium session with a minimal **"Take over" → "I'm done"** handoff loop when blocked by sign-in or human verification. |

### 2. Three Distinct Secret Paths & Response Redaction

`elie222/rakazo` (`docs/bot-secrets.md`, `bot-secrets.ts`, `run-tools-computer.ts`) splits secret handling into three distinct mechanisms rather than one catch-all proxy:

1. **HTTP API credentials (`secret_request`):** Encrypted in the vault; the model holds only an opaque reference name. The backend decrypts and injects auth headers after origin checks, redirect checks, and approval checks, then **redacts the secret from HTTP responses** so an echo endpoint cannot reflect tokens back into model context.
2. **Browser logins, cards & OTPs (`resolveLoginFill`, `resolveCodeFill`, `resolveVaultCardFill`):** Typed directly via CDP after checking page origin and input field type, never passing through model text. *(Caveat documented in `rakazo`: if the bot also has shell/CDP debugging access in the same container, code inside the container could inspect the filled DOM field.)*
3. **Command/shell environment credentials:** Explicitly separated from vault-only secrets because code running inside the shell can read its own environment.

`CopilotKit/OpenBot` similarly encrypts vault credentials at rest with a 32-byte `KEY_ENCRYPTION_KEY`, never returns secrets from APIs, redacts them from audit events, and separates deployment-wide MCP tokens from per-user OAuth tokens (e.g., Google Drive, Notion).

### 3. Approval Gates, Effect Idempotency & Audit Trails

- **Idempotent effect ledger (`elie222/rakazo`):** `gateToolCall` tracks an effect key, claim, and persisted result before running side-effecting tool handlers so crash/resume never double-executes an action (e.g., sending an email twice).
- **Fail-closed Auto Review (`elie222/rakazo`):** `DecisionAutoReviewProvider` returns `pass | ask | error`. Missing or low-confidence decisions fail closed to `ask`. Unattended approval cards expire after 30 minutes. Hard block rules and spending limits hold even under `Never ask` mode.
- **Scoped `Always allow` with hard exclusions (`milind-soni/OpenMausBot`, `elie222/rakazo`):** Remembered grants are scoped to `(bot, provider, mcp_server, tool, server_config)` and explicitly excluded for outbound sends, computer control, and child-instruction edits (`set_child_instructions`), which only offer *Allow once* / *Deny*.
- **Server-side policy + dry-run + separate audit (`CopilotKit/OpenBot`):** Policy never evaluates inside the computer container; empty policy permits nothing; evaluation failures fail closed; `dry-run` records decisions while allowing actions through; durable audit logs are stored separately from conversation activity.

### 4. Teach-by-Demonstration & Skill Compilation

- **Semantic dual-track capture (`understudy-ai/understudy`):** `/teach start` records both video keyframes (with scene-change clustering) and Accessibility API semantic events (`GuiDemonstrationRecorder`), stripping recording-control noise. `VideoTeachAnalyzer` compiles a structured draft (`packages/core/src/task-drafts.ts`) capturing preconditions, reset signals, and adaptive route options (preferring native tool/API routes over GUI when available, keeping observed GUI steps as fallback hints rather than brittle pixel coordinates). `/teach validate` runs a live trial against the draft before publishing a workspace `SKILL.md`.
- **Anti-poisoning guard (`elie222/rakazo`):** Auto Review treats saving a skill as a memory write that requires review whenever it could steer future unattended runs beyond the owner's instructions.
- **Browser tab scoping (`leeguooooo/chrome-use`):** Assigns session-owned colored Chrome tab groups (`agentGroup`) so concurrent agent sessions stay visually and logically isolated inside a real logged-in browser.

### 5. Self-Improving Skills, Prompt Caching & Memory Hygiene

- **3-tier prompt assembly (`NousResearch/hermes-agent`, `build_system_prompt_parts()`):** Orders prompt sections strictly `stable` (identity + pinned skills) → `context` (project files first, **worktree-dependent paths after** to share the longest prompt-cache prefix across worktrees) → `volatile` (skills index, memory, runtime timestamp).
- **Frozen prompt snapshots:** Mid-session writes to `MEMORY.md` (default 2,200 char cap) and `USER.md` (1,375 char cap) persist to disk immediately without mutating the current session's system prompt (preserving KV/prompt cache hits until the next session or compaction boundary). SQLite FTS5 is kept separate for searchable conversation transcripts.
- **Progressive skill disclosure & staged review (`NousResearch/hermes-agent`):** System prompt carries only a compact skills index; `skill_view` loads full `SKILL.md` + `scripts/`/`references/` on demand. Post-turn background review updates existing class-level skills before creating new ones, stages writes via `/skills pending|diff|approve` (`skills.write_approval`), and forbids recreating locked skills under a new name.
- **Unreviewed-memory quarantine (`CopilotKit/OpenBot`):** Bot-formed or imported memories remain withheld from turns and recall until human confirmation, mitigating indirect prompt injection.

### 6. Multi-Bot Rooms & Routines

- **In-chat vs. alongside routines (`elie222/rakazo`, `docs/routines.md`):** Distinguishes routines that wait for the bot's active turn ("in-chat") from concurrent independent runs ("alongside" — always used for file, command, webhook, Git, and email change-watches).
- **Private bot thread + shared room transcript (`CopilotKit/OpenBot`):** Each bot in a group chat maintains its own private reasoning/tool thread (`group_bot_threads`) while attributed final replies appear in one shared room transcript (`group_messages`).
- **Bounded group coordination (`milind-soni/OpenMausBot`):** `coordinate_bots` caps 1–4 recipients, posts the brief once, runs recipients sequentially per room targeting each speaker's own computer container, queues busy recipients with a bounded wait note to prevent room deadlocks, and caps `maxTurnToolCalls` (default 200).

## Mapping to Helyx (Zero Core Bloat)

Helyx already owns the hard always-on substrate in one BEAM/OTP release: `Helyx.Hub` (cron + IANA timezone schedules, webhooks, subscriptions, wake tasks, FTS5 search), `Helyx.Memory`, `Helyx.Skills`, `Helyx.Tool.MCP`, `Helyx.Hook.Approval`, `Helyx.Tool.RequestSecret`, `Helyx.Ledger`, `Helyx.Push`, and the product-neutral Quiet Board shell on Desktop (Tauri v2) and Mobile (Expo React Native).

Building a coworker-agent product ("Helyx Cowork" / named bots) on Helyx requires **no changes to `Helyx.Core`** — only seven cohesive plugin/Hub additions:

| # | Capability | Helyx Placement | Key Design Constraints from Research |
|---|---|---|---|
| 1 | **Stateful Browser + Live View + Take Control** | `Helyx.Tool.Browser` + CDP screencast route | Separate view vs. control revocable tokens; exclusive takeover lease (`waiting_takeover`) refusing bot mutations while human drives; implemented on existing `Helyx.Hook.ask/1` + Marigold `Needs you` push alert. |
| 2 | **Pluggable Sandbox Behaviour** | `Helyx.Sandbox` (`LocalProfile`, `Bubblewrap`, `Docker`, `gVisor`) | Explicit trust boundary (`Team` vs. `Private` computer); derived per-computer tokens; no server DB/API keys inside containers; egress allowlists blocking metadata endpoints. |
| 3 | **3-Path Credential Vault** | `Helyx.Vault` (extending `Helyx.Tool.RequestSecret`) | Opaque credential handles for LLM; HTTP `secret_request` with origin/redirect checks + response redaction; CDP origin-checked login fill; separate shell-env secrets. |
| 4 | **Approval Gate Upgrades** | `Helyx.Hook.Approval` | Idempotent effect key/claim ledger; fail-closed `UtilityModel` Auto Review; hard `Helyx.Ledger` spending limits; scoped `Always allow` excluding sends, takeover, and skill/instruction writes; separate audit table. |
| 5 | **Named Team Bots & Alongside Routines** | `Helyx.Hub` (`bots`, `group_bot_threads`, `group_messages`) | Private per-bot threads + attributed shared room transcript; bounded 1–4 responder coordination; `in_chat` vs. `alongside` routine execution; per-routine budget circuit breakers. |
| 6 | **3-Tier Prompt Cache & Self-Improving Skills** | `Helyx.ModelContext` + `Helyx.Skills` | Strict `stable → context (project before worktree) → volatile` order; frozen mid-session memory snapshots (`USER.md`/`MEMORY.md` caps); staged skill review & unreviewed-memory quarantine; dual-track `/teach` → validated `SKILL.md`. |
| 7 | **Channel Gateways & OAuth Connectors** | `Helyx.Channel.{Telegram,Discord,Slack,Email}` | Thin adapters routing external messages into `Helyx.Hub` records/threads alongside existing `Helyx.Tool.MCP`. |
