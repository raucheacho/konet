# Infrastructure

L'image, la configuration du serveur, le compose, la CI, les publications et le
site public. Le déploiement vu de l'utilisateur (Coolify, Dokploy, VPS, proxy)
est sur [`server/deployment.mdx`](../docs/pages/server/deployment.mdx) ; les
variables une par une, sur
[`server/configuration.mdx`](../docs/pages/server/configuration.mdx).

## 1. Trois façons de faire tourner le serveur

| | Lancé par | Configuré par | Pour |
|---|---|---|---|
| `konet start` | le CLI, par l'API Docker | `konet.config.toml` | développer |
| `mix phx.server` | soi-même | variables exportées | développer le serveur |
| `docker-compose.yml` | compose, Coolify, Dokploy | `.env`, variables de la plateforme | la production |

Ce qui diffère réellement entre le CLI et la production : TLS (aucun en local),
le port (même numéro des deux côtés avec le CLI, 4000 fixe dans le conteneur
avec le compose), les variables que le CLI ne sait pas passer (voir
[CLI.md](CLI.md#2-konetconfigtoml)), et l'absence de volume pour le secret avec
le CLI.

## 2. La configuration du serveur

```
config/config.exs     valeurs de compilation, communes (endpoint, esbuild, logger)
  ├── dev.exs         port 4000, check_origin false, observateur esbuild
  ├── test.exs        server: false, port 4002, secret de test fixe
  └── prod.exs        logger :info
config/runtime.exs    lu au démarrage : toutes les variables KONET_*
```

`runtime.exs` a un bloc commun à `:dev` et `:prod` (limites, proxy, historique,
webhooks, mot de passe du Studio), puis un bloc par environnement qui ne garde
que ce qui diffère. Avant, tout était écrit deux fois, et une variable ajoutée à
un seul bloc n'avait aucun effet dans l'autre : **une variable nouvelle va dans
le bloc commun**, sauf si elle doit vraiment différer. Différences voulues :

| | `:prod` | `:dev` |
|---|---|---|
| `SECRET_KEY_BASE` | obligatoire (le démarrage échoue) | valeur de dev par défaut |
| Secret JWT | `KONET_SECRET_FILE`, sinon `KONET_JWT_SECRET`, sinon échec | idem, sinon un secret aléatoire par démarrage, affiché sur stderr |
| `KONET_ANON_KEY`, `KONET_SERVICE_KEY` | lues | non lues (la page Keys les lit directement dans l'environnement) |
| `KONET_ALLOWED_ORIGINS` | lue | non lue : origines ouvertes |
| URL publique | `https://<KONET_HOST>:443` | `KONET_HOST` |

`parse_int` lève une erreur qui nomme la variable sur une valeur non entière :
une variable mal écrite empêche le démarrage, ce qui vaut mieux qu'une limite
fausse. Le cas typique est un commentaire collé après la valeur dans l'éditeur
d'environnement de Coolify ou Dokploy ; `.env.example` met donc ses
commentaires sur leur propre ligne.

## 3. L'image

`konet-server/Dockerfile`, en deux étapes.

**Construction** (`hexpm/elixir:1.16.3-erlang-26.2.5-debian-bookworm-…`) :
Node 20 installé à part (l'image Elixir n'en a pas, esbuild en a besoin),
dépendances récupérées et compilées **avant** de copier `lib/` (un changement de
code ne recompile pas les dépendances), puis `mix assets.deploy`,
`mix compile`, `mix release`. Seuls `config.exs`, `prod.exs` et `runtime.exs`
sont copiés : pas de secret de dev dans l'image.

- `KONET_VERSION` arrive en argument de build ; `mix.exs` en fait la version de
  l'application, que `/api/health` et le Studio affichent. Un build local dit
  `0.0.0-dev`.
- `ENV ERL_FLAGS="+JMsingle true"` dans l'étape de construction seulement : le
  JIT de la BEAM double-mappe la mémoire du code, ce que QEMU n'émule pas, et le
  build arm64 sur un runner amd64 plantait.
- **Piège.** L'ordre `assets.deploy` → `compile` → `release` est porteur :
  `priv/static/assets/` est ignoré par git, et une release sans
  `assets.deploy` donne un Studio sans CSS.

**Exécution** (`debian:bookworm-slim`) : `curl` pour le healthcheck,
utilisateur `nobody`, `/data` créé et donné à `nobody` (un volume nommé neuf
hérite d'un dossier inscriptible), `PHX_SERVER=true` (une release ne démarre pas
l'endpoint sans), healthcheck `curl -f /api/health` toutes les 30 s.

`rel/env.sh.eex`, lu à chaque démarrage de la release, monte la limite de fichiers
ouverts à 65 536 : Docker démarre souvent un conteneur à 1 024, et une connexion est
un fichier. Ne pas demander le maximum permis : il peut valoir un milliard, et la
BEAM dimensionne sa table de ports dessus.

`konet-server/Dockerfile.dev` existe pour une boucle de dev en conteneur ; rien
ne le référence.

## 4. Le compose

`docker-compose.yml`, un service `konet-server` :

- image `${KONET_IMAGE:-ghcr.io/raucheacho/konet:latest}`, avec un `build:` sur
  `./konet-server` : `KONET_IMAGE=konet:dev docker compose up -d --build`
  construit le code local sans écraser l'image publiée ;
- `${VAR:?message}` pour `KONET_JWT_SECRET`, `SECRET_KEY_BASE` et
  `KONET_STUDIO_PASSWORD` : le compose refuse de démarrer avec un message
  lisible, au lieu d'un conteneur qui boucle en erreur ;
- `KONET_SECRET_FILE=/data/jwt_secret` sur le volume `konet-data` ;
- `ports: "${KONET_PORT:-4000}:4000"`. Un passage à `expose:` a déjà été essayé
  et défait : sans port publié, un `docker compose up` sur un VPS n'était plus
  joignable. Sur une plateforme avec domaine, le port publié est inutile mais
  inoffensif ; le fermer par un `docker-compose.override.yml` (ignoré par git) ;
- **pas d'étiquettes Traefik** dans le fichier suivi : Coolify et Dokploy
  génèrent les leurs, des étiquettes écrites à la main entrent en collision.

`konet-server/.env.example` est le modèle des variables ; `.env.local` à la
racine (ignoré, et `.env` en est un lien) contient des valeurs de travail.

**Piège.** Un `$` dans une valeur est interprété par compose, et Coolify comme
Dokploy font leur propre interpolation avant : préférer des secrets en hex
(`openssl rand -hex 32`).

## 5. Publier

Tous les workflows de publication partent du même déclencheur, un tag `v*`.
Le geste : [GUIDE-DEVELOPPEUR.md](GUIDE-DEVELOPPEUR.md#4-publier-une-version).

| Workflow | Publie | Où | Secret |
|---|---|---|---|
| `release-cli.yml` | binaires (6 plateformes), cask Homebrew, manifeste Scoop, attestation de provenance | GitHub Releases, `raucheacho/homebrew-tap`, `raucheacho/scoop-bucket` | `HOMEBREW_TAP_TOKEN`, `SCOOP_BUCKET_TOKEN` |
| `release-server.yml` | image amd64 + arm64 | `ghcr.io/raucheacho/konet` | `GITHUB_TOKEN` |
| `release-sdk-js.yml` | `@raucheacho/konet-js` | npm, par publication de confiance (OIDC) | — |
| `release-sdk-rn.yml` | `@raucheacho/konet-rn` | npm, par publication de confiance (OIDC) | — |
| `release-sdk-python.yml` | `konet` | PyPI, par publication de confiance (OIDC) | — |
| `release-sdk-go.yml` | le tag `sdk/go/vX.Y.Z` | le proxy des modules Go | `GITHUB_TOKEN` |

Ce qu'il faut savoir de chacun :

- **npm** : aucun jeton stocké. Chaque paquet déclare sur npmjs.com
  (Settings, Trusted Publisher) le dépôt `raucheacho/konet` et son fichier de
  workflow ; npm >= 11.5.1 (Node 24) est requis. Les deux workflows acceptent
  aussi un lancement manuel avec un tag, pour republier un tag déjà poussé :
  `gh workflow run release-sdk-js.yml -f tag=vX.Y.Z`.

- **CLI** : GoReleaser tourne avec `workdir: konet-cli` et refuse les chemins
  hors de ce dossier, d'où les copies `konet-cli/README.md` et
  `konet-cli/LICENSE`, livrées dans chaque archive. Le job `cli-docs-in-sync`
  de la CI échoue si elles divergent de la racine (`cp README.md konet-cli/`).
  Windows reçoit un `.zip` (une seule entrée `format_overrides`). La provenance
  se vérifie avec `gh attestation verify <archive> --repo raucheacho/konet`.
- **Image** : `docker/metadata-action` publie `X.Y.Z`, `X.Y` et `latest`.
  `latest` a deux règles, branche par défaut **et** tag `v*` : sans la seconde,
  une release ne déplaçait pas `latest`, que le CLI tire par défaut.
- **JS et RN** : `npm ci`, puis `npm version` depuis le tag, puis publication.
  Les deux workflows tournent en parallèle sans souci : le build RN marque le
  cœur `external` et le résout depuis les sources voisines.
- **Python** : un script réécrit `version` dans la section `[project]` de
  `pyproject.toml` et `__version__` dans `__init__.py`, et échoue s'il ne trouve
  pas l'un des deux.
- **Go** : un module dans un sous-dossier se versionne par un tag préfixé du
  chemin. Le workflow crée `sdk/go/vX.Y.Z` à partir de `vX.Y.Z` ; il sort en
  succès si le tag existe déjà, en échec si le push échoue
  (`set -euo pipefail`).

## 6. La CI

`ci.yml`, sur chaque push vers `main` et `develop` :

| Job | Ce qu'il vérifie |
|---|---|
| Serveur | `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix test` |
| CLI (docs in sync) | `README.md` et `LICENSE` identiques à leur copie dans `konet-cli/` |
| CLI | `gofmt`, build, `go vet`, `go test` |
| SDK Go | `gofmt`, build, `go vet`, `go test -race` |
| SDK JS | `npm ci`, typecheck, tests, build |
| SDK React Native | `npm ci --legacy-peer-deps`, typecheck, tests, build |
| SDK Python | installation, `compileall`, `pytest` |
| Docs | aucun emoji dans `docs/pages`, puis `bun run build` |

`conformance.yml`, à part parce que ses filtres `paths:` (serveur, SDK,
conformance) s'appliquent à tout le workflow : il démarre un serveur et joue le
scénario dans les trois langages.

## 7. Le site public

Next 14 + Nextra 2 (thème docs) dans `docs/`, pages en MDX dans `docs/pages/`,
ordre et titres du menu dans les `_meta.json`. Export statique (`output:
'export'`) dans `docs/out/` (ignoré par git).

`deploy-docs.yml` le publie sur GitHub Pages à chaque push sur `main` qui touche
`docs/` (ou à la main, `workflow_dispatch`), un déploiement à la fois sans
annuler celui en cours. Deux détails tiennent la publication debout :

- **`NEXT_PUBLIC_BASE_PATH`** vient de `actions/configure-pages` : `/konet` pour
  un site de projet, vide pour un domaine personnalisé. `next.config.js`
  ramène `/` à vide (Next refuse un `basePath` de `/`). Tous les liens et
  assets en dépendent.
- **`out/.nojekyll`** : Nextra produit `_next/`, et Jekyll ignore les dossiers
  qui commencent par `_`.

Le référencement tient en quatre points :

- chaque page porte une `description` dans son en-tête MDX, à écrire pour toute
  nouvelle page ;
- `theme.config.tsx` ajoute l'URL canonique, l'image de partage (`og.png`) et
  les données structurées de l'accueil. Le domaine est dans `docs/site.ts` et
  dans `docs/public/robots.txt` ;
- `scripts/sitemap.mjs` écrit `out/sitemap.xml` à la fin du build, à partir des
  URL canoniques : une page sans URL canonique fait échouer le build ;
- Cloudflare ajoute ses propres règles devant notre `robots.txt` : les moteurs
  de recherche passent, les robots d'entraînement d'IA sont refusés.

La recherche est celle de Nextra, dans le navigateur ; pas d'analytics. Le
thème est dans `docs/theme.config.tsx` et `docs/styles.css`.
