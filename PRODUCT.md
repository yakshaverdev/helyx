# Product

<!-- impeccable:product-schema 1 -->

> Source: this record was written from the repository (`README.md`, `CONTEXT.md`, ADR 0015, ADR 0016, ADR 0017, `docs/features/coding-agent-roadmap.md`) and from the design decisions that the owner approved on 2026-12-11. No interview was held. Each line marked (inferred) is an inference from those sources. The owner must confirm or correct it.

## Platform

adaptive

The desktop client is a Tauri v2 app with a React and TypeScript interface (`clients/desktop`, ADR 0017). The mobile client is an Expo / React Native app for iOS and Android (`clients/mobile`, ADR 0018). Both clients share the Rust client kit and one design system (`DESIGN.md`).

## Users

- A developer who gives work to coding agents and checks the results. The developer has several threads in several projects at one time, at a desk, for many hours. (inferred)
- A person who uses a product built on Helyx, such as a personal CRM, and who talks to the agent of that product to change its data and its views. (inferred)

## Product Purpose

Helyx is a BEAM-native substrate for malleable software: an Elixir framework for agent-native, stateful products. One server owns the sessions and the durable state. Native clients stay thin and render from snapshots and events.

The native shell lets a person see at a glance which thread needs an answer, which thread is in work, and which thread is idle, and then give work, answer asks, and check results.

## Positioning

One shell serves each product. The shell owns six named regions, and a product fills them with contributions that are data first. The bare shell, Helyx Code, and a domain product such as a personal CRM are the same shell with different contributions.

## Operating Context

- Helyx Code is the coding control plane: projects, workspaces, worktrees, diffs, commits, and checkpoints of each turn.
- A thread can wait for a person (an approval, a question, a secret), so the list must show that state first.
- Providers and models differ in billing and limits. A person changes the model and the effort many times in a day.
- The window can be narrow: it sits next to an editor or a browser.

## Capabilities and Constraints

- The words are in `CONTEXT.md`. Core says session. A client says thread.
- The extension surface of the shell is six regions: Stage view, Thread facets, Context strip, Inspector, Settings, Commands.
- A Hub project holds an id, an owner, a name, and an icon. Workspace facts belong to the coding product.
- Version 1 has no file tree, no status bar, and no separate checkpoint tab.
- The clients bundle their fonts. A client does not load a font from a network host.

## Brand Commitments

- The name is Helyx. The coding product is Helyx Code.
- Light is the reference theme. Dark has equal quality. The default follows the system.
- The signature is whose move it is: one warm hue for the person, one cool hue for the agent.
- No third-party logo is in the chrome.
- The look is not a copy of another product.

## Evidence on Hand

- `docs/features/helyx-design-comp.html`: the interactive comp of eight views. All of its data is demo data. The provider names, model names, people, and companies in it are invented.
- No user research, no usage data, and no customer quotes exist in the repository. Do not invent them.

## Product Principles

1. The server owns state. The client shows it.
2. Keep essential complexity. Remove accidental complexity.
3. A region with no contribution draws nothing.
4. Prefer a data schema to product view code.
5. Show whose move it is before all other things.

## Accessibility & Inclusion

- Text contrast is 4.5:1 or more in the two themes (WCAG 2.2 AA).
- A color signal always has a shape or a word with it.
- Each action has a key. Focus is always visible.
- Reduced motion stops all movement.
