# Guide du développeur

Les gestes du quotidien, étape par étape. Chaque étape renvoie au document qui
l'explique : ce guide ne répète rien. Quand quelque chose casse, voir
[RUNBOOKS.md](RUNBOOKS.md).

## 1. Installer sa machine

| Outil | Version | Pour | Où elle est fixée |
|---|---|---|---|
| Elixir | 1.16.3 | Le serveur | `konet-server/mix.exs` (`~> 1.16`), `.github/workflows/ci.yml`, `konet-server/Dockerfile` |
| Erlang/OTP | 26.2 (CI), 26.2.5 (image) | Le serveur | `ci.yml`, `Dockerfile` |
| Go | 1.25 (CLI), 1.23 (SDK) | Le CLI, le SDK Go, la conformance | `konet-cli/go.mod`, `sdk/go/go.mod` |
| Node | 20 | SDK JS et React Native, esbuild du Studio, l'exemple | `ci.yml`, `Dockerfile` |
| Python | 3.10 minimum, 3.12 en CI | SDK Python, l'agent de l'exemple | `sdk/python/pyproject.toml`, `ci.yml` |
| Bun | récent | Le site public (`docs/`) seulement | `docs/bun.lock` |
| Docker | récent | `konet start`, le compose | |
| `gh` | | Les PR, vérifier une attestation | |

Elixir et OTP sont écrits deux fois, dans `ci.yml` et dans le `Dockerfile` : un
changement de version touche les deux. Les versions de Go suivent `go.mod` (la
CI lit `go-version-file`).

## 2. Lancer en local

### Le serveur depuis les sources

```bash
cd konet-server
mix setup            # deps.get + esbuild + assets
mix phx.server       # http://localhost:4000, Studio sur /studio
```

Sans `KONET_JWT_SECRET` ni `KONET_SECRET_FILE`, le serveur de dev tire un secret
au hasard à chaque démarrage et l'affiche sur stderr : les jetons ne survivent
pas à un redémarrage. Pour garder des clés, exporter `KONET_JWT_SECRET` (le même
que celui d'un `konet.config.toml` si l'on veut ses clés). Les autres variables
s'exportent de la même façon (`KONET_HISTORY_LIMIT=50 mix phx.server`). Le
détail dev / prod : [INFRASTRUCTURE.md](INFRASTRUCTURE.md#2-la-configuration-du-serveur).

Pas de rechargement à chaud du code Elixir (`code_reloader: false`) : redémarrer
après une modification. Les assets du Studio, eux, se reconstruisent seuls.

### Le serveur publié, par le CLI

```bash
cd konet-cli && go build -o konet . && cd ..
mkdir -p /tmp/konet-essai && cd /tmp/konet-essai
konet init && konet keys generate && konet start
konet status && konet studio
konet stop
```

Pour faire tourner **son** code serveur par le CLI :

```bash
docker build -t konet:dev konet-server
konet start --image konet:dev
```

Ou par le compose, sans écraser l'image publiée :
`KONET_IMAGE=konet:dev docker compose up -d --build`.

### Les SDK

```bash
cd sdk/js && npm ci && npm run typecheck && npm test && npm run build
cd sdk/react-native && npm ci --legacy-peer-deps && npm run typecheck && npm test && npm run build
cd sdk/go && go vet ./... && go test -race ./...
cd sdk/python && pip install -e '.[dev]' && pytest -q
```

Le SDK React Native résout le cœur depuis `../js` (alias `tsconfig` et
`vitest`), d'où `--legacy-peer-deps` : voir [SDK.md](SDK.md#5-react-native--sdkreact-native).

### L'exemple live-room

Mode d'emploi côté utilisateur : [`examples/live-room/README.md`](../examples/live-room/README.md).
L'appli web consomme le SDK JS **local** (`file:../../../sdk/js`) : une
modification du SDK s'y voit après `npm run build` dans `sdk/js`. L'agent
Python peut se multiplier (`AGENT_COUNT`, débit affiché toutes les deux secondes) ;
pour mesurer, utiliser [`loadtest/`](../loadtest/README.md).

### Le site public

```bash
cd docs && bun install && bun run dev    # http://localhost:3000
bun run build                            # export statique dans docs/out/
```

Les scripts passent par `node` et non par Bun (les workers de build de Next 14
cassent sous Bun) : voir le champ `comment` de `docs/package.json`.

## 3. Ajouter une fonction de bout en bout

Exemple réel : « un plafond de membres sur les topics multiplex »
(commits `9df8bfe`, `ee7fc56`, `acdc4fb`). L'ordre est toujours le même, et la
règle est qu'**aucun client ne reste en retard** : un comportement du serveur
qui change met à jour, dans le même lot de commits, tout ce qui le consomme.

1. **Une branche** depuis `develop`, ou `develop` directement pour un petit
   changement.
2. **Le serveur** : le module concerné dans `konet-server/lib/konet/` (ici
   `binary_mode.ex`), et `room_channel.ex` s'il faut une nouvelle réponse
   (ici `topic_full`). Où vit quoi : [SERVER.md](SERVER.md).
3. **La variable**, s'il y en a une : lue dans le bloc commun de
   `config/runtime.exs` (les blocs `:prod` et `:dev` ne gardent que ce qui
   diffère) ; ajoutée à `docker-compose.yml`, à `konet-server/.env.example`
   (commentaire sur sa propre ligne) et à `konet-cli/internal/config/config.go`
   (`ServerEnv`). Ce dernier point n'est pas facultatif : le test
   `TestServerEnvCoversEveryServerVariable` du CLI lit `runtime.exs` et échoue
   tant qu'une variable du serveur n'a pas de clé dans `konet.config.toml`.
4. **Le test serveur**, dans `konet-server/test/` (ici
   `binary_mode_test.exs` et `room_channel_test.exs`) : [TESTING.md](TESTING.md).
5. **Les quatre SDK** quand le contrat change : JS (`sdk/js/src/`), Go, Python,
   et les réexportations de `sdk/react-native/src/index.ts`. Chacun avec son
   test. Ce que les quatre doivent respecter : [SDK.md](SDK.md#1-le-contrat-commun).
6. **La conformance** : une étape dans `conformance/{js,go,python}` et sa ligne
   dans `conformance/README.md`.
7. **La doc** :

   | Ce qui a changé | Page publique | Doc interne |
   |---|---|---|
   | Une variable d'environnement | `server/configuration.mdx` (et `reference/binary.mdx` pour le binaire) | [INFRASTRUCTURE.md](INFRASTRUCTURE.md) si elle touche l'image ou le CLI |
   | Un événement, une réponse, une erreur | `reference.mdx`, `reference/*.mdx` | [SERVER.md](SERVER.md) |
   | Un webhook | `server/configuration.mdx#webhooks` | [SERVER.md](SERVER.md#8-webhooks) |
   | Une méthode de SDK | `sdks/<langage>.mdx`, `sdks.mdx` (table) | [SDK.md](SDK.md) |
   | Une commande du CLI | `cli.mdx` | [CLI.md](CLI.md) |
   | Le Studio | `server/studio.mdx` | [SERVER.md](SERVER.md#9-le-studio) |
   | Le README racine | — | copier dans `konet-cli/README.md` (la CI compare les deux) |

8. **Vérifier** : la suite du composant, puis `./conformance/run.sh`, puis
   `cd docs && bun run build`.
9. **Commiter** : message court, en français, en minuscules.

## 4. Publier une version

Un seul tag publie tout, à la même version : CLI, image, SDK JS, React Native,
Python et Go. Le détail des six workflows : [INFRASTRUCTURE.md](INFRASTRUCTURE.md#5-publier).

1. Pousser `develop`, ouvrir la **PR `develop` → `main`** (`gh pr create`), la
   CI tourne dessus. Fusionner.
2. Choisir la version : elle s'applique à tous les paquets, changés ou non.
3. `git checkout main && git pull && git tag vX.Y.Z && git push origin vX.Y.Z`.
4. Suivre les six workflows (`gh run list`). Vérifier la page de la release
   (archives, sommes de contrôle, étape *Attest build provenance*), l'image sur
   GHCR, npm et PyPI.
5. Ne rien changer dans le dépôt ensuite : les versions écrites dans
   `package.json` et `pyproject.toml` restent à `0.1.0`, les workflows les
   réécrivent depuis le tag.

Un SDK React Native qui exige une nouvelle version du cœur se règle dans sa
`peerDependencies` (`>=0.8.0` aujourd'hui), dans le même lot.

## 5. Mettre la doc en ligne

Le site est republié par `deploy-docs.yml` à chaque push sur `main` qui touche
`docs/`. Une correction de doc suit donc le chemin d'une PR `develop` → `main` ;
`workflow_dispatch` permet de relancer la publication à la main
(`gh workflow run deploy-docs.yml`). Les pièges de la publication :
[RUNBOOKS.md](RUNBOOKS.md#le-site-public).
