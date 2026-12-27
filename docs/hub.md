# Helyx Hub

`Helyx.Hub` is a bundled server supervisor (`plugins/bundled/lib/helyx/hub.ex`) that sits beside `Helyx.Core` and shares the SQLite database `helyx.db`.

## Responsibilities

- **Single-owner authority (`Helyx.Hub.Access`):** Authenticates the server token and paired clients (granting owner access to authenticated connections) and backs `hub.*` WebSocket operations.
- **Projects:** Tracks registered project metadata (`hub.projects.*`).
- **Session records & live feed (`Helyx.Hub.Records`, `Helyx.Hub.RecordFeed`):** Stores session metadata (title, inbox state, project link, pin/archive state) and pushes incremental updates over `records.subscribe`.
- **Schedules (`Helyx.Hub.Schedules`, `Helyx.Hub.Wake`):** One-shot (`at`), interval (`every`), and wall-clock IANA-timezone (`local_time` + `timezone` + `weekdays`) schedules that wake sessions on time. Exposed to models via `schedule`, `schedule_list`, and `schedule_delete`.
- **Subscriptions & webhooks (`Helyx.Hub.Subscriptions`, `Helyx.Hub.Webhook`):** Event subscriptions and inbound HTTP webhooks that route external payloads into sessions.

## Integration

Start `Helyx.Hub` in the product supervision tree after `Helyx.Core`, pass `Helyx.Hub.authority(hub)` to `Helyx.Transport.WebSocket`, and pass `coordinator_hubs: %{core => hub}` in Core's `plugin_config` when using coordinator/schedule tools.
