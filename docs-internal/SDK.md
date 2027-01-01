# Les SDK

Quatre clients, un protocole, aucun code partagé : chacun parle Phoenix
Channels v2 directement, sans la bibliothèque JS de Phoenix. L'API vue des
utilisateurs : [`sdks.mdx`](../docs/pages/sdks.mdx) et une page par langage.
Ce document dit ce que les quatre doivent respecter, et ce que chacun fait à sa
façon.

## 1. Le contrat commun

Ce qu'un auteur de SDK doit savoir au-delà de « parler Channels v2 ». Tout
changement d'une de ces lignes touche les quatre SDK, la conformance et le site.

| Convention | Détail |
|---|---|
| Chemin | Phoenix monte le transport sur `<chemin>/websocket` : les SDK ajoutent `/websocket?token=…&vsn=2.0.0`. Se tromper ici est le premier bug classique |
| Authentification | jeton dans la query string, pas dans un en-tête (un navigateur ne peut pas en poser sur un WebSocket) |
| Trames texte | `[join_ref, ref, topic, event, payload]` |
| Battement de cœur | `[null, ref, "phoenix", "heartbeat", {}]` toutes les 30 s ; le serveur coupe à 45 s de silence. La **réponse** au battement est la preuve de vie : un battement sans réponse sous 10 s force la reconnexion |
| Enveloppe de broadcast | événement `broadcast`, charge `{event, payload}` ; le serveur relaie sous le nom intérieur |
| Pas d'accusé | un broadcast accepté ne reçoit rien ; seul un refus répond |
| Écho | les broadcasts texte reviennent à l'émetteur ; les trames binaires non |
| Mode binaire | `binary_mode` dans la charge du `phx_join`, à **chaque** join, reconnexions comprises ; la réponse confirme `{binary_mode}`, absente sur un vieux serveur et lue `exclusive` |
| Droit de diffuser | `can_publish` dans la réponse du join ; absent sur un serveur d'avant la 0.8.0, et alors **inconnu**, jamais « refusé ». Oublié à la coupure du socket |
| Floor | `konet:floor_acquire` / `konet:floor_release` attendent une réponse (10 s) ; `konet:floor` `{holder, since}` est diffusé |
| Historique | un seul `konet:history` `{messages: [{event, payload, timestamp}], position, recovered}` juste après le join |
| Reprise | `recover` dans la charge du `phx_join`, à **chaque** join : `null`, puis la position du dernier message livré. Un message gardé porte sa position dans `ref`, avec un `join_ref` nul ; c'est ce couple qui le distingue d'une réponse, et le vrai `konet:history` d'un broadcast du même nom. Du join jusqu'au rejeu (ou jusqu'à une réponse sans `replay: true`), le direct est retenu, puis livré sans ce que le rejeu contenait. Rien manqué : pas d'événement. `unsubscribe` oublie la position |
| Taille reçue | aucune limite côté client : celles des bibliothèques (32 Ko en Go, 1 Mo en Python) coupaient la connexion sur la liste de présence d'une grande salle |
| Refs des trames binaires | préfixées par `b` : une réponse à une ref `b…` sans attente enregistrée est un refus, remonté en événement `binary_error {topic, reason}`, au plus une fois par motif et par seconde |
| Trame binaire du serveur | `decodeServerFrame` : un push du serveur n'a **pas** de `ref`, contrairement à un push du client (format dans [`reference/binary.mdx`](../docs/pages/reference/binary.mdx#wire-format)) |
| Préfixe multiplex | sur un topic multiplex confirmé, chaque trame reçue commence par `taille \| émetteur` ; les SDK le retirent et passent l'émetteur au handler |
| Tailles | en **octets**, pas en caractères (`room:équipe` fait 11 octets) ; chaque champ est limité à 255 octets |
| Binaire jamais tamponné | une trame envoyée socket fermé est perdue, exprès : rejouer de l'audio vieux de quelques secondes est pire que le perdre |
| Reconnexion | backoff exponentiel plafonné à 30 s, « equal jitter » (la moitié du pas fixe, l'autre aléatoire) ; re-join de tous les canaux voulus, jamais de ceux quittés ; un join, une requête ou un envoi en cours échoue à la coupure au lieu d'attendre |
| Statut | `connecting`, `connected`, `reconnecting` (avec tentative et délai), `disconnected`, `failed` |

## 2. Où le contrat est vérifié

Chaque SDK teste son propre cadrage contre un serveur simulé. Ce qui croise les
deux moitiés, c'est [`conformance/`](../conformance/README.md) : un vrai
serveur, le même scénario de 29 étapes joué par JS, Go et Python, en CI. Le
détail et ce qui n'est pas couvert : [TESTING.md](TESTING.md#3-la-conformance).

## 3. Ce qui n'est pas pareil partout

| Sujet | JS / RN | Go | Python |
|---|---|---|---|
| Refus d'un `send()` | callback par appel et événement `send_error` | événement `send_error` (`SendError`) | événement `send_error` (dict) |
| Droit de diffuser | `canPublish` : `boolean \| null` | `CanPublish()` : `(allowed, known)` | `can_publish` : `bool \| None` |
| Refus du floor | `KonetRequestError` avec `reason` et `holder` | `*RequestError` (`Reason`, `Holder`, `Event`), via `errors.As` | `KonetRequestError` (`reason`, `holder`, `event`), sous-classe de `RuntimeError` |
| Présence | classe `Presence` qui fusionne état et diffs | événements bruts | événements bruts |
| Handlers d'événements | synchrones | une goroutine par appel (l'ordre n'est pas garanti) | fonction ou coroutine (planifiée en tâche) |
| Handlers binaires | synchrones | synchrones, `OnBinary` / `OnBinaryFrom` | synchrones, `on_binary` / `on_binary_from` |
| Mise en veille | `checkConnection()`, appelé seul par RN au retour au premier plan | — | — |

Les écarts qui sont des manques, pas des choix, sont dans
[A-VERIFIER.md](A-VERIFIER.md).

## 4. TypeScript : `sdk/js`

L'implémentation de référence, en TypeScript strict ; npm reçoit le JS compilé et
ses déclarations (`dist/`). `src/client.ts` (connexion, battement,
reconnexion), `src/channel.ts` (join, envoi, floor, binaire), `src/presence.ts`,
`src/binary.ts` (cadrage).

- **Le join passe toujours par `onopen`.** `subscribe()` note l'intention
  (`wantsJoin`) ; le `phx_join` part à l'ouverture du socket, première
  connexion ou reconnexion, par le même chemin. Les trames texte envoyées socket
  fermé sont tamponnées puis vidées à l'ouverture ; le tampon est jeté à la
  coupure (ses `join_ref` appartiennent au socket mort).
- **Sockets morts qui s'ignorent.** Un `setInterval` n'est pas une horloge :
  navigateur en arrière-plan ou appli RN suspendue, un tick arrive des minutes en
  retard. Si l'intervalle réel dépasse deux fois le prévu, le client vérifie la
  connexion au lieu d'envoyer un battement de plus. `checkConnection()` fait la
  même chose à la demande, et relance un client qui avait abandonné (`failed`).
- **Suivi des refus.** Chaque `send()` garde 10 s une attente de réponse sur sa
  ref ; au-delà, l'attente est oubliée (un envoi accepté ne répond jamais).
- `ws.binaryType = "arraybuffer"` : une trame se lit de façon synchrone, sans
  aller-retour asynchrone par `Blob` cinquante fois par seconde.
- `client.channel(topic, options)` renvoie le même canal au second appel et
  lève une erreur si le mode demandé diffère.

- **Les événements typés** (`src/events.ts`). `KonetEvents` décrit ceux du
  serveur ; `client.channel<Events>(topic)` ajoute ceux de l'appli. Un nouvel
  événement du serveur s'ajoute à `KonetEvents`. Un canal non déclaré accepte tout
  nom, charge `unknown`, pour ne pas casser le code existant. Types seulement :
  rien n'est vérifié à l'exécution. Le garde-fou est `types.test.ts`, contrôlé par
  `npm run typecheck` et non par vitest.

**La présence est tenue par méta.** Un utilisateur a une méta par connexion,
chacune avec son `phx_ref`. `syncDiff` ajoute les métas d'un `joins` à l'entrée
existante et ne retire que les métas d'un `leaves` ; l'entrée disparaît avec sa
dernière méta, comme dans `phoenix.js`. Avant, un `leaves` effaçait tout
l'utilisateur, même s'il lui restait un onglet ouvert.

## 5. React Native : `sdk/react-native`

N'implémente **rien** du protocole. `KonetNativeClient` étend `KonetClient` et
appelle `checkConnection()` à chaque retour de l'appli au premier plan
(`AppState`). Le reste est de la réexportation.

- `app-state.ts` résout `react-native` paresseusement, derrière un `require`
  gardé : le module reste importable hors React Native (tests, script Node).
  Le champ `react-native` du `package.json` pointe Metro vers le build CommonJS,
  où ce `require` fonctionne.
- Le cœur est une **peer dependency** (`>=0.8.0`) : une seule copie du protocole
  à l'exécution, et une correction du cœur s'applique sans republier ce paquet.
  En développement, `tsconfig.json` (`paths`) et `vitest.config.ts` (alias)
  résolvent `../js/src/index.ts` ; le build marque le cœur `external`. D'où
  `npm ci --legacy-peer-deps`.
- **Piège.** Une plage `>=` n'expire jamais : rien n'empêche npm de résoudre un
  futur cœur incompatible. Monter le plancher quand le cœur change d'API.
- `KonetRequestError` est réexporté comme **valeur** (pas `export type`), pour
  que `instanceof` marche avec un seul import. `exports.test.ts` le garde.

## 6. Go : `sdk/go`

`konet.go` (client, lecture, battement, reconnexion), `channel.go`,
`binary.go`. Dépend de `github.com/coder/websocket` (l'ancien
`nhooyr.io/websocket`, archivé, sous son nouveau nom).

- **Le contexte de `Connect` ne borne que l'ouverture.** Les boucles de lecture
  et de battement tournent sur un contexte propre au client
  (`context.WithoutCancel(ctx)`, valeurs gardées) que `Disconnect` annule.
  Avant, se connecter avec le contexte d'une requête HTTP coupait le socket à la
  fin de la requête. Garde-fou : `TestConnectContextBoundsOnlyTheHandshake`.
- Les boucles sont lancées **une fois** (garde `started`) et réutilisées par les
  reconnexions ; avant, chaque reconnexion ajoutait une goroutine de battement.
  L'ancienne connexion est fermée (`CloseNow`).
- Un client est à usage unique : après `Disconnect` (`closeOnce`), en créer un
  nouveau.
- **Refus d'envoi.** Comme en JS, chaque `Send` garde sa ref 10 s
  (`pendingSends`, `time.AfterFunc`) ; une réponse de refus devient un
  événement `send_error` portant un `SendError`. La coupure du socket vide la
  table. Les erreurs de requête (floor) sont des `*RequestError`.
- Les handlers d'événements tournent chacun dans une goroutine ; les handlers
  binaires sont appelés dans la boucle de lecture, dans l'ordre d'arrivée. La
  tranche reçue n'est valable que pendant l'appel.
- `MarshalPayload` convertit une charge `interface{}` en struct (aller-retour
  JSON).
- `go test -race` en CI : tout accès à l'état d'un canal passe par `Channel.mu`.

## 7. Python : `sdk/python`

`konet/client.py` (asyncio, `websockets` ≥ 12), `konet/channel.py`,
`konet/binary.py`. `async with KonetClient(…)` connecte et déconnecte.

- La reconnexion re-joint les canaux voulus (`_wants_join`, `_rejoin`), échoue
  les réponses en attente avec `ConnectionError` à la coupure, et rend la main
  quand les tentatives sont épuisées (avant : boucle à 10 Hz pour toujours).
- Le battement suit sa ref en attente (`_pending_heartbeat_ref`) ; sans réponse
  sous `heartbeat_timeout`, le socket est fermé et la boucle de lecture
  reconnecte.
- Les handlers peuvent être des coroutines : elles sont lancées en tâche, sans
  attente.
- **Refus d'envoi.** Chaque `send()` garde sa ref 10 s (`_pending_sends`,
  `loop.call_later`) ; une réponse de refus devient un événement `send_error`
  (`{topic, event, payload, reason}`). Les refus de requête lèvent
  `KonetRequestError`, sous-classe de `RuntimeError` pour ne pas casser le code
  qui attrapait déjà celle-ci.

## 8. Publication

Un tag `vX.Y.Z` publie les quatre à la même version
([INFRASTRUCTURE.md](INFRASTRUCTURE.md#5-publier)). Les versions écrites dans
le dépôt (`0.1.0` dans `package.json`, `pyproject.toml` et `__init__.py`) ne
veulent rien dire : chaque workflow les réécrit depuis le tag. La seule
contrainte de version réelle est la `peerDependencies` de React Native.
