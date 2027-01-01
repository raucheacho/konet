# Konet

> Self-hosted realtime infrastructure engine. WebSocket channels, presence, and broadcast — without the cloud lock-in.

## What is Konet?

Konet is a lightweight, self-hosted alternative to managed realtime services. It runs a Phoenix-powered WebSocket server packaged as a single Docker container, managed through a Go CLI, and consumed via idiomatic SDKs.

- **Channels** — pub/sub over WebSockets with room scoping  
- **Presence** — track who is online, with metadata  
- **Broadcast** — low-latency ephemeral events, with optional in-memory history: replay for late joiners, recovery after a lost connection  
- **Binary frames** — media-rate transport, either exclusive (floor control, for push-to-talk) or multiplex (every member sends at once, for calls)  
- **JWT Auth** — stateless HMAC tokens, with per-channel scoping via token claims  
- **Rate Limiting** — per-socket message and per-IP connection throttling  
- **Webhooks** — POST room, member and floor events to your backend, optionally HMAC-signed, retried on failure  
- **Prometheus Metrics** — `/metrics` endpoint for connections, throughput, latency, and refusals  
- **Studio Dashboard** — LiveView admin UI for monitoring, keys, and broadcast  

## Quick Start

### Local development (CLI)

```bash
# Install the CLI — Homebrew (macOS/Linux)…
brew install raucheacho/tap/konet
# …Scoop (Windows): scoop bucket add raucheacho https://github.com/raucheacho/scoop-bucket && scoop install konet
# …or the install script (verifies the checksum):
# curl -fsSL https://raw.githubusercontent.com/raucheacho/konet/main/install.sh | sh

# Initialize, generate keys, and start
konet init
konet keys generate
konet start

# Open the studio
konet studio
```

### Self-hosting (VPS, Coolify, Dokploy)

Point your platform at `docker-compose.yml`, or run the image directly:

```bash
docker run -d --name konet -p 4000:4000 \
  -e KONET_JWT_SECRET="$(openssl rand -hex 32)" \
  -e SECRET_KEY_BASE="$(openssl rand -hex 32)" \
  -e KONET_STUDIO_PASSWORD="pick-a-password" \
  ghcr.io/raucheacho/konet:latest
```

## Architecture

```
┌─────────────┐     ┌──────────────┐     ┌─────────────┐
│   SDKs      │────▶│ Konet Server │◀────│  Konet CLI  │
│ Go/JS/Py    │     │  Phoenix/Ex  │     │   (Go)      │
└─────────────┘     └──────────────┘     └─────────────┘
                           │
                    ┌──────┴──────┐
                    │   Docker    │
                    └─────────────┘
```

## SDKs

| Language | Package |
|----------|---------|
| TypeScript / JavaScript | `@raucheacho/konet-js` |
| React Native | `@raucheacho/konet-rn` |
| Go | `github.com/raucheacho/konet/sdk/go` |
| Python | `konet` |

Every package, the CLI and the server image are released together from one
`v*` tag, with the same version number.

## Documentation

Published at **https://raucheacho.github.io/konet/**, built from [`./docs`](./docs)
— a Nextra site deployed to GitHub Pages on every push to `main`.

To run it locally:

```bash
cd docs
bun install
bun run dev        # http://localhost:3000
```

`bun run build` produces a static export in `docs/out/`. CI builds it on every
push, so a broken page fails the build rather than shipping.

The deploy sets `NEXT_PUBLIC_BASE_PATH` because a project site is served under
`/konet`. Locally it is unset, so the dev server stays at `/`.

Contributor documentation (in French) lives in [`./docs-internal`](./docs-internal).

## License

MIT — see [LICENSE](./LICENSE) for details.
