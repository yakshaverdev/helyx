# Device Pairing & Remote TLS

Remote clients (Desktop on another machine, iOS/Android mobile app) connect to a Helyx server over built-in TLS using one-time pairing links.

## Server setup

Start the server with a public listener and mint a one-time pairing link:

```bash
helyx serve --public <host>:<port>
helyx pair --client phone
```

`--public` loads or generates a self-signed TLS certificate in the server data directory and starts a second WebSocket listener. `helyx pair` prints a short-lived, single-use `helyx-pair:1:...` link containing the public address, server TLS certificate fingerprint pin, pairing token, and client name.

## Client pairing

1. Client pastes the `helyx-pair:1:...` link (or opens a `helyx://pair?link=...` deep link).
2. `clients/rust/core` + `clients/rust/net` connects over TLS, verifies the server certificate against the link's fingerprint pin on the first connection, generates an Ed25519 keypair, and registers its public key with the server using the one-time pairing token.
3. Paired credentials and routes are stored locally (`0600` JSON `FileStore` on Desktop; OS Keychain / EncryptedSharedPreferences on Mobile). Subsequent reconnects try any configured fallback routes in order.
