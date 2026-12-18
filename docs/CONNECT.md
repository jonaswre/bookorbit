# BookOrbit Connect

Connect gives a paired native client a private route to the BookOrbit API. This draft implements the server and pairing screen. A mobile client needs the protocol below to use it. Browsers, Kobo and KOReader use their existing URLs.

## Running the server

The Docker image includes the Rust sidecar. Nest starts it over a private pipe, using the actual Fastify listen address as its only HTTP destination. Connect starts disabled. The sidecar needs outbound networking for discovery, UDP hole punching and relay traffic. It requires no additional Docker port or inbound router forwarding. To limit the existing Docker HTTP port to the host, use the existing `APP_PORT=127.0.0.1:3000` mapping. LAN clients need a reachable HTTP or HTTPS address.

For local development, build the executable from the repository root before starting the server.

```sh
cargo install --locked --path connect --root server --no-track
cargo test --locked --manifest-path connect/Cargo.toml
```

Open **Settings > Server > BookOrbit Connect** with an interactive account that has **App settings** permission. Optionally save the HTTPS origin of a trusted Iroh relay before enabling private remote access. The default uses Iroh's n0 discovery and relay services. Custom relay mode uses the configured relay directly and omits n0 discovery. Relays forward encrypted data and can observe connection metadata and traffic volume. The default public relays have [usage and rate limits](https://docs.iroh.computer/iroh-services/relays/public).

Generate a QR code for one device. The code expires after five minutes. Replacing or cancelling it, disabling Connect or restarting the sidecar invalidates it. Pairing authorizes the device's Iroh key to reach the API. Account login and permission checks still apply. Revoking a device interrupts active Connect streams. To invalidate a BookOrbit login on other routes, revoke its account session too.

One sidecar owns `APP_DATA_PATH/connect/state.json` (normally `/data/connect/state.json`). Protect this file in backups. It holds the server's private key, relay setting and up to 256 paired public keys and labels. Invitations live only in memory. Use one server process per Connect data directory. Restoring an older backup restores its device list.

## Native protocol, version 1

The QR contains UTF-8 JSON with these fields.

| Field        | Use                                                   |
| ------------ | ----------------------------------------------------- |
| `protocol`   | Exact ASCII ALPN `bookorbit/connect/1`                |
| `serverId`   | Iroh endpoint public key, 64 lowercase hex characters |
| `code`       | Single-use 256-bit pairing secret in hex              |
| `expiresAt`  | Unix time in milliseconds                             |
| `relay`      | Custom HTTPS relay origin or `null` for n0            |
| `instanceId` | BookOrbit installation UUID                           |
| `localUrl`   | Origin of the configured `APP_URL`                    |

1. Keep a device-specific Iroh secret key in secure storage. Connect to the pinned `serverId` using the listed ALPN. For a custom relay, include its URL in the endpoint address and relay map. Iroh negotiates the direct path and provides encrypted relay fallback.
2. On the first bidirectional stream, send the ASCII byte `P` followed by UTF-8 JSON of the form `{"code":"<code>","name":"My phone"}`. Use a device label of 1 to 80 characters and a JSON payload of at most 1024 bytes. Finish the send side. Require the exact reply `OK` and discard the code. Subsequent connections with the same device key can start with an HTTP stream.
3. For each request, open a fresh bidirectional stream. Send the byte `H` followed by one HTTP/1.1 request with an origin-form target under `/api/v1/`, including a Host header. Finish the send side and read one HTTP response. Stream bodies incrementally. The server supports GET, HEAD, POST, PUT, PATCH and DELETE. Use the existing native login contract (`POST /api/v1/auth/login` with `username`, `password`, `clientKind: "native"` and optional `deviceLabel`) and send the returned access token as a bearer token. Byte ranges and response status codes pass through.
4. Prefer a trusted local address when reachable. Before sending credentials to an alternative address, verify [server identity and TLS trust](SERVER_CONNECTION_IDENTITY.md). Treat the public UUID as an installation check only. Require explicit user trust for plaintext HTTP. When moving a request between transports, avoid replaying writes with an unknown outcome.

The [Rust tests](../connect/src/tests.rs) exercise this protocol against local Iroh endpoints and a loopback relay.
