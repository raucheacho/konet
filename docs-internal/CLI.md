# Le CLI

`konet-cli/`, un binaire Go (Cobra) qui pilote **un** conteneur Docker local
nommé `konet-server`. Il ne déploie rien : le modèle est celui du CLI de
Supabase, `init` / `keys generate` / `start` / `studio` pour développer, et le
compose ou Coolify / Dokploy pour la production. Les commandes vues de
l'utilisateur : [`cli.mdx`](../docs/pages/cli.mdx).

## 1. Où vit quoi

```
konet-cli/
├── main.go                  var version, passée à cmd.SetVersion
├── cmd/                     une commande par fichier (root, init, keys, start, stop,
│                            status, logs, studio, channels, presence, publish, upgrade)
├── internal/
│   ├── config/config.go     konet.config.toml : lecture, écriture, valeurs par défaut, ServerEnv
│   ├── docker/docker.go     le client Docker : trouver le démon, lancer, arrêter, journaux
│   └── api/client.go        l'API HTTP du serveur, avec la service key
├── .goreleaser.yaml         la publication
├── README.md, LICENSE       copies de celles de la racine (voir INFRASTRUCTURE.md)
```

## 2. `konet.config.toml`

Écrit dans le dossier courant par `konet init`, relu par toutes les commandes
sauf `upgrade`, `stop` et `logs`. Ses sections et les variables qu'elles
deviennent : [`server/configuration.mdx`](../docs/pages/server/configuration.mdx#konetconfigtoml-cli-local-dev).

- `init` tire un `jwt_secret` et un `secret_key_base` aléatoires (64 caractères
  hex, `crypto/rand` ; un échec du générateur fait paniquer plutôt que produire
  un secret prévisible) et laisse les clés vides. Ne fait rien si le fichier
  existe.
- `keys generate` signe les deux clés avec un HS256 écrit à la main
  (`signJWT` dans `cmd/keys.go`). Il doit rester compatible octet pour octet
  avec Joken : `cmd/keys_test.go` fixe le format, indépendamment.
- `start` complète un `secret_key_base` vide (fichier antérieur) et le
  sauvegarde, pour qu'il ne change pas à chaque démarrage.
- `[server].mode` n'accepte que `docker` : le champ reste parce que d'anciens
  fichiers le portent ; `native` n'a jamais existé et `start` le refuse en
  renvoyant vers `mix phx.server`.

**`ServerEnv()`** traduit le fichier en variables : les valeurs entières à 0
sont omises (le serveur garde sa valeur par défaut), sauf
`KONET_HISTORY_LIMIT`, toujours passée. Deux exceptions de type :
`multiplex_max_members` et `log_broadcasts` sont des pointeurs, parce que 0 et
`false` y ont un sens pour le serveur ; absents, rien n'est passé.

Toutes les variables du serveur ont une clé. `TestServerEnvCoversEveryServerVariable`
lit `konet-server/config/runtime.exs` et échoue dès qu'une variable du serveur
n'est pas passée : le CLI avait déjà pris deux fois du retard sur le serveur.

**`data_volume`** monte un volume Docker nommé sur `/data` et passe
`KONET_SECRET_FILE=/data/jwt_secret`. Une rotation faite dans le Studio local
survit alors au redémarrage, et **gagne** sur `jwt_secret` : il faut recopier
les nouvelles clés dans `[auth]`, sinon `channels`, `presence` et `publish`
sont refusés. Sans `data_volume` (défaut), le fichier reste la seule source du
secret.

Le fichier contient le secret en clair : `init` le rappelle.

## 3. Le chemin Docker : `internal/docker`

**Trouver le démon.** `dockerclient.FromEnv` lit `DOCKER_HOST` et sinon suppose
`/var/run/docker.sock` ; il ne lit **pas** les contextes du CLI Docker. Sur un
Docker Desktop macOS standard ce socket n'existe pas, et toutes les commandes
répondaient « Is the docker daemon running? » alors qu'il tournait. `New()`
respecte `DOCKER_HOST` s'il est défini, sinon essaie dans l'ordre :
`~/.docker/run/docker.sock` (Docker Desktop), `~/.colima/default/docker.sock`,
`$XDG_RUNTIME_DIR/docker.sock` (rootless), `/var/run/docker.sock`, avec un ping
chacun. L'erreur liste ce qui a été essayé. Garde-fou :
`internal/docker/docker_test.go`.

**Lancer.** `Start` supprime d'abord un conteneur `konet-server` arrêté mais
présent (sinon `ContainerCreate` échoue sur un conflit de nom qui ne parle pas
de `docker rm`), puis crée le conteneur : port `0.0.0.0:<port>` vers le même
port dans le conteneur, `RestartPolicy: unless-stopped`, l'environnement de
`ServerEnv()`. `find` compare le nom exact (le filtre Docker matche une
sous-chaîne).

**Attendre.** `start` interroge `/api/health` toutes les 250 ms pendant 60 s
au plus, au lieu de l'ancienne attente fixe de 20 s.

**Arrêter.** `Stop` arrête (15 s de grâce) puis supprime le conteneur.

**Journaux.** `Logs` démultiplexe le flux Docker avec `stdcopy.StdCopy` (sans
quoi les en-têtes de 8 octets s'affichaient), lié au contexte de la commande
pour qu'un Ctrl+C termine proprement `--follow`.

## 4. Le chemin HTTP : `internal/api`

`api.New(cfg.ServerBaseURL(), cfg.Auth.ServiceKey)`, délai de 10 s.
`ServerBaseURL()` est toujours `http://<host>:<port>`. Le nom de salle est
échappé (`url.PathEscape`) dans `/api/presence/%s`.

| Commande | Route |
|---|---|
| `status` | `GET /api/health`, puis `GET /api/metrics` |
| `channels list` | `GET /api/channels` |
| `presence <salle>` | `GET /api/presence/<salle>` |
| `publish <salle> <json>` | `POST /api/broadcast` ; le JSON doit être un objet |

**Piège.** Comme l'URL est toujours en `http`, ces commandes ne savent pas
parler à un serveur distant derrière TLS : elles sont faites pour le conteneur
local.

## 5. La version et `upgrade`

GoReleaser passe `-X main.version=<tag>` ; le linker ne peut régler qu'une
variable du paquet `main`, d'où `var version` dans `main.go`, transmise à
`cmd.SetVersion`. Un build local répond `dev`.

`upgrade` classe d'abord l'installation, d'après le chemin du binaire **après**
résolution des liens symboliques (Homebrew lie le binaire du Caskroom dans son
`bin`, où le chemin ne révèle rien) :

| Installation | Reconnue par | Ce que fait `upgrade` |
|---|---|---|
| Homebrew | `Caskroom`, `Cellar`, `linuxbrew` dans le chemin | affiche `brew upgrade --cask konet`, rien d'autre |
| Scoop | `scoop/apps` | affiche `scoop update konet` |
| Windows hors Scoop | le système | affiche l'URL de la release |
| Script ou archive | le reste | compare au dernier tag GitHub et relance `install.sh`, puis `docker pull` de l'image `latest` |

Le classement passe **avant** l'appel réseau : une API GitHub limitée ne
transforme pas le conseil en erreur. Un build `dev` ne se met jamais à jour
lui-même. `downloadScript` refuse une réponse non 2xx ou qui ne ressemble pas à
un script shell (avant, la page 404 de GitHub était passée à `sh`). Garde-fou :
`cmd/upgrade_test.go`.

`install.sh` refuse de tourner si Homebrew ou Scoop gère déjà `konet`, installe
par défaut dans `~/.local/bin` (`/usr/local/bin` est le préfixe de Homebrew sur
macOS Intel) et refuse une archive qu'il ne peut pas vérifier, sauf
`KONET_SKIP_CHECKSUM=1`.

## 6. Tests

`go vet ./... && go test ./...` dans `konet-cli/` : la configuration, le
signataire JWT, la détection d'installation, la découverte du démon, le client
HTTP. Pas de test de bout en bout contre un vrai Docker en CI : il se fait à la
main (`init`, `keys`, `start`, `publish`, `logs`, `stop`).
