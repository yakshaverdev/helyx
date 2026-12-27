# Device Pairing & Remote TLS

Remote clients (Desktop on another machine, iOS/Android mobile app) connect to a Helyx server over built-in TLS using one-time pairing links.

## Server setup

Start the server with a public listener:

```bash
helyx serve --public <host>:<port>
helyx pair --client phone
```

`--public` generates/loads a self-signed TLS certificate in the server data directory and starts a second WebSocket listener. `helyx pair` mints a short-lived, single-use `helyx-pair:1:...` link (and QR code) carrying the server's certificate fingerprint, pairing token, and reachable routes (LAN, Tailscale, etc.).

## Client pairing

1. Client scans the QR code, pastes the `helyx-pair:1:...` link, or opens a `helyx://pair?link=...` deep link.
2. `clients/rust/core` + `clients/rust/net` connects over TLS, verifies the server's SPKI/certificate fingerprint (TOFU pinning), redeems the one-time token for a persistent device credential, and stores it in the OS Keychain / EncryptedSharedPreferences.
3. Subsequent reconnects try stored routes in order until one succeeds.
