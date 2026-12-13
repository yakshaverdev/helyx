# Inky in Helyx Code

Product brief for the [launch proposal](../launch.md). This describes proposed work. It does not change the architecture decisions or define a new Core interface.

## What a person should be able to do

Open Inky from any thread or the command palette. Ask about the current product. Ask for a change. Leave the thread while Inky works. Return to a preview, decide whether to keep it, and recover without asking a model for help.

Give the person one conversation per owner, server and product. A coding thread changes the project. Inky changes the product running that thread. Keep the two histories and write targets separate. Show the target and attached data before work starts. The server resolves the product identity even if the selected thread points at another repository.

**Always available** means a stable entry point, persisted history, and a way to resume pending decisions. The server can unload an idle session. A prompt wakes it. A deterministic job can update progress. No polling a model, no paid idle turns and no automatic review on every diff. The preview needs no recurring schedule.

## What to borrow

| Reference | Useful mechanism | Helyx decision |
| --- | --- | --- |
| [Amp Puck](https://ampcode.com/docs/puck) | An assistant can stay beside the current page, interpret the selection and manage other threads. | Keep one point of contact. Pass a small, visible selection with each request. Leave a long build in a separate thread. |
| [Pi extensions](https://docs.pi.dev/latest/extensions) | Pi can write TypeScript extensions that register commands, tools, event handlers and UI. It discovers trusted extensions. A reload runs after agent work settles. | Give Inky a guide to the product, worked examples and a clear time to activate a change. Keep executable code out of the ordinary action format. |
| [Pi packages](https://docs.pi.dev/latest/packages) | A developer can try a package for one run and install it at a chosen scope. | Separate preview from installation. Start with one owner. Later, let people inspect and copy individual actions. |

Pi provides a useful extension model. An extension runs with the host process permissions. Reload alone does not provide isolation or undo. Helyx can make the proposed difference visible by showing the target, a working preview, the saved change and the way back.

## What already exists

- [ADR 0015](../adr/0015-malleable-products.md) puts product source under developer control. The [product roadmap](https://github.com/yakshaverdev/helyx/issues/925) and [default agent issue](https://github.com/yakshaverdev/helyx/issues/934) describe that goal. Keep executable changes in owner-operated developer builds.
- [Coordinator tools](coordinator.md) can start and manage sessions. [Idle unload](idle-unload.md) explains how a session returns. Use those semantics for continuity.
- [ProductAgent](../../plugins/bundled/lib/helyx/product_agent.ex) selects tools and context. Its [model context](../../plugins/bundled/lib/helyx/model_context/product_agent.ex) reads the manifest, explains the layers and directs the agent to commit working changes. The default tool list includes shell and file writes. Use a narrower mode for everyday requests.
- [Scaffold](../../plugins/bundled/lib/helyx/product/scaffold.ex) generates a manifest and template files. [ProductSupervisor](../../plugins/bundled/lib/helyx/product_supervisor.ex) can reload a compiled module and stop product children. The [desktop app](../../clients/desktop/src/App.tsx) can open the bare shell. These are building blocks. They do not establish an end-to-end rollback.
- The [desktop shell](../../clients/desktop/src/shell/regions.ts) has six regions. The [Code Changes pane](../../clients/desktop/src/products/coding_agent/ChangesPane.tsx) already has diff scopes and detects incomplete diffs. Put the button here. Keep its coding logic in Code.

**First integration gap.** This checkout registers Code directly in the desktop app. Its root lacks the product manifest that the generated product agent expects. The [installed release](local-release.md) also runs a frozen build. Editing a checkout will not update the installed client. Never infer a product root from the open coding project.

## Two kinds of change

### 1. Owner actions for an installed copy

Start with a fixed Code renderer and a small saved definition. No generated JavaScript, arbitrary commands, downloaded modules or rebuilding the client. An example of the proposed data follows.

```json
{
  "version": 1,
  "title": "Second opinion",
  "location": "changes",
  "input": "visible_diff",
  "instruction": "Find a missing boundary test. Give one example with the expected result.",
  "trigger": "click"
}
```

- The product server owns the action, revision and owner. It validates the permitted fields, location and trigger. The model can propose a definition. Only a user decision can activate it. The product resolves the reviewer from an owner choice. Keep credentials out of the definition.
- Show the button in a temporary preview. Show the review instructions, data scope, model and possible usage charges. Discard has no effect. Keep stores one revision. A retry of the same approval must not duplicate the action. A stale revision requires a new preview.
- Run only on an explicit click. Identify the current scope, filenames and model. Obtain consent before sending the diff. Do not attach chat history or other files. If the diff is incomplete, missing, over budget or changed since confirmation, stop and ask for a new selection. A local sample takes no network request.
- Use a direct model request with no tools or a separately verified equivalent. [ADR 0016](../adr/0016-simplification-reset.md) explains why an external coding harness can have its own tools. Do not promise read-only behavior just because Helyx tools are absent. Report unavailable providers and offer setup. Do not silently route code to another provider.
- Associate the result with the exact input revision. Show a stale result as such. Permit one active run per action and selection. Give the user cancel and retry. No automatic retry after reconnect. Record usage separately for authoring and review.
- Keep action history in Code. Let the owner disable an action or restore the last revision without a model. Removing an action cannot recall data already sent to a provider. Keep undo local to the change.

This tests usefulness with a small set of operations. It is customization through data. It does not demonstrate arbitrary source editing.

### 2. Product source changes for a developer

Start with a separate developer-owned product repo and one server rule. First prove a generated product can start, connect to the client and recover. Port the Code contribution to a reproducible developer target or use a separate example product and name it accurately. Keep the installed Code distribution immutable.

1. The developer binds the product root explicitly. Check its manifest, version and repository identity. Refuse a missing or mismatched root. Resolve a clean base revision. Preserve unrelated and uncommitted work.
2. Inky describes the change, affected files, tests, permissions and activation method. Get approval before allowing executable work. Use a separate worktree. Give the worker a scoped environment and sample data. A worktree separates files but does not isolate a process. Treat generated builds and tests as code execution.
3. Run the product agent in the staging checkout. Commit there only. Add a fixture where the rule should fire and a fixture where it should stay quiet. Compile, run tests and show a preview in a separate instance. Show the exact source diff, checks and revision.
4. Bind approval to the reviewed revision and target. Reject a changed base. For the first rule, switch the tested product version when its worker is idle. Verify behavior after activation and after restart. On failure, restore the previous known-good version. A desktop component change needs a separate build and relaunch. State that before starting.
5. Keep restore controls in the bare shell. Record the old and new versions outside the product. Recover with product plugins stopped. Keep a broken worker from blocking chat. If the owner has since made another change, offer a reviewed revert. Never reset current work silently.

Exclude Core edits, changes to permissions or recovery, destructive data changes, package installs, and automatic publication from this preview. A new request outside these limits gets a clear explanation. A normal coding session must not acquire product-changing privileges through a tool call.

## Implementation slices

| Owner | First deliverable | Test before moving on |
| --- | --- | --- |
| Code | Render a hand-authored action over a sample diff. | Changing the instruction changes the review. A second action needs no UI edit. |
| Shell and Hub | Add Ask Inky, visible context and continuity. | Reopen after idle unload. Switch between two servers. Each retains only its own conversation. |
| Code and provider | Create, preview, save and run a real action. | Decline, duplicate approval, provider failure, stale diff, truncated diff, cancel and reconnect all have predictable results. Verify actual outbound payload and usage. |
| Developer tools | Bind a product and stage one server rule. | An unrelated dirty project stays byte-for-byte intact. Test failures and stale approvals leave the installed version unchanged. |
| Release | Restore without a working product or model. | Interrupt activation, restart twice, enter safe mode and recover. No lost sessions. No extra review charge. |

Write the implementation spec against the selected provider and storage path before coding. Include payload limits, budgets, timeouts, revision retention, cleanup of abandoned worktrees, and tests at the limits. These are open engineering decisions.
