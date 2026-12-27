# Helyx Hub

`Helyx.Hub` is a bundled server supervisor (`plugins/bundled/lib/helyx/hub.ex`) that sits beside `Helyx.Core` and stores durable product state in SQLite (`hub.db` / `helyx.db`).

## Responsibilities

- **Authority & identity:** Issues and validates client tokens, scopes WebSocket operations per device/user, and backs `Helyx.Hub.Access`.
- **Projects:** Tracks registered workspace folders and per-project metadata.
- **Live records feed:** Exposes durable key/value records over `records.subscribe` (`Helyx.Hub.Records` + `Helyx.Hub.RecordFeed`), pushing incremental changes and removals to subscribed clients.
- **Schedules (`Helyx.Hub.Schedules` + `Helyx.Hub.Wake`):** Cron and wall-clock IANA-timezone schedules that wake sessions on time. Exposed to models via `schedule`, `schedule_list`, and `schedule_delete` tools.
- **Subscriptions & webhooks (`Helyx.Hub.Subscriptions` + `Helyx.Hub.Webhook`):** Event subscriptions and inbound HTTP webhooks that route external triggers into sessions.

## Integration

Start `Helyx.Hub` in the product supervision tree after `Helyx.Core`, pass `Helyx.Hub.authority(hub)` to `Helyx.Transport.WebSocket`, and pass `coordinator_hubs: %{core => hub}` in Core's `plugin_config` when using coordinator/schedule tools.
