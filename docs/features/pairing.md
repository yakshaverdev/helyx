# Public TLS listener and Ed25519 peer pairing

## Goal

A Helyx server runs on a reachable host with `helyx serve --public <host>:<port>`. The operator runs `helyx pair --client <name>` on the server host to mint a one-time pairing link. A remote client (Tauri desktop or mobile app) connects over TLS 1.3 pinned to the server's certificate, proves the bootstrap token and an Ed25519 key pair during `hello`, and from then on reconnects with its Ed25519 signature without copying a server token or repeating pairing.

Per ADR 0016, split-session Remote Hands (`Hands.Term`), the `helyx hands` runner CLI, and the `HandsLease` / `"hands"` peer role were removed; remote execution is replaced by paired companion devices (`node.invoke`) and linked Helyx servers, while the public TLS listener and Ed25519 client pairing infrastructure remain active for native clients.

## Public listener

`helyx serve --public <host>:<port>` starts a second listener speaking the same WebSocket wire (`docs/features/wire-protocol.md`) with TLS 1.3 on every interface at `<port>`. `<host>:<port>` is the address embedded in pairing links (`<port>` in `1..65535`; `0` is refused because links need a dialable port). The loopback listener and `server.json` remain unchanged for local clients (`docs/features/serve.md`).

- **Dual-stack binding:** binds every interface of both families with one dual-stack socket when the host has IPv6, and every IPv4 interface otherwise.
- **TLS 1.3 only, no server token:** the public listener rejects server-token proofs with close `4401`. Every public `hello` must present either a one-time `pair` handshake or a paired Ed25519 `signature` (never both).
- **Isolated connection gates and timeouts:** each listener has its own connection gate (`Helyx.Transport.WebSocket.max_connections/0`, 64) and pre-upgrade TCP admission bound (`Helyx.Transport.WebSocket.tcp_connections/0` = 129 on loopback including 64 `/mcp` slots; `max_connections/0 + 1` = 65 on the public listener), so public traffic never starves local loopback clients. `Helyx.Transport.WebSocket.TLS.handshake_ms/0` bounds the TLS handshake and the total HTTP upgrade request (two waits of `TLS.request_ms/0`). Upgraded WebSockets keep no listener read timeout; liveness is governed by wire pings and leases.
- **No webhooks on the public listener:** any path under `/hooks` answers HTTP `404` before further work.
- **No Hub / no `--public`:** pairing requires a Hub (`--public` fails start without one; starting the transport with `:public` and no pairing process returns `{:error, :pairing_required}`). Without `--public`, pairing operations answer `no_public_listener`.

## Certificate and pin

`Helyx.Transport.WebSocket.TLS` manages the server identity under `<data folder>/tls/`:

- On the first `--public` start, `TLS.ensure/1` generates an ECDSA P-256 key and self-signed certificate using `:public_key` and writes `key.pem` and `cert.pem` (folder mode `0700`, key file mode `0600` before the first byte is written; existing loose key modes are tightened to `0600`).
- Subsequent starts load the existing pair so the certificate pin stays stable across restarts. Only a missing pair generates a new key: a corrupt file, mismatched cert/key, or single missing file fails startup with one error line naming the file (`{:error, {:tls_file, path, reason}}`) so a damaged key never silently changes the pin.
- **Pin:** `TLS.pin/1` returns the unpadded base64url of the SHA-256 of the DER SubjectPublicKeyInfo of the certificate. `TLS.verify/2` (and `TLS.verify_fun/0`) accepts only a certificate matching that pin and checks nothing else (no CA chain, hostname, or dates).

## Peers table

Paired peers are stored in the `peers` table of the Hub SQLite store (`Helyx.Hub.Store.SQLite`):

- Columns: `name` (`1..Helyx.Transport.WebSocket.Pairing.name_bytes/0` bytes of `[a-z0-9_]`), `kind` (`"client"`), `public_key` (32-byte Ed25519 public key), and `created_at`.
- Primary key: `(kind, name)`.
- Cap: `Helyx.Hub.max_peers/0` rows total across all kinds.
- **No server-side peer secrets:** the server stores only the Ed25519 public key; a copy of the database cannot forge a peer handshake.
- A paired `client` acts as the Hub owner (`Helyx.Transport.WebSocket.Authority.paired/4`), receiving normal client operations. Operator-only pairing operations (`pair.create`, `pair.revoke`, `pair.list`) remain `unknown_op` on the public listener.

## Pairing link format

```text
helyx-pair:1:<base64url(JSON)>
```

The JSON payload is `{"a": "<host>:<port>", "t": "<bootstrap token>", "p": "<pin>", "k": "client", "n": "<name>"}`:

- `t` is the base64url of 32 random bytes. `Helyx.Transport.WebSocket.Pairing` retains only its SHA-256 inside a closure in memory (never in process state maps, logs, or crash reports).
- Each link expires after `Pairing.link_ms/0` (10 minutes), is single-use (consumed on one successful pairing), and dies on server stop.
- At most `Pairing.max_links/0` (16) pending links may exist at once; exceeding this returns `too_many_links`.

## Operations and CLI

`Helyx.Transport.WebSocket.PairOps` handles pairing requests on the loopback listener in a linked worker process (so Hub SQLite calls never block the socket). When an authority is configured, the worker verifies `authority.access(arg, auth, :operator, params)` (failing closed with `forbidden` if `access/4` is not exported); a transport with no authority permits loopback connections, and public connections receive `unknown_op`.

- `pair.create {kind, name}` → `{link, expires_ms}`. Validates `kind` (`"client"`) and `name` (`Pairing.name?/1`). Creating a `"client"` link requires an authority implementing `paired/4`; otherwise it returns `bad_params`. Re-pairing an already paired `(kind, name)` replaces its public key and closes the old connection.
- `pair.revoke {kind, name}` → `{}`. Calls `Pairing.revoke/3`, deleting the `peers` row (idempotent if already absent) and immediately closing any active connection for that peer.
- `pair.list` → `{peers: [{kind, name, created_at, connected}]}`.
- CLI: `helyx pair --client <name>` connects to the local server (`CodingAgent.Attach.connect/1`), calls `pair.create`, and prints the link and its validity duration.

## Handshakes

After the server sends `challenge` with a 32-byte nonce, the peer sends `hello`:

- **Pairing handshake:** `role: "client"` with `client: <name>` and `pair: {proof, public_key, signature}`:
  - `proof`: HMAC-SHA256 of the challenge nonce keyed by the SHA-256 of the bootstrap token (`docs/features/wire-protocol.md`, rule O1).
  - `public_key`: base64 of the peer's 32-byte Ed25519 public key.
  - `signature`: base64 of the 64-byte Ed25519 signature over the signature text below.
  - Any mismatch (wrong proof/signature, expired/used link, mismatched kind/name/role) closes with `4401` without consuming the link. If the connection dies during the Hub write before the link is consumed, the link stays pending.
- **Paired reconnect handshake:** `role: "client"` + `client` name + `signature` (no `pair`). The server looks up `("client", name)` in `peers` and verifies the signature; missing row or invalid signature closes with `4401`.
- **Signature text (`Pairing.signature_text/4`):** concatenation of `"helyx-handshake-v1"`, 32-byte `nonce`, server `pin`, `kind`, and `name`, each prefixed by its 32-bit big-endian byte length.
- **Single connection per peer:** a new authenticated connection for `(kind, name)` closes any existing connection for that peer.
- **Busy Hub:** if the Hub is busy or unresponsive during a handshake, the server closes with `4503` (transient, retryable); `Pairing.call_ms/0` adds a margin over `Helyx.Hub.call_ms/0` so `4503` arrives before caller timeout.

## Bounds

| What | Bound | Over the bound | Where |
| --- | --- | --- | --- |
| Pending links | `Pairing.max_links/0` (16) | `too_many_links` | `Helyx.Transport.WebSocket.Pairing` |
| Link lifetime | `Pairing.link_ms/0` (600,000 ms), single-use | `4401` | `Helyx.Transport.WebSocket.Pairing` |
| Paired peers | `Helyx.Hub.max_peers/0` | `4401` (link stays unused) | `Helyx.Hub` / `Pairing` |
| Peer name | `1..Pairing.name_bytes/0` (64) bytes of `[a-z0-9_]` | `bad_params` (`pair.create`) / `4401` (`hello`) | `Helyx.Transport.WebSocket.Pairing` |
| Public `hello` fields | valid role + name + single handshake (`32`/`64`-byte base64 parts) | `4401` | `Helyx.Transport.WebSocket.Pairing` |
| Connections per `(kind, name)` | 1 | new connection closes old | `Helyx.Transport.WebSocket.Pairing` |
| TLS handshake + upgrade | `TLS.handshake_ms/0` (5,000 ms); two `TLS.request_ms/0` waits | connection closes / HTTP `408` | `Helyx.Transport.WebSocket.TLS.Transport` |
| Listener connection gates | separate gate per listener (`max_connections/0` = 64; TCP limits `tcp_connections/0` = 129 loopback, `65` public) | HTTP `503` / TCP wait | `Helyx.Transport.WebSocket` |
