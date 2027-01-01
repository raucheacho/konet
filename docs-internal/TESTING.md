# Tests

Ce qui est testé, comment lancer chaque suite, et les corrections qu'un test
tient en place.

## 1. Lancer les suites

| Suite | Commande | Contre quoi |
|---|---|---|
| Serveur | `cd konet-server && mix test` | le serveur en processus, sans endpoint HTTP (`server: false`), sockets Phoenix de test |
| CLI | `cd konet-cli && go test ./...` | config, signataire JWT, détection d'installation, découverte du démon Docker (simulée), client HTTP |
| SDK JS | `cd sdk/js && npm test` | un WebSocket simulé (`src/__tests__/mock-socket.ts`) |
| SDK React Native | `cd sdk/react-native && npm test` | un `AppState` simulé, le cœur depuis `../js/src` |
| SDK Go | `cd sdk/go && go test -race ./...` | un serveur `httptest` qui joue le serveur |
| SDK Python | `cd sdk/python && pytest -q` | un faux socket |
| Conformance | `./conformance/run.sh` | un vrai serveur, les trois SDK |
| Charge | `cd loadtest && go run . -scenario map` | un serveur à part, à la main : [`loadtest/README.md`](../loadtest/README.md) |
| Site | `cd docs && bun run build` | la construction de chaque page MDX |

La CI lance tout : [INFRASTRUCTURE.md](INFRASTRUCTURE.md#6-la-ci).

## 2. Les tests du serveur

`konet-server/test/`, un fichier par module. Ils tournent `async: false` : ils
changent la configuration par `Application.put_env(:konet, …)`, qui est
globale. `config/test.exs` fixe un secret JWT de test.

| Fichier | Couvre |
|---|---|
| `konet_web/room_channel_test.exs` | join (autorisation, modes, plafond), droit de diffuser (claim `publish`), broadcast, floor, binaire, refus, clause finale, `terminate` |
| `konet_web/serializer_test.exs` | position dans la trame, trames trop grosses |
| `konet_web/user_socket_test.exs` | poignée de main, IP derrière proxy dans les deux sens |
| `konet_web/client_ip_test.exs` | lecture de `X-Forwarded-For` par la droite, nombre de sauts |
| `konet_web/admin_controller_test.exs` | `POST /api/broadcast` : succès, 400 et 413 JSON, clé vérifiée d'abord ; `/metrics` |
| `konet_web/controllers/studio_auth_controller_test.exs` | connexion au Studio, sessions liées au mot de passe, limite d'essais |
| `konet_web/cors_test.exs` | CORS et origines alignés |
| `konet_web/live/broadcast_live_test.exs` | la page Broadcast : envoi, refus |
| `konet_web/live/keys_live_test.exs` | la page Keys sans mot de passe |
| `konet/floor_test.exs` | prise, libération, balayage, moniteurs, annonces |
| `konet/binary_mode_test.exs` | modes, course entre premiers arrivants, plafond |
| `konet/history_test.exs` | rejeu, reprise, ordre sous concurrence, TTL |
| `konet/presence_test.exs` | `members/1` égal au `list/2` du suivi, annonces groupées |
| `konet/rate_limiter_test.exs` | budgets et nettoyage |
| `konet/metrics_test.exs` | jauge de connexions, compteur sans GenServer |
| `konet/webhooks_test.exs` | signature, reprises, plafond, TLS, contre un vrai écouteur HTTP |
| `konet/tables_test.exs` | tue chaque processus et vérifie que les données survivent |
| `konet/auth_test.exs` | vérification, `exp`, persistance de la rotation |

Ajouter un test pour chaque comportement nouveau, au même endroit que ses
voisins.

## 3. La conformance

`conformance/` : un vrai `konet-server` (port 4009, secret propre, historique
actif, limites relevées, `KONET_MULTIPLEX_MAX_MEMBERS=2`), et le même scénario
de 29 étapes joué par les SDK JS, Go et Python. Les étapes et la façon d'ajouter
un langage : [`conformance/README.md`](../conformance/README.md).

C'est le seul test qui vérifie que les deux moitiés du protocole s'accordent :
chaque SDK ne teste que son propre cadrage contre son propre simulacre. Une
réponse du serveur qui change de forme ne serait vue par aucun autre test.

`run.sh` refuse de démarrer si le port est pris, et tue à la fin ce qui le
tient : `mix phx.server` lance une BEAM qui survit au sous-shell, et le serveur
restait en vie (le passage suivant échouait, ou testait une ancienne version).

Pas couverts :

- **React Native**, qui demanderait un runtime RN. C'est une sous-classe du cœur
  JS, dont le protocole est couvert.
- **Les webhooks et l'API HTTP** de bout en bout : seulement par les tests du
  serveur.
- **La présence multi-connexions côté SDK** (voir [A-VERIFIER.md](A-VERIFIER.md)).

## 4. Les corrections à ne pas défaire

Des bugs déjà corrigés, du genre qui repousse. Quand un test existe, c'est lui
le garde-fou : ne pas le supprimer pour faire passer un changement.

### Serveur

| Bug corrigé | Garde-fou |
|---|---|
| Tables ETS recréées vides au crash de leur processus (floors libérés, liste du Studio vidée pour toujours) | `tables_test.exs` |
| Trois crashs en cinq secondes tuaient le nœud entier (`max_restarts` par défaut) | `tables_test.exs` |
| Jauge de connexions qui dérivait vers zéro (incrément par socket, décrément par canal) | `metrics_test.exs` |
| Compteur de messages qui passait par un seul GenServer à chaque trame | `metrics_test.exs` |
| CORS ouvert alors que `check_origin` était restreint | `cors_test.exs` |
| Budget de connexions global derrière un proxy | `user_socket_test.exs` |
| Historique jamais purgé | `history_test.exs` |
| Une copie de la présence de tout le serveur à chaque join | `presence_test.exs` |
| Une trame par arrivée et par membre quand une salle se remplit | `presence_test.exs` |
| Un membre se faisait passer pour le serveur (`phx_close`, `konet:floor`) | `room_channel_test.exs`, étape 29 |
| `ReturnType<KonetClient["channel"]>` donnait un canal sans aucun événement (0.8.0) | `types.test.ts`, par `npm run typecheck` |
| Limite de 1 024 fichiers ouverts dans le conteneur : tous les clients coupés vers 1 000 | `rel/env.sh.eex` ; aucun test automatique, voir `loadtest/` avec `-clients 3000` contre l'image |
| Un `payload` qui n'est pas un objet faisait tomber le canal | `room_channel_test.exs` |
| Récursion sans fin dans `Floor.acquire` sous contention | `floor_test.exs` |
| Un moniteur de plus par appui sur le floor | `floor_test.exs` |
| Un autre onglet ou une socket périmée du même utilisateur qui coupe la parole en se fermant | `floor_test.exs`, `room_channel_test.exs` |
| `since` qui mélangeait horloge murale et monotone ; appui répété qui rapportait « maintenant » | `floor_test.exs` |
| Balayages en `<` strict : un TTL ou une durée de 0 n'expirait rien | `floor_test.exs`, `history_test.exs` |
| Détenteur expiré ou disparu retiré sans annonce : les autres le voyaient parler | `floor_test.exs` |
| Nettoyage du limiteur qui remettait à zéro la fenêtre en cours | `rate_limiter_test.exs` |
| Join refusé traité comme un départ (webhook `member_left` avec `room: nil`) | `room_channel_test.exs` |
| Événement inconnu qui tuait le canal et coupait la connexion | `room_channel_test.exs` |
| Trame binaire refusée perdue sans trace, ou une réponse par trame | `room_channel_test.exs` |
| Rotation du secret perdue au redémarrage | `auth_test.exs` |
| IP du client lue à gauche de `X-Forwarded-For` : un client choisissait son budget | `client_ip_test.exs`, `user_socket_test.exs` |
| Studio sans limite d'essais, sessions valides après un changement de mot de passe | `studio_auth_controller_test.exs` |
| `POST /api/broadcast` incomplet : 400 en HTML sans nommer le champ | `admin_controller_test.exs` |
| Variable numérique mal écrite : erreur `String.to_integer` qui ne la nommait pas | à la main : `KONET_RATE_LIMIT="60 # x"` doit refuser de démarrer en la nommant |
| Webhooks perdus au premier échec, ou une tâche sans limite par événement | `webhooks_test.exs` |
| Studio ouvert sur le déploiement de référence, secret révélé et rotation pour tous | `keys_live_test.exs` |
| Secret JWT de dev publié dans le dépôt | à la main : un démarrage de dev sans secret en tire un et l'affiche |
| Version `0.1.0` écrite en dur dans `/api/health` et le Studio | à la main : `KONET_VERSION=0.3.0` donne `0.3.0` |
| Police Google chargée par le Studio (seule dépendance sortante) | — |

### SDK

| Bug corrigé | Garde-fou |
|---|---|
| Pas de re-join après reconnexion (JS, puis Python) | JS `describe("reconnect")`, Python `test_rejoins_after_a_dropped_connection` |
| Reconnexion Python qui tournait à 10 Hz pour toujours | `test_gives_up_after_max_tries_instead_of_spinning` |
| Battement sans réponse jamais remarqué (Go, Python) | `TestUnansweredHeartbeatForcesReconnect`, `test_unanswered_heartbeat_forces_a_reconnect` |
| Réponses en attente bloquées 10 s après une coupure (Python) | `test_pending_replies_fail_instead_of_hanging` |
| Une goroutine de battement de plus par reconnexion (Go) | `TestNoGoroutineLeakAcrossReconnects` |
| Course sur `Channel.state` (Go) | `go test -race` |
| Désabonnement qui retirait le mauvais handler (Go) | `TestUnsubscribeRemovesOnlyItsOwnHandler`, `TestBinaryUnsubscribeRemovesOnlyItsOwnHandler` |
| Le contexte de `Connect` coupait toute la connexion (Go) | `TestConnectContextBoundsOnlyTheHandshake` |
| Reconnexions sans jitter, tous les clients en même temps | JS `describe("reconnect backoff")`, Go `TestReconnectDelayJittersHalfOfEachStep`, Python `test_reconnect_delay_jitters_half_of_each_step` |
| Abandon silencieux de la reconnexion | JS `describe("connection status")`, Go `TestStatusReportsEachStepIncludingGivingUp`, Python `test_status_reports_each_step_including_giving_up` |
| Présence JS : un départ effaçait l'utilisateur encore connecté ailleurs | JS `keeps a user listed while one of their connections remains` |
| Refus d'envoi perdus en Go et en Python | Go `TestRefusedSendIsReportedAsSendError`, `TestSendsAreForgottenWhenTheSocketCloses` ; Python `test_refused_send_is_reported_as_send_error`, `test_sends_are_forgotten_when_the_socket_closes` |
| Refus du floor en texte français (Go, Python) | Go `TestFloorRefusalIsARequestError`, Python `test_floor_refusal_is_a_konet_request_error` |
| `KonetRequestError` exporté en type seulement par React Native | RN `exports.test.ts` |
| Refus binaires perdus | JS `describe("binary refusals")`, Go `TestBinaryRefusalsAreReportedOncePerReasonPerSecond`, Python `test_binary_refusals_are_reported_once_per_reason_per_second`, conformance étape 21 |

### CLI et publication

| Bug corrigé | Garde-fou |
|---|---|
| `-X main.version` sans effet : toute release disait `0.1.0` | à la main |
| `upgrade` qui passait la page 404 de GitHub à `sh` | `upgrade_test.go` (en partie) |
| `upgrade` qui écrasait un binaire géré par Homebrew ou Scoop | `upgrade_test.go` |
| CLI incapable de joindre Docker Desktop sur macOS | `docker_test.go` |
| Variables du serveur que `konet.config.toml` ne pouvait pas régler | `TestServerEnvCoversEveryServerVariable` (lit `runtime.exs`) |
| `init` qui écrivait un secret connu et des clés qui n'étaient pas des JWT | `keys_test.go` (le signataire) |
| Nom de salle non échappé dans `/api/presence/` | `internal/api/client_test.go` |
| README du CLI livré dans les archives alors qu'il avait divergé | job `cli-docs-in-sync` |
| Workflow Go vert sans rien publier (`\|\| echo`) | `set -euo pipefail` dans le workflow |
| Release Python qui ne réécrivait pas `__version__` | le script du workflow échoue s'il ne trouve pas la ligne |
| `latest` non déplacé par une release | la règle sur le tag dans `release-server.yml` |
| Fuite du serveur de conformance entre deux passages | `conformance/run.sh` |
