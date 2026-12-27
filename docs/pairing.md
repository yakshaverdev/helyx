# Device Pairing & Remote TLS

Remote clients (Desktop on another machine, iOS/Android mobile app) connect to a Helyx server over built-in TLS using one-time pairing links.

## Server setup

Start the server with a public listener and mint a one-time pairing link:

```bash
helyx serve --public <host>:<port>
helyx pair --client phone
```

`--public` loads or generates a self-signed TLS certificate in the server data directory and starts a second WebSocket listener. `helyx pair` prints a short-lived, single-use `helyx-pair:1:...` link containing the public address, the SHA-256 pin of the server's DER-encoded SubjectPublicKeyInfo (SPKI), a pairing token, and the client name.

## Client pairing

1. Client scans a QR code created in Desktop, pastes the `helyx-pair:1:...` link, or opens a `helyx://pair?link=...` deep link.
2. `clients/rust/core` + `clients/rust/net` connects over TLS, verifies the server's SPKI SHA-256 pin against the link on the first connection, generates an Ed25519 keypair, and registers its public key with the server using the one-time pairing token.
3. Paired credentials and routes are stored locally (`0600` JSON `FileStore` on Desktop; OS Keychain / EncryptedSharedPreferences on Mobile). Subsequent reconnects try any configured fallback routes in order.
