---
version: 1
slug: "docs-features-helyx-design-comp-html"
primary_target: "docs/features/helyx-design-comp.html"
related_targets: []
---

# Surface brief: the Helyx shell design comp

Scope: `docs/features/helyx-design-comp.html`, an interactive comp of the native shell in eight views. Visitor mode: Operate.

Audience and job: the owner reviews the comp and signs off the shell design before the React, Rust, and Elixir work starts. The comp must prove the six regions, the sidebar, the Inspector, the model picker, the settings, and the Stage view.

Constraints: one self-contained HTML file. A 680 px window. It must hold at 728 px and at 1100 to 1440 px. No commercial product names except Helyx. Demo data only.

## Direction contract

THESIS: The interface is a quiet board that takes no side. Two inks show whose move it is. It refuses the category default of a blue-grey dark shell with pills, logos, and labeled drawer toggles.

OWN-WORLD: A neutral ground (chroma 0.002 or less) in two tones: a `shell` frame around an inset `stage` sheet. Marigold for your move. Ultramarine for the agent's move. Ink for all other things. Hanken Grotesk and Commit Mono. Borders only on floating surfaces. A solid dot and a turning ring as the two marks.

STORY: The person sees at a glance which thread needs an answer. The person answers, gives work, and checks a diff, and the same shell holds a coding product and a personal CRM.

FIRST VIEWPORT: A 38 px titlebar with the thread title and the whose-move signal at the center. A 248 px sidebar: `Needs you` queue, project groups, `Snoozed` and `Settled`. The stage: a 680 px transcript column with the composer and the context strip at the bottom. A floating Inspector card at the top right. The primary action is Send in the composer, or the marigold answer of an open ask.

FORM: A direction that the owner pinned whole. seed: none (pinned). The pin: "Light-first reference with equal-quality Dark mode", "One warm hue = your move (needs you / open ask / composer focus); one cool hue = agent's move (working / streaming). Everything else is crisp ink on a quiet ground", "Zero third-party logos in chrome, no pill soup, no backdrop blur, borders only on floating surfaces, 120–180ms state-only motion. No blue-grey tint, no teal, no two-line default rows", and the eight named views with their content.

FINISH: unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance

Signature interaction: the composer is the turn indicator. Its border and caret are marigold when the person has focus. Its border is ultramarine and Send becomes Stop while the agent works.

Motion grammar: 120 ms for hover and press, 160 ms for a popover, 180 ms for the pane. Only the ring and the stream caret move without end.

## Unresolved

- The finish review by a separate reviewer did not run in the build session.
- The comp has no shipping raster images.
