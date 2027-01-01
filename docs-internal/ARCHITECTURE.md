# Architecture

La vue d'ensemble : les pièces du dépôt, ce que chacune fait, comment elles se
parlent. Le détail de chaque pièce est dans son document.

## 1. Les pièces

```
konet/
├── konet-server/        le moteur temps réel — Phoenix / Elixir, le seul à tenir un état
├── konet-cli/           le CLI de développement local — Go + Cobra
├── sdk/
│   ├── js/              @raucheacho/konet-js — l'implémentation de référence
│   ├── react-native/    @raucheacho/konet-rn — une sous-classe du cœur JS, plus AppState
│   ├── go/              github.com/raucheacho/konet/sdk/go
│   └── python/          konet, sur PyPI — asyncio
├── conformance/         le même scénario joué par chaque SDK contre un vrai serveur
├── loadtest/            générateur de charge (Go), lancé à la main
├── examples/live-room/  démo : front Vite (TypeScript) + agent Python dans la même salle
├── docs/                le site public (Nextra), en anglais
├── docs-internal/       ce dossier
├── docker-compose.yml   le déploiement de référence
├── install.sh           installation du CLI hors Homebrew / Scoop
└── .github/workflows/   CI, conformance, six publications, le site
```

| Pièce | Rôle | Document |
|---|---|---|
| `konet-server` | Sockets, canaux, présence, broadcast, binaire, floor, historique, webhooks, API HTTP, Studio | [SERVER.md](SERVER.md) |
| `konet-cli` | Piloter **un** conteneur local, signer des clés, appeler l'API HTTP | [CLI.md](CLI.md) |
| `sdk/*` | Parler Phoenix Channels v2 sans dépendre de la lib JS de Phoenix | [SDK.md](SDK.md) |
| `conformance/` | Vérifier que les deux moitiés du protocole s'accordent | [TESTING.md](TESTING.md#3-la-conformance) |
| `loadtest/` | Mesurer ce que tient un serveur, sur des usages types | [`loadtest/README.md`](../loadtest/README.md) |
| `docs/` | La doc des utilisateurs | [INFRASTRUCTURE.md](INFRASTRUCTURE.md#7-le-site-public) |

## 2. Qui parle à qui

```mermaid
flowchart TB
    subgraph clients["Applications"]
        JS["sdk/js"]
        RN["sdk/react-native<br/>étend KonetClient"]
        GO["sdk/go"]
        PY["sdk/python"]
    end

    subgraph server["konet-server"]
        SOCK["UserSocket<br/>/socket"]
        CH["RoomChannel<br/>room:*"]
        API["AdminController<br/>/api/*, /metrics"]
        STUDIO["Studio LiveView<br/>/studio"]
        STATE[("Processus + tables ETS<br/>Presence, Floor, BinaryMode,<br/>History, ChannelRegistry,<br/>Metrics, RateLimiter, LogBuffer")]
    end

    CLI["konet-cli"]
    DOCKER["Démon Docker"]
    BACK["Backend de l'utilisateur"]

    JS & RN & GO & PY -->|WebSocket, jeton en query| SOCK
    SOCK --> CH
    CH <--> STATE
    API <--> STATE
    STUDIO <--> STATE
    CLI -->|API Docker : run, stop, logs| DOCKER
    DOCKER -->|lance| server
    CLI -->|HTTP + Bearer service_key| API
    BACK -->|POST /api/broadcast| API
    CH -.->|webhooks signés HMAC| BACK
    RN -.->|peerDependency| JS
```

| Dépendance | Nature | Déclarée dans |
|---|---|---|
| `sdk/react-native` → `sdk/js` | `peerDependencies: ">=0.8.0"`, résolue en local par les alias `tsconfig` et `vitest` | `sdk/react-native/package.json`, `tsconfig.json`, `vitest.config.ts` |
| `examples/live-room/web` → `sdk/js` | `file:../../../sdk/js` | `examples/live-room/web/package.json` |
| `examples/live-room/agent` → `sdk/python` | PyPI, ou `pip install -e ../../../sdk/python` | `examples/live-room/agent/pyproject.toml` |
| `konet-cli` → `konet-server` | L'image `ghcr.io/raucheacho/konet:latest` et l'API HTTP | `konet-cli/internal/config/config.go`, `internal/api/client.go` |
| SDK → serveur | Le protocole seul, **aucun code partagé** | chaque SDK réimplémente le cadrage (`binary.{ts,go,py}`) |

Aucune dépendance de build entre le serveur et le reste : le seul couplage est
le protocole, vérifié par `conformance/`.

## 3. L'arbre de supervision du serveur

`Konet.Application.start/2` (`konet-server/lib/konet/application.ex`),
`:one_for_one`, `max_restarts: 10, max_seconds: 10`.

```mermaid
flowchart TD
    SUP["Konet.Supervisor"]
    SUP --> TAB["Konet.Tables<br/>possède toutes les tables ETS"]
    SUP --> PS["Phoenix.PubSub (Konet.PubSub)"]
    SUP --> PRES["Konet.Presence"]
    SUP --> MET["Konet.Metrics"]
    SUP --> REG["Konet.ChannelRegistry"]
    SUP --> RL["Konet.RateLimiter"]
    SUP --> FL["Konet.Floor"]
    SUP --> BM["Konet.BinaryMode"]
    SUP --> LB["Konet.LogBuffer"]
    SUP --> HIST["Konet.History"]
    SUP --> WS["Task.Supervisor<br/>Konet.WebhookSupervisor"]
    SUP --> WH["Konet.Webhooks"]
    SUP --> TEL["KonetWeb.Telemetry"]
    SUP --> EP["KonetWeb.Endpoint (Bandit)"]
```

L'ordre compte deux fois : `Konet.Tables` d'abord, pour que les tables existent
avant leurs utilisateurs ; `KonetWeb.Endpoint` en dernier, pour qu'aucun socket
ne soit accepté avant que tout soit prêt.

| Processus | Rôle | Table ETS |
|---|---|---|
| `Konet.Tables` | Crée les tables `:public` et ne fait rien d'autre | toutes |
| `Konet.Presence` | Présence Phoenix | interne à Phoenix |
| `Konet.Metrics` | Connexions (par moniteur du socket), débit par seconde, refus, durées | `:konet_metrics` (compteurs) |
| `Konet.ChannelRegistry` | Abonnés par salle, `channel_occupied` / `channel_vacated` | `:konet_channels` |
| `Konet.RateLimiter` | Trois budgets : connexions, messages, trames binaires | `:konet_rl` |
| `Konet.Floor` | Le droit exclusif d'émettre | `:konet_floor` |
| `Konet.BinaryMode` | Le mode binaire de chaque topic, le plafond multiplex | `:konet_binary_mode` |
| `Konet.LogBuffer` | Les 100 derniers événements de la page Logs | aucune (liste en mémoire) |
| `Konet.History` | Les N derniers broadcasts par salle, numérotés ; une partition par cœur | `:konet_history` |
| `Konet.WebhookSupervisor` | Les livraisons de webhooks, plafonnées | — |
| `Konet.Webhooks` | Programme les reprises de webhooks | — |
| `KonetWeb.Telemetry` | Émet `[:konet, :server]` toutes les 10 s | — |
| `KonetWeb.Endpoint` | HTTP, WebSocket, LiveView | — |

**Tout l'état est en mémoire.** Pas de base, pas d'Ecto. Un redémarrage efface
la présence, les salles, les floors, l'historique et les logs du Studio. Le
seul état qui survit est le secret JWT tourné depuis le Studio, quand
`KONET_SECRET_FILE` pointe sur un volume. Pourquoi :
[TECHNICAL_DECISIONS.md](TECHNICAL_DECISIONS.md).

**Un seul nœud.** Rien ne forme de cluster BEAM : PubSub reste local, ETS n'est
pas répliqué. Deux instances derrière un répartiteur ne partageraient rien, et
chacune donnerait le floor d'un même topic à quelqu'un.

## 4. Les trois entrées du serveur

| Entrée | Pour | Authentification |
|---|---|---|
| `/socket` (WebSocket seulement) | Les applications, par les SDK | jeton JWT en query string |
| `/api/*` et `/metrics` | Les backends, le CLI, Prometheus | `Authorization: Bearer <service_key>`, sauf `/`, `/api/health` |
| `/studio` (et `/live` pour LiveView) | L'opérateur | mot de passe du Studio, session par cookie |

CORS (`Corsica`) et le contrôle d'origine du WebSocket lisent la même liste,
`KONET_ALLOWED_ORIGINS`, via `KonetWeb.Cors.allowed?/1`.

## 5. Le parcours de référence : un client rejoint une salle

```mermaid
sequenceDiagram
    participant SDK
    participant Sock as UserSocket
    participant Ch as RoomChannel
    participant BM as BinaryMode
    participant Reg as ChannelRegistry
    participant Pres as Presence
    participant Hist as History
    participant WH as Webhooks

    SDK->>Sock: GET /socket/websocket?token=…&vsn=2.0.0
    Sock->>Sock: RateLimiter.check_connection(ip), puis Auth.verify(token)
    Sock-->>SDK: 101, ou 403 sans motif
    SDK->>Ch: phx_join "room:lobby" {recover, binary_mode?}
    Ch->>Ch: parse_binary_mode, authorize (claim channels), sender_prefix
    Ch->>BM: claim(topic, mode)
    BM-->>Ch: {:ok, mode} | mismatch | full
    Ch->>Reg: channel_joined("lobby")
    Reg->>WH: channel_occupied (premier membre)
    Ch->>WH: member_joined
    Ch-->>SDK: ok {binary_mode, can_publish, replay}
    Ch->>Pres: track(user_id, {online_at, room, role})
    Ch-->>SDK: presence_state
    Ch->>Hist: replay("lobby", position)
    Ch-->>SDK: konet:history (si replay, ou si non vide pour un vieux SDK)
```

Le détail de chaque étape : [SERVER.md](SERVER.md).

## 6. Pourquoi Phoenix pour le serveur, Go pour le CLI

En bref, le détail est dans [TECHNICAL_DECISIONS.md](TECHNICAL_DECISIONS.md) :

- **Phoenix** donne presque tout le produit : un processus BEAM léger par
  connexion, l'isolation (un client qui envoie une trame invalide ne fait
  tomber que son propre canal), Channels, Presence, PubSub, le *fastlane*
  binaire (une trame encodée une fois pour tous les abonnés) et LiveView pour un
  Studio sans front séparé. Konet écrit l'authentification, les quotas, le
  floor, l'historique, les webhooks et le Studio.
- **Go** pour ce qui est livré à l'utilisateur comme outil : un binaire statique
  sans runtime (`CGO_ENABLED=0`), le client Docker officiel en Go, Cobra et
  GoReleaser pour les six plateformes, Homebrew et Scoop.
