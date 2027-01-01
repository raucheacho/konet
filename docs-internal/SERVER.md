# Le serveur

`konet-server/`, une application Phoenix sans base. Ce document explique le
code. Le contrat vu des clients (événements, erreurs, variables) est sur le site
public : ici on n'écrit que ce qui ne s'y voit pas. Vue d'ensemble et arbre de
supervision : [ARCHITECTURE.md](ARCHITECTURE.md).

## 1. Où vit quoi

Pas de « contextes » à la `mix phx.new` : il n'y a ni Ecto ni schéma.

```
lib/
├── konet/                     le domaine : des processus à état, rien de web
│   ├── application.ex         arbre de supervision, alerte si le Studio est ouvert
│   ├── tables.ex              crée et possède toutes les tables ETS
│   ├── auth.ex                jetons (vérifier, signer), mot de passe du Studio, rotate!
│   ├── rate_limiter.ex        quatre budgets
│   ├── binary_mode.ex         le mode binaire de chaque topic, le plafond multiplex
│   ├── floor.ex               le droit exclusif d'émettre
│   ├── broadcast.ex           le seul chemin d'un message JSON vers une salle, les noms réservés
│   ├── history.ex             le tampon de rejeu, la numérotation des messages
│   ├── message_size.ex        la taille maximale d'un message
│   ├── channel_registry.ex    abonnés par salle
│   ├── presence.ex            le suivi des membres, les `presence_diff` groupés
│   ├── metrics.ex             connexions, messages, débit, refus, durées
│   ├── log_buffer.ex          les 100 derniers événements du Studio
│   ├── webhooks.ex            livraison HTTP, reprises
│   └── version.ex             la version, lue dans la spec de l'application
└── konet_web/                 tout ce qui parle HTTP ou WebSocket
    ├── endpoint.ex            pipeline de plugs, montage des sockets
    ├── router.ex              /api, /studio, /, /metrics
    ├── cors.ex                la liste d'origines pour Corsica
    ├── client_ip.ex           l'IP du client, derrière un proxy ou non
    ├── user_socket.ex         la poignée de main WebSocket
    ├── serializer.ex          la position d'un message sur le fil, les trames trop grosses
    ├── room_channel.ex        tout le protocole des canaux : le cœur
    ├── telemetry.ex           l'émetteur périodique et les métriques déclarées
    ├── controllers/           admin_controller (API HTTP), studio_auth_controller (login)
    ├── live/studio/           six LiveViews et le hook d'authentification
    └── components/            gabarits et composants du Studio
```

**Les tables ETS appartiennent à `Konet.Tables`**, pas aux processus qui s'en
servent. Avant, chaque GenServer créait sa table dans son `init/1` : une table
meurt avec son propriétaire, donc un crash la recréait **vide**. `Floor` libérait
en silence tous les floors, et la liste du Studio se vidait pour toujours (les
compteurs ne montent qu'au join). Aujourd'hui un crash ne coûte que l'état du
processus ; `Floor` et `BinaryMode` reconstruisent leurs moniteurs depuis leur
table au redémarrage. Garde-fou : `test/konet/tables_test.exs`.

**La configuration se lit toujours à l'exécution**, par
`Application.get_env(:konet, …)` avec une valeur par défaut, jamais dans un
attribut de module. C'est ce qui permet à `Auth.rotate!/0` et aux tests de
changer une valeur à chaud. Exception : la taille du pool de webhooks, fixée au
démarrage.

## 2. La poignée de main : `KonetWeb.UserSocket`

`connect/3` vérifie d'abord le budget de connexions de l'IP, **puis** la
signature : un flot de jetons bidons coûte peu à refuser. Un refus renvoie un
`403` au corps vide, quel qu'en soit le motif (comportement de Phoenix sans
`error_handler`) : les motifs écrits dans le code (`token_required`,
`unauthorized`, `rate_limited`) ne parviennent pas au client.

Ce que la poignée de main pose sur le socket, et qui s'en sert :

| Assign | Source | Utilisé par |
|---|---|---|
| `:user_id` | claim `sub`, sinon `"anon_" <> socket_id` | clé de présence, détenteur du floor, préfixe multiplex, webhooks, logs |
| `:role` | claim `role`, sinon `"anon"` | métadonnée de présence seulement |
| `:socket_id` | 16 octets aléatoires, en hex | clé des budgets messages et binaires, `id/1` |
| `:channels` | claim `channels`, ou `nil` | l'autorisation au join |
| `:publish` | `Map.fetch` du claim `publish` : `:error` s'il est absent, `{:ok, valeur}` sinon | le droit de diffuser, calculé au join |

`Metrics.connection_opened(self())` est appelé ici : `Metrics` surveille le
processus du socket et décompte à sa mort (voir section 10).

**L'IP derrière un proxy.** `KonetWeb.ClientIP`, partagé avec la connexion au
Studio. Sans `KONET_TRUST_PROXY_HEADERS=true`, l'adresse du pair. Avec, l'entrée
de `X-Forwarded-For` située `KONET_TRUSTED_PROXY_HOPS` (1) places avant la fin,
plusieurs en-têtes concaténés. Lue par la droite : ce qu'un client glisse en
tête est ignoré, que le proxy remplace l'en-tête ou y ajoute. Une chaîne plus
courte que le nombre de sauts donne sa première entrée. Lire l'entrée la plus à
gauche, comme avant, laissait un client choisir son IP derrière un proxy qui
ajoute (Nginx et `$proxy_add_x_forwarded_for`).

`id/1` renvoie `"user_socket:<socket_id>"`, ce qui permettrait de couper un
socket avec `Endpoint.broadcast(id, "disconnect", %{})`. Rien ne s'en sert.

## 3. Le canal : `KonetWeb.RoomChannel`

### Topic et salle

Une seule route : `channel "room:*"`. `join/3` découpe `"room:" <> room_id`,
donc `room_id` est tout ce qui suit le premier deux-points :
`room:user-42:inbox` donne `user-42:inbox`. Deux identifiants coexistent et se
confondent facilement :

- `socket.topic`, le topic complet `room:lobby` : clé de `Floor` et de
  `BinaryMode`, et `topic` des webhooks de floor ;
- `socket.assigns.room_id`, la salle `lobby` : `ChannelRegistry`, `History`,
  webhooks de membres et de salles, logs, API HTTP, Studio, CLI.

`AdminController.broadcast/2` et le Studio rajoutent le préfixe
(`"room:#{channel}"`) et rangent l'historique sous le nom nu : les deux restent
cohérents.

### Le join, dans l'ordre

`with` enchaîne quatre contrôles ; le premier qui échoue renvoie son refus :

1. `parse_binary_mode/1` : `binary_mode` absent vaut `exclusive` ; une autre
   valeur que les deux connues donne `invalid_binary_mode`.
2. `authorize/3` : sans claim `channels`, tout est permis ; avec, il faut une
   entrée égale au topic, ou terminée par `*` et préfixe du topic. Un `*` au
   milieu (`room:a*b`) ne correspond à rien. Un refus écrit `join_denied` dans
   les logs.
3. `sender_prefix/2` : en multiplex, construit une fois pour toutes le préfixe
   `<<taille::8, user_id>>` ; un `user_id` de plus de 255 octets (ou qui n'est
   pas une chaîne) donne `invalid_sender_id`.
4. `claim_binary_mode/2` : voir section 6 ; `binary_mode_mismatch` ou
   `topic_full`.

Ensuite seulement : `ChannelRegistry.channel_joined/1`, webhook
`member_joined`, log `join`, et la réponse
`{binary_mode, can_publish, replay}`. La présence et
l'historique partent dans `handle_info({:after_join, …})`, après la réponse :
sinon le client recevrait un `presence_diff` le concernant avant de savoir qu'il
est entré.

**Piège.** `BinaryMode.claim` passe en dernier : un join refusé plus tôt
n'enregistre aucun membre. Si l'on ajoute un contrôle, le mettre avant.

### Le droit de diffuser

`can_publish?/2` lit le claim `publish` avec les motifs de `channels` : absent,
tout membre diffuse ; une liste, seulement ses topics ; toute autre valeur
(`null` compris), personne. D'où le `Map.fetch` du socket, qui distingue
« absent » de `null`. Le résultat est posé une fois au join dans `:can_publish` :
le chemin binaire ne lit qu'un assign.

Deux clauses de `handle_in`, **placées avant toutes celles qui émettent**,
refusent `broadcast`, `konet:floor_acquire` et les trames binaires par
`publish_denied`. Chaque tentative passe d'abord par le budget du socket
(`check_message` ou `check_binary`), sinon insister serait gratuit. Un nouvel
événement qui émet doit être ajouté à ces clauses.

### Les événements reçus

| Événement | Traitement |
|---|---|
| `broadcast` `{event, payload}` | section 5 |
| `presence_state` | répond la liste de présence ; aucun SDK ne s'en sert |
| `konet:floor_acquire`, `konet:floor_release` | section 6 ; refusés par `floor_disabled` sur un topic multiplex |
| n'importe quel nom avec `{:binary, data}` | section 6, le chemin chaud |
| tout le reste | la clause finale |

**La clause finale `handle_in/3` est porteuse.** Avant elle, un nom d'événement
inconnu ou un `broadcast` mal formé levait `FunctionClauseError`, qui tuait le
processus du canal et coupait la connexion du client. Elle répond
`unsupported_event`, écrit `unhandled_in` dans les logs et garde le canal
vivant. Un `broadcast` dont `event` n'est pas une chaîne ou `payload` pas un objet
y arrive aussi : il faisait lever Phoenix, donc tombait le canal.

**Refuser** passe toujours par les mêmes fonctions, qui comptent le refus dans
`Metrics` : `refuse/3` (message) et `refuse_binary/2` (trame) facturent d'abord le
budget du socket ; `reply_refused/3` et `drop_binary/2` répondent sans facturer,
pour un refus constaté après le budget.

### La sortie : `terminate/2`

Appelé aussi pour un join refusé : la première clause sort tout de suite quand
aucun `room_id` n'a été posé (avant, un refus produisait un `leave`, un webhook
`member_left` avec `room: nil` et un décompte sur `"unknown"`). Sinon, dans
l'ordre : libérer le floor si ce membre le tenait (en exclusif) et l'annoncer,
`ChannelRegistry.channel_left/1`, webhook `member_left`, log `leave`.
`BinaryMode` n'a pas besoin d'appel : il surveille le processus. **Pas de
décompte de connexions ici** : `terminate/2` tourne une fois par canal, pas par
socket (voir section 10).

## 4. La présence

`Konet.Presence` s'appuie sur `Phoenix.Tracker`, pas sur `Phoenix.Presence`, qui
annonce chaque arrivée à part : 1 000 personnes entrant ensemble dans une salle
faisaient un million de trames, et jusqu'à 5,5 s de retard pour ses messages. Ici,
`handle_diff` accumule, et une minuterie de 50 ms envoie **un** `presence_diff` par
salle, au même format. Un membre venu et reparti dans la même fenêtre reste dans les
deux listes : quelqu'un entré entre-temps l'a dans sa liste et doit recevoir le départ.

Pour lire les membres d'une salle : **`Konet.Presence.members/1`, jamais
`Phoenix.Tracker.list/2`**, qui demande son état au suivi, qui répond par une copie de
l'état de *toutes* les salles : 2 Mo par join avec 5 000 connectés, gardés 15 s, soit
9,4 Go mesurés à l'arrivée de 5 000 clients, contre 0,5 Go en lisant la table. La
fonction utilisée, `Shard.dirty_list/2`, n'est pas documentée par Phoenix ;
`presence_test.exs` la compare à `list/2`. La liste envoyée, le canal hiberne pour la
libérer.

Les métadonnées sont fixées
par le serveur : `online_at` (secondes), `room`, `role`. Un client ne peut rien
y ajouter : c'est voulu, et l'exemple live-room montre le contournement
(l'identité voyage dans les payloads). Deux connexions du même `sub` sont une
seule entrée à deux métas.

## 5. Le broadcast et l'historique

`handle_in("broadcast", %{"event" => e, "payload" => p})` :

1. `RateLimiter.check_message(socket_id)` ; au-delà, répond `rate_limited`.
2. Compté **une** fois par broadcast, pas une par destinataire : le débit du
   Studio est un débit entrant.
3. Nom réservé : `{:error, %{reason: "reserved_event"}}`. Un SDK ne distingue pas le
   `phx_close` d'un membre de celui du serveur. `Broadcast.check_event/1` est la liste
   unique, appelée aussi par l'API HTTP et le Studio. **Un nouvel événement émis par
   le serveur ou inventé par un SDK commence par `konet:`**, ou s'y ajoute.
4. Log `broadcast`, sauf si `KONET_LOG_BROADCASTS=false`.
5. `Konet.Broadcast.publish(room_id, e, p)`, aussi appelé par l'API HTTP et le
   Studio : compte, range dans l'historique s'il est actif, diffuse. **Renvoyé
   aussi à l'émetteur**, comme tout broadcast Phoenix.
6. `{:noreply, …}` : un broadcast accepté n'a **pas** de réponse. Les SDK sont
   tous construits là-dessus (voir [SDK.md](SDK.md)).

**Piège.** Le log de chaque broadcast passe par un seul GenServer,
`Konet.LogBuffer` (plus une diffusion PubSub vers `studio:logs`). Sous forte
charge il devient le point de sérialisation de tout le serveur ; c'est pour ça
que `KONET_LOG_BROADCASTS` existe.

**`Konet.History`** n'est pas un stockage : une ligne ETS par salle, avec les N dernières entrées `%{event, payload, timestamp}` numérotées. Les messages
expirent `KONET_HISTORY_TTL` secondes après le dernier, **par âge, pas par
occupation** : survivre au départ du dernier membre est tout l'intérêt du tampon.
Les trames binaires n'y entrent jamais.

### La reprise après une coupure

Le contrat (position dans `ref`, `recover` au join, `recovered`) est sur
[`reference.mdx`](../docs/pages/reference.mdx#websocket). La mécanique :

- **Le processus qui numérote diffuse.** Un client qui recevrait 6 avant 5
  reprendrait après 6 et ne saurait jamais que 5 existe. `History.record/4` est donc
  un `call` qui numérote, range, puis diffuse. Un seul processus serait le goulot du
  serveur : les salles sont réparties par un `PartitionSupervisor`, une partition par
  cœur. Historique éteint, rien de tout cela : le canal diffuse lui-même.
- **L'époque** (le début de la position) est tirée à la création de la ligne. Après
  un redémarrage, une vieille position est reconnue comme inconnue au lieu d'être
  comparée à des numéros repartis de zéro.
- **La ligne survit à ses messages** tant que la salle a des membres, et un TTL de
  plus : revenir dans une salle calme doit donner « rien manqué », pas « position
  inconnue ».
- **Le rejeu et le direct se croisent** : le canal est abonné avant de lire
  l'historique. Un message peut arriver par les deux chemins ; c'est le SDK qui
  retient le direct jusqu'au rejeu et écarte les doublons.
- La position vient du client : tout ce qui n'est pas lisible vaut « inconnue ».

### Une trame en un seul morceau

Phoenix laisse le JSON en liste de fragments, et envoyer une liste à un processus la
copie, donc une fois par membre. `KonetWeb.Serializer` l'assemble en un binaire, que
tous partagent : mémoire de l'arrivée de 1 000 membres divisée par 2,6, latence
médiane du scénario `game` par 2.

### La taille d'un message

`KonetWeb.Serializer` voit la trame brute. Au-delà de `KONET_MAX_MESSAGE_BYTES`, il
garde de quoi répondre (`topic`, `ref`) et la renomme `konet:oversized`, que le canal
refuse par `message_too_large`. Pour répondre il a fallu lire la trame : au-delà de
quatre fois la limite, c'est Bandit qui ferme la connexion (`max_frame_size`, dans
`runtime.exs`). L'API HTTP répond `413`.

## 6. Le binaire et le floor

Le contrat (modes, règles, refus, format sur le fil) est sur
[`reference/binary.mdx`](../docs/pages/reference/binary.mdx). Ici, la mécanique.

### `Konet.BinaryMode`

Un sac ETS de lignes `{topic, pid, mode}`, une par membre. `claim/3` passe par
le GenServer pour que « lire le mode en vigueur » et « inscrire un membre »
soient une seule étape : deux premiers arrivants qui demandent des modes
différents donnent un seul gagnant. Dans ce même appel :

- les lignes de processus déjà morts sont nettoyées (leur `:DOWN` peut attendre
  derrière l'appel) ;
- un mode différent de celui des membres présents donne `{:mismatch, current}` ;
- en multiplex, `KONET_MULTIPLEX_MAX_MEMBERS` membres atteints donnent
  `{:full, max}`. Le plafond compte les membres, pas les émetteurs actifs :
  savoir qui est actif voudrait dire suivre chaque trame.

Les membres sont surveillés et retirés à leur mort, ce qui est la seule façon
dont un canal quitte un topic. Le mode est oublié quand le dernier part. Chaque
canal garde son mode en cache au join : le cache ne peut pas vieillir, puisque
le mode ne change que topic vide.

### Le préfixe d'émetteur (multiplex)

Chaque trame relayée en multiplex est précédée de `<<taille::8, user_id>>`. Le
serveur l'écrit parce que lui seul connaît l'émetteur à coup sûr (le `sub` du
jeton) ; un identifiant mis par le client dans ses données pourrait être
n'importe qui. Le préfixe est construit au join, le chemin chaud ne fait que
concaténer (`stamp/2`).

### `Konet.Floor`

Une ligne par topic : `{topic, user_id, pid, depuis_monotone, depuis_horloge}`.

- **Prise atomique** : `:ets.insert_new/2` est un compare-and-swap, la table est
  la seule autorité. Si la ligne disparaît entre l'insertion ratée et la
  lecture, on réessaie, au plus 5 fois, puis on répond « tenu ».
- **Prise répétée** par le détenteur : succès, avec le `since` **d'origine**.
  Le webhook `floor_acquired` ne part que pour une vraie prise. Venue d'une
  autre connexion du même `sub`, elle **déplace** la prise sur cette connexion
  (`take_over/7`, un `select_replace` sur la ligne entière) : un téléphone
  reconnecté qui rappuie garde la parole quand son ancienne socket expire.
- **Libération** par le seul détenteur (`not_holder` sinon), avec le moniteur
  retiré (sinon un canal qui appuie souvent empile un moniteur par appui).
- **Toujours libéré** : à la mort du détenteur (moniteur, raison
  `disconnected`) et au balayage toutes les 5 s des prises plus longues que
  `KONET_FLOOR_MAX_HOLD_MS` (raison `expired`). Ces deux libérations décidées
  par l'arbitre sont annoncées au topic par `Endpoint.broadcast`, détenteur
  compris : c'est ainsi qu'il apprend que son floor a expiré.
- **Deux horloges** : la monotone pour mesurer la durée de prise, l'horloge
  murale pour ce qui part sur le fil (un client ne sait pas lire l'horloge
  monotone du nœud).

Le floor est indexé sur le `user_id`, pas sur la connexion : deux sockets du
même `sub` partagent le floor (étape 15 de la conformance). Mais seule la
connexion qui le tient le libère en partant : `terminate/2` passe son pid à
`Floor.release/3`. Avant la 0.7.1, fermer un autre onglet du même utilisateur,
ou l'expiration de l'ancienne socket après une reconnexion, coupait la parole
de celui qui parlait.

**Piège.** Le `since` de l'annonce de libération est « maintenant », celui de
l'annonce de prise est l'instant de la prise.

### Le chemin chaud

`handle_in(event, {:binary, data}, socket)`, 50 fois par seconde par émetteur
pour des trames de 20 ms. Il fait le minimum : le droit d'émettre (le floor en
exclusif, rien en multiplex, lu depuis le mode en cache), le budget binaire du
socket, puis `broadcast_from!` avec `{:binary, …}`. Ce qui en est absent, et
pourquoi :

- **l'écho** : `broadcast_from!` et non `broadcast!`, renvoyer sa propre voix à
  un parleur est un écho, à pleine puissance sur un téléphone ;
- **l'historique** : 50 trames par seconde pour un rejeu que personne ne peut
  utiliser ;
- **le log par trame** ;
- **la réponse** : seul un refus répond, et au plus une fois par motif et par
  seconde (`refuse_binary/2`, horodatage par motif dans les assigns du canal).

`broadcast_from!` avec une charge binaire prend le *fastlane* de Phoenix : la
trame est encodée une fois et écrite dans le socket de chaque abonné sans passer
par son processus de canal.

## 7. Jetons et budgets

### `Konet.Auth`

- `verify/1` : HS256 avec le secret courant. **`exp` n'est contrôlé que s'il
  est présent** : les clés anon et service n'en ont pas, et le rendre
  obligatoire invaliderait toutes les clés déjà distribuées.
- `sign/1` : ajoute `iat`, rien d'autre.
- `rotate!/0` : nouveau secret (32 octets en hex), re-signe les deux clés, les
  pose dans l'environnement de l'application, puis écrit le secret dans
  `KONET_SECRET_FILE` (mode 0600) s'il est défini. Renvoie
  `persisted`, `path` et `error` pour que le Studio dise ce qui s'est passé.
- Au démarrage, `runtime.exs` lit le fichier de secret **avant**
  `KONET_JWT_SECRET` : le fichier est le plus récent des deux par construction.
- Le mot de passe du Studio se compare en temps constant
  (`Plug.Crypto.secure_compare`). `studio_session_token/0` est ce que garde
  une session connectée : un HMAC-SHA256 du mot de passe, clé
  `SECRET_KEY_BASE`. `valid_studio_session?/1` le compare au mot de passe en
  service : en changer déconnecte toutes les sessions. La clé n'est pas
  décorative : le cookie est signé mais lisible, et une empreinte sans clé
  s'attaquerait hors ligne.

**Piège.** `jwt_secret/0` a une valeur par défaut publiée dans le dépôt
(`"change-me-in-production-min-32-chars!!"`). Elle n'est jamais atteinte en prod
(le démarrage échoue sans secret) ni en dev (secret aléatoire), seulement si la
configuration est absente, en test par exemple.

### `Konet.RateLimiter`

Quatre compteurs ETS, clés en tuples pour que le nettoyage puisse filtrer :

| Budget | Clé | Fenêtre | Défaut |
|---|---|---|---|
| connexions | `{:conn, ip, minute}` | minute | 200 |
| connexions au Studio | `{:login, ip, minute}` | minute | 10 (`KONET_LOGIN_RATE_LIMIT`) |
| broadcasts | `{:msg, socket_id, seconde}` | seconde | 60 |
| trames binaires | `{:bin, socket_id, seconde}` | seconde | 120 |

Fenêtres fixes, pas glissantes : un client peut envoyer deux fois la limite à
cheval sur deux secondes. Le nettoyage, toutes les 120 s, ne supprime que les
fenêtres **terminées** (supprimer toute la table offrait un budget neuf en
pleine fenêtre). Les fenêtres utilisent l'horloge monotone.

## 8. Webhooks

`Konet.Webhooks.emit/2` ne fait rien sans `KONET_WEBHOOK_URL`. Les événements,
leur charge et ce qu'un récepteur doit gérer :
[`server/configuration.mdx#webhooks`](../docs/pages/server/configuration.mdx).
Qui émet quoi :

| Événement | Émis par |
|---|---|
| `channel_occupied`, `channel_vacated` | `ChannelRegistry`, au passage de 0 à 1 et de 1 à 0 |
| `member_joined`, `member_left` | `RoomChannel.join/3` et `terminate/2` |
| `floor_acquired`, `floor_released` | `Konet.Floor` |

La mécanique :

- Le corps est encodé **une fois**, avec un `id` aléatoire : les reprises
  envoient le même `id`.
- Chaque tentative est une tâche courte sous `Konet.WebhookSupervisor`
  (`max_children: KONET_WEBHOOK_CONCURRENCY`). Pool plein : l'événement est
  abandonné et journalisé, pas mis en file.
- L'attente entre deux tentatives est un `Process.send_after/3` vers
  `Konet.Webhooks`, pas un `sleep` dans la tâche : une reprise en attente
  n'occupe pas de place dans le pool. Contrepartie : les reprises en attente
  sont perdues si ce processus meurt.
- `:httpc`, délai de 5 s, HTTPS vérifié explicitement (`verify_peer`, magasin
  de certificats du système, contrôle du nom d'hôte).
- Pas de reprise sur un 4xx autre que 408 et 429.

**Piège.** `ChannelRegistry` compte des **canaux**, pas des utilisateurs : un
même utilisateur dans une salle avec deux sockets compte deux. Et les casts
`joined` / `left` sont asynchrones : `channel_vacated` peut suivre de peu un
`member_left` qui arrive, lui, par un autre chemin. L'ordre n'est jamais
garanti.

## 9. Le Studio

Six LiveViews sous `/studio`, dans une `live_session` dont le hook
`KonetWeb.Studio.Auth` renvoie vers `/studio/login` quand un mot de passe est
défini et que le `studio_session` de la session ne correspond plus au mot de
passe en service (voir `Konet.Auth` en section 7). Le même contrôle existe en
plug (`:require_studio_auth`) pour la première requête HTTP. La page de login
est une chaîne HTML rendue par `StudioAuthController`, sans police externe : le
serveur n'a aucune dépendance réseau sortante.

`create/2` compte l'essai (`RateLimiter.check_login/1`, par IP) **avant** de
vérifier le mot de passe : un bon mot de passe coûte un essai comme un mauvais,
et la limite ne se sonde pas. Réponses : redirection, 401, ou 429 au-delà. La
session est renouvelée à la connexion (`renew: true`) et jetée à la
déconnexion (`drop: true`).

| Page | Données | Rafraîchie par |
|---|---|---|
| Overview | `Metrics.get/0` | PubSub `studio:metrics` (chaque seconde, et à chaque connexion ou déconnexion) |
| Channels | `ChannelRegistry.list/0` | PubSub `studio:channels` |
| Presence | `Presence.list/1` pour chaque salle | PubSub `studio:channels` |
| Logs | `LogBuffer.list/0`, puis le flux | PubSub `studio:logs` ; pause possible |
| Broadcast | — | envoie par `Endpoint.broadcast`, compte le message, l'inscrit dans l'historique |
| Keys | l'environnement de l'application | — |

**La page Keys sans mot de passe** ne montre rien de plus que la clé anon : la
clé service est masquée, le secret ne peut pas être révélé, et `rotate` /
`toggle_secret` sont ignorés côté serveur (pas seulement grisés). Au démarrage,
`Konet.Application` journalise un avertissement si l'endpoint sert sans mot de
passe. Garde-fou : `test/konet_web/live/keys_live_test.exs`.

Les assets (`assets/js/app.js`, `assets/css/app.css`) ne font que brancher le
socket LiveView et styler : esbuild, sans Tailwind. `priv/static/assets/` est
ignoré par git et rempli par `mix assets.deploy` dans l'image.

## 10. Métriques et télémétrie

**`Konet.Metrics`** compte les connexions en **surveillant le processus du
socket**, ouvert dans `UserSocket.connect/3`. Avant, l'incrément était par
socket et le décrément par canal : un client dans trois salles décomptait trois
fois, et la jauge dérivait vers zéro partout à la fois (Studio, `/metrics`,
`/api/health`, `konet status`). Un moniteur ne peut pas dériver.

Le total des messages est un `:ets.update_counter/4` à compteurs décentralisés,
sans passer par le GenServer : `message_sent/0` tourne pour chaque trame
binaire. Le débit est la différence de deux lectures, une fois par seconde.

| Sortie | Contenu | Accès |
|---|---|---|
| `GET /api/health` | statut, version, connexions, uptime | public, sert au healthcheck de l'image |
| `GET /api/metrics` | connexions, total, débit, refus, mémoire, uptime, nombre de salles, en JSON | service key |
| `GET /metrics` | les mêmes, plus les refus par motif, les durées et la file d'attente, au format Prometheus, écrits à la main | service key |
| télémétrie `[:konet, :server]` | connexions, salles, total, débit, toutes les 10 s | dans le nœud |

`KonetWeb.Telemetry.metrics/0` déclare des métriques, mais **aucun reporter
n'est attaché** : brancher `TelemetryMetricsPrometheus` ou la console est la
seule étape restante.

**Les durées** viennent de l'événement `[:phoenix, :channel_handled_in]` que Phoenix
émet après chaque message, en histogramme (les mêmes compteurs ETS). Elles couvrent
le travail du canal, diffusion comprise, pas le réseau ni l'attente avant lui : la
latence de bout en bout se mesure avec [`loadtest/`](../loadtest/README.md). Rien ne
mesure la mémoire par salle ni le volume sortant.

**Piège.** `/metrics` exige la service key, alors que la plupart des
installations Prometheus supposent un `/metrics` ouvert : configurer
`bearer_token` dans le job.

## 11. L'API HTTP

`KonetWeb.AdminController`, routes et réponses :
[`reference.mdx`](../docs/pages/reference.mdx#http). `require_service_key/1`
lit `Authorization: Bearer`, vérifie le jeton et exige `role: "service"`.

`broadcast/2` vérifie la clé **avant** les paramètres (un appel anonyme reçoit
401, jamais une indication sur les champs), puis renvoie un 400 JSON qui nomme
le champ manquant. Il ne passe par aucun budget, exprès : seule la clé service
y mène, et elle permet déjà tout le reste de l'API ; limiter un backend de
confiance perdrait ses messages sans bruit.
