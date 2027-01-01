# Load test

Opens real connections to a konet-server through the Go SDK, sends traffic shaped
like an application, and reports what arrived and how late.

```bash
KONET_JWT_SECRET=<the server's secret> go run . -scenario map -clients 1000
```

| Scenario | Shape |
|---|---|
| `idle` | rooms of 10 that say nothing: memory per connection |
| `map` | rooms of 50, each member sends its position every second |
| `game` | rooms of 8, 20 updates a second each |
| `voice` | rooms of 10, one member holds the floor and sends 50 frames a second |
| `call` | multiplex rooms of 4, everyone sends 50 frames a second |
| `event` | rooms of 1000, one sender, 10 messages a second |

`-h` lists the other flags. Each member gets its own identity, signed with the
secret. Latency is the whole trip: `send()` in one client to the handler of
another, all in this process, so no clock has to agree with another.

Raise the server's limits first, or they are what you measure, and never aim it
at a server in use:

```bash
cd ../konet-server
MIX_ENV=prod PHX_SERVER=true SECRET_KEY_BASE=$(openssl rand -hex 32) \
  KONET_JWT_SECRET=<secret> KONET_STUDIO_PASSWORD=<password> \
  KONET_RATE_LIMIT=1000 KONET_RATE_LIMIT_BINARY=1000 \
  KONET_CONN_RATE_LIMIT=1000000 KONET_LOG_BROADCASTS=false mix phx.server
```

Run on the same machine, the generator takes part of the CPU the server would
have had: the results are a floor. Reference results:
[Capacity](../docs/pages/server/capacity.mdx).
