# Product

<!-- impeccable:product-schema 1 -->

## Platform

adaptive

Desktop is a Tauri v2 app (`clients/desktop`); mobile is an Expo / React Native app (`clients/mobile`). Both share a thin Rust transport tunnel (`clients/rust/`), a shared TypeScript wire client (`clients/shared/wire/`), and the visual tokens in `DESIGN.md`.

## Users

- A developer running Helyx Code across multiple projects and threads.
- A builder using a standalone Helyx product (e.g. a personal CRM or fieldnotes app) and modifying it from inside the app.

## Product Purpose

Helyx is an Elixir framework for stateful, agent-driven desktop and mobile apps. One Elixir server owns sessions and durable SQLite state; native clients stay thin and render from snapshots and event streams.

## Positioning

One product-neutral shell serves every product. Products default to a blank canvas (`workspace: "canvas"`) and contribute `screens` plus optional regions (`inspector`, `settings`, `commands`, etc.). Thread-centric products such as Helyx Code opt into `workspace: "threads"`.

## Brand & Visual Commitments

- Light and dark themes are equal quality; default follows the system.
- Two signature inks show whose move it is: warm amber for the user, cool indigo for the agent.
- No third-party vendor logos in shell chrome; bundle fonts locally (no network font fetches).
- Empty regions draw nothing.

## Accessibility

- Text contrast >= 4.5:1 (WCAG 2.2 AA).
- Color signals pair with a shape or label.
- Keyboard navigation and visible focus rings on desktop; respect reduced motion.
