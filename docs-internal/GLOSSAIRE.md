# Glossaire

Le seul glossaire du projet : les autres documents renvoient ici. Un terme
nouveau s'ajoute dans la section qui lui correspond.

## Le protocole

| Terme | Sens dans ce projet |
|---|---|
| **Topic** | Le nom complet d'un canal, `room:<salle>`. Clé de `Floor` et de `BinaryMode`. |
| **Salle (room, room id)** | Ce qui suit `room:` dans le topic, deux-points compris (`user-42:inbox`). Nom utilisé par l'API HTTP, le CLI, le Studio, l'historique et les webhooks de membres. |
| **Canal (channel)** | Un topic rejoint par un client : côté serveur, un processus `RoomChannel` par client et par topic. |
| **Join** | `phx_join` : entrer dans un topic. Peut être refusé (autorisation, mode, plafond). |
| **Broadcast** | Un message texte diffusé à tous les membres d'une salle, émetteur compris. Envoyé sous l'événement `broadcast` avec `{event, payload}`. |
| **Push** | Un message du serveur à un seul client (`presence_state`, `konet:history`). |
| **Réponse (reply)** | `phx_reply`, la réponse du serveur à une ref. Un broadcast accepté n'en a pas. |
| **Ref / join_ref** | Les deux identifiants d'une trame Phoenix : `ref` pour la réponse, `join_ref` pour le join auquel elle appartient. Les trames binaires des SDK ont une ref préfixée par `b`. |
| **Battement (heartbeat)** | La trame envoyée sur le topic `phoenix` toutes les 30 s. Sa réponse est la preuve de vie du socket. |
| **Historique (history)** | Le tampon de rejeu : les N derniers broadcasts d'une salle, poussés au join en `konet:history`. En mémoire, éteint par défaut. |
| **Position** | `<époque>:<numéro>` d'un message gardé dans sa salle ; ce qu'un client renvoie pour reprendre. L'époque change quand la numérotation repart de zéro. |
| **Présence** | Qui est dans une salle, par `Phoenix.Tracker`, clé = `user_id`, une méta par connexion. |
| **`presence_state` / `presence_diff`** | L'état complet poussé au join, puis les arrivées et départs, groupés par 50 ms. |

## Le binaire

| Terme | Sens dans ce projet |
|---|---|
| **Trame binaire** | Un message dans le cadrage binaire de Phoenix (pas de JSON, pas de base64), pour l'audio. Jamais en écho, jamais en historique, jamais tamponné. |
| **Mode binaire** | `exclusive` ou `multiplex`, demandé au join, fixé par le premier membre d'un topic, oublié quand le dernier part. |
| **Exclusif** | Un seul émetteur à la fois : celui qui tient le floor. Mode par défaut. Push-to-talk. |
| **Multiplex** | Tous les membres émettent quand ils veulent. Appel. Pas de floor. |
| **Floor** | Le droit exclusif d'émettre sur un topic exclusif. Pris par `konet:floor_acquire`, rendu par `konet:floor_release`, annoncé par `konet:floor`. |
| **Détenteur (holder)** | Le `user_id` qui tient le floor. |
| **Balayage (sweep)** | Le passage périodique qui libère les floors tenus trop longtemps (toutes les 5 s) et les historiques trop vieux (toutes les minutes). |
| **Préfixe d'émetteur** | `taille \| user_id` que le serveur place devant chaque trame relayée en multiplex. |
| **Plafond multiplex** | `KONET_MULTIPLEX_MAX_MEMBERS` : membres au plus d'un topic multiplex (`topic_full` au-delà). |
| **Fastlane** | Le chemin de Phoenix qui encode une diffusion une fois et l'écrit dans chaque socket sans passer par les processus de canal. |
| **PTT** | Push-to-talk, talkie-walkie. |

## Jetons et accès

| Terme | Sens dans ce projet |
|---|---|
| **Secret JWT** | `KONET_JWT_SECRET`, ou le contenu de `KONET_SECRET_FILE` : la clé HMAC de tous les jetons. |
| **Anon key** | JWT `{"role": "anon"}` signé avec le secret. Publique. |
| **Service key** | JWT `{"role": "service"}`. Ouvre l'API HTTP. Secrète. |
| **Claim `channels`** | La liste des topics qu'un jeton peut rejoindre ; un `*` final vaut un préfixe. |
| **Claim `publish`** | La liste des topics où un jeton peut diffuser, mêmes motifs que `channels`. Absent : partout où il entre. |
| **Auditeur** | Un membre dont le jeton ne peut pas diffuser dans la salle : il reçoit tout, `can_publish` vaut `false`. |
| **`sub`** | L'identité d'un client (`user_id`). Absent : `anon_<hex>` par connexion. |
| **Rotation** | Changer le secret depuis le Studio : toutes les clés existantes tombent. |
| **Mot de passe du Studio** | `KONET_STUDIO_PASSWORD`, sans rapport avec les clés. |

## Le serveur

| Terme | Sens dans ce projet |
|---|---|
| **Studio** | Le tableau de bord LiveView servi par le serveur sous `/studio`. |
| **Budget** | Une limite du `RateLimiter` : connexions par IP et par minute, broadcasts et trames binaires par socket et par seconde. |
| **Webhook** | Un POST signé vers `KONET_WEBHOOK_URL` à chaque événement de salle, de membre ou de floor. |
| **`ChannelRegistry`** | Le compteur d'abonnés par salle, qui émet `channel_occupied` et `channel_vacated`. |
| **`LogBuffer`** | Les 100 derniers événements montrés par la page Logs du Studio. |

## Outillage

| Terme | Sens dans ce projet |
|---|---|
| **Conformance** | Le scénario de 22 étapes joué par chaque SDK contre un vrai serveur (`conformance/`). |
| **`konet.config.toml`** | Le fichier du CLI : secrets, clés, réglages du conteneur local. |
| **Tag de tag** | Le tag `sdk/go/vX.Y.Z` créé à partir de `vX.Y.Z`, parce qu'un module Go dans un sous-dossier se versionne ainsi. |
| **Live Room** | L'exemple `examples/live-room` : curseurs, présence, chat, agent Python. |
