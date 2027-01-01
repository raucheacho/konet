# Quand ça casse

Une fiche par incident : symptôme, cause, geste. Un incident nouveau, une fois
compris, s'ajoute ici. Les fuites de secrets ont leur propre table dans
[SECURITY.md](SECURITY.md#8-gestes-en-cas-de-fuite).

---

## Connexion des clients

### Tous les clients échouent à se connecter, sans message

Le serveur refuse la poignée de main par un `403` au corps vide : jeton mal
signé ou expiré, origine refusée, ou budget de l'IP épuisé. Le client ne sait
pas lequel ; le SDK reconnecte jusqu'à `failed`.

1. Le secret : le jeton a-t-il été signé avec le secret **en service** ? Le
   serveur prend `KONET_SECRET_FILE` avant `KONET_JWT_SECRET` ; après une
   rotation dans le Studio, les anciennes clés ne valent plus rien. En dev, un
   serveur sans secret en tire un nouveau à chaque démarrage (affiché sur
   stderr).
2. L'origine : depuis un navigateur, la page est-elle dans
   `KONET_ALLOWED_ORIGINS` ?
3. Le budget : beaucoup de clients derrière la même IP (bureau, proxy sans
   `KONET_TRUST_PROXY_HEADERS`) dépassent 200 connexions par minute.
4. Décoder le jeton (jwt.io, ou `cut -d. -f2 | base64 -d`) : `exp` passé ?

### Un client se connecte mais ne peut pas rejoindre une salle

Lire le motif du refus (`channel.on('error')` en JS, l'erreur de `Subscribe` en
Go et Python) :

| Motif | Geste |
|---|---|
| `unauthorized` | le claim `channels` du jeton ne couvre pas ce topic ; le joker ne vaut qu'en fin d'entrée |
| `binary_mode_mismatch` | les membres présents utilisent l'autre mode ; tous doivent demander le même, même ceux qui n'envoient que du texte |
| `topic_full` | plafond multiplex atteint (`KONET_MULTIPLEX_MAX_MEMBERS`) |
| `invalid_sender_id` | `sub` de plus de 255 octets, en multiplex |

La page Logs du Studio montre les `join_denied`.

### Derrière un proxy, des clients reçoivent des refus au hasard aux heures chargées

`KONET_TRUST_PROXY_HEADERS` n'est pas à `true` : toutes les connexions portent
l'IP du proxy et partagent un seul budget de 200 par minute. Le mettre à `true`.
S'il l'est déjà, `KONET_TRUSTED_PROXY_HOPS` est trop bas : derrière un CDN puis
Traefik, il faut 2, sinon tous les clients partagent l'IP du CDN
([SECURITY.md](SECURITY.md#5-le-réseau)).

### Une appli mobile revient au premier plan et ne reçoit plus rien

Le socket a été coupé par le serveur pendant la suspension (45 s sans
battement) sans que l'appli le sache. Avec `@raucheacho/konet-rn`, c'est géré.
Avec le cœur JS seul, appeler `client.checkConnection()` au retour au premier
plan. En Go ou Python, pas de mécanisme : le battement suivant détecte la
coupure (30 s plus 10 s au pire).

### Des messages envoyés n'arrivent pas, sans erreur

Le budget de 60 broadcasts par seconde et par socket est dépassé. Le refus
arrive en événement `send_error` dans les quatre SDK : l'écouter pour le voir.
Réduire le débit (regrouper les positions, par exemple) ou monter
`KONET_RATE_LIMIT`.

Si le motif est `publish_denied`, le jeton porte un claim `publish` qui ne couvre
pas ce topic, ou qui n'est pas une liste (`null`, une chaîne). Corriger le jeton
dans le backend, puis reconnecter le client : le droit est fixé au join.

## Binaire et floor

### Personne ne s'entend, les trames sont refusées

`binary_error` avec `floor_required` : le client émet sans tenir le floor, ou
son floor a expiré après `KONET_FLOOR_MAX_HOLD_MS` (30 s par défaut). Le
détenteur reçoit pourtant `konet:floor` avec `holder: null` à l'expiration :
l'appli doit l'écouter et cesser d'émettre. Pour des prises plus longues,
monter la variable.

`rate_limited` : plus de 120 trames par seconde par socket. Des trames de
20 ms en font 50 ; vérifier que le client n'envoie pas plusieurs flux sur le
même socket.

### Quelqu'un apparaît comme parlant alors qu'il est parti

Ne devrait plus arriver : le serveur annonce `holder: null` à la mort du
détenteur et au balayage. Si cela arrive, l'appli n'écoute pas `konet:floor`, ou
le serveur a moins que la version qui annonce ces libérations (avant la
correction listée dans [TESTING.md](TESTING.md#4-les-corrections-à-ne-pas-défaire)).

## Serveur et Studio

### Le conteneur redémarre en boucle

`docker logs konet-server` :

- `environment variable SECRET_KEY_BASE is missing` ou `KONET_JWT_SECRET is
  missing` : variable absente. Le compose le dit avant de démarrer ; une image
  lancée à la main non.
- Une erreur `String.to_integer` : une variable numérique contient autre chose
  qu'un entier (un commentaire collé à la valeur dans un `.env`, par exemple).

### La rotation du secret a été perdue après un redémarrage

`KONET_SECRET_FILE` n'est pas défini, ou pointe hors d'un volume. Le compose le
règle sur `/data/jwt_secret` avec le volume `konet-data`. Le Studio l'avait dit
au moment de la rotation. Refaire la rotation après avoir monté le volume, ou
reporter le secret dans `KONET_JWT_SECRET`.

### Le Studio répond « Too many attempts »

Plus de `KONET_LOGIN_RATE_LIMIT` (10) essais de connexion en une minute depuis
cette IP. Attendre la minute. Si tout le monde est bloqué en même temps derrière
un proxy, voir la fiche sur les refus derrière un proxy : le serveur voit une
seule IP.

### Tout le monde a été déconnecté du Studio

Normal après un changement de `KONET_STUDIO_PASSWORD` ou de `SECRET_KEY_BASE` :
une session est liée aux deux. Aussi une fois au passage à la version qui a
introduit ce lien, l'ancien format de session n'étant plus lu.

### Le conteneur refuse de démarrer : « must be an integer »

Une variable numérique contient autre chose qu'un entier, souvent un
commentaire collé à la valeur dans l'éditeur de la plateforme. Le message nomme
la variable.

### Le Studio est sans CSS

L'image a été construite sans `mix assets.deploy`, ou dans un autre ordre que
`assets.deploy` → `compile` → `release` ([INFRASTRUCTURE.md](INFRASTRUCTURE.md#3-limage)).

### Le serveur ralentit sous forte charge

Le premier suspect est le log de chaque broadcast, qui passe par un seul
GenServer. Mettre `KONET_LOG_BROADCASTS=false`. Ensuite, un topic multiplex
trop peuplé (*n × (n − 1)* flux) : baisser `KONET_MULTIPLEX_MAX_MEMBERS`. Puis une
salle trop peuplée : un message y coûte autant de livraisons que de membres.

`/metrics` départage : `konet_run_queue` durablement au-dessus de 0, le processeur
ne suit plus ; `konet_message_duration_seconds` qui monte seul, ce sont les salles ;
`konet_refusals_total` qui grimpe, un client insiste (le motif dit pourquoi).

### Tout le monde est coupé d'un coup, `:emfile` dans les logs

Plus de fichiers disponibles, donc de connexions : les processus qui acceptent
tombent et emportent celles qui étaient ouvertes. Jusqu'à la 0.7.1, l'image gardait
la limite de Docker, souvent 1 024, d'où une panne vers 1 000 clients : passer à une
version plus récente, ou donner `--ulimit nofile=65536:65536` au conteneur.

### Des messages refusés par `message_too_large`

Un message dépasse `KONET_MAX_MESSAGE_BYTES` (256 Ko depuis la 0.8.0 ; avant, 8 Mo).
Mieux vaut déposer le fichier ailleurs et diffuser son URL ; sinon, monter la limite.

### Des webhooks manquent

Les journaux du serveur disent pourquoi : `dropped: N deliveries already in
flight` (monter `KONET_WEBHOOK_CONCURRENCY`), `returned 4xx, not retrying` (le
récepteur a refusé), `failed after N attempts`. Les reprises en attente sont
perdues à un redémarrage. Un événement en double est normal : dédupliquer sur
`id`.

### Prometheus ne récupère rien sur `/metrics`

`/metrics` exige la service key : `bearer_token` dans le job de scrape.

## CLI

### « Is the docker daemon running? » alors qu'il tourne

Le CLI cherche le socket dans `DOCKER_HOST`, puis Docker Desktop, Colima,
`$XDG_RUNTIME_DIR`, `/var/run`. L'erreur liste ce qui a été essayé. Pour un
emplacement inhabituel : `export DOCKER_HOST=unix:///chemin/docker.sock`.

### `konet start` lance une ancienne version du serveur

`start` ne tire l'image que si elle manque. `konet stop && docker pull
ghcr.io/raucheacho/konet:latest && konet start`. `konet upgrade` le fait pour
une installation par script.

### `konet upgrade` ne met rien à jour

Installation Homebrew ou Scoop : c'est voulu, il affiche la commande du
gestionnaire. Un build local (`dev`) ne se met jamais à jour lui-même.

### `konet channels` ou `publish` répondent « unauthorized »

La `service_key` de `konet.config.toml` ne correspond pas au secret du serveur
lancé (fichier modifié après `start`, ou rotation faite dans le Studio). Refaire
`konet keys generate`, puis `konet stop && konet start`.

## Publication

### Le job « CLI (docs in sync) » échoue

Le README racine a changé sans sa copie : `cp README.md konet-cli/README.md`
(idem pour `LICENSE`).

### Une release n'a pas déplacé `latest`

Vérifier les deux règles `latest` de `release-server.yml`. Sans celle sur le
tag, une release publie `X.Y.Z` mais pas `latest`.

### Le module Go `vX.Y.Z` est introuvable

Le tag `sdk/go/vX.Y.Z` n'a pas été poussé : relancer `release-sdk-go.yml` (il
sort en succès si le tag existe déjà).

## Le site public

### Le site est en ligne mais sans style, ou ses liens mènent à des 404

`NEXT_PUBLIC_BASE_PATH` n'a pas été passé au build : le site est servi sous
`/konet` et les liens pointent à la racine. Il vient de
`actions/configure-pages` dans `deploy-docs.yml`. En local, il doit rester vide.

### Les fichiers `_next/` répondent 404 sur GitHub Pages

Jekyll a tourné et ignoré les dossiers commençant par `_` : `out/.nojekyll`
manque.

### Une correction de la doc n'apparaît pas en ligne

Elle n'est pas sur `main`, ou le push ne touchait pas `docs/`. Fusionner
`develop` dans `main`, ou lancer `gh workflow run deploy-docs.yml`.

### Le job « Docs » échoue sur un emoji

Le site n'en contient pas, par choix. Retirer le caractère signalé ; pour une
coche dans un tableau, écrire « Yes ».

### `bun run build` échoue sous Bun avec des chunks introuvables

Les workers de build de Next 14 cassent sous le runtime Bun : les scripts de
`docs/package.json` passent par `node`. Ne pas les remplacer par `next build`.
