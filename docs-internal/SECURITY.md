# Sécurité

Les secrets, qui a droit à quoi, et les risques connus. Les réglages vus de
l'opérateur sont sur le site
([`server/configuration.mdx`](../docs/pages/server/configuration.mdx),
[`reference/authentication.mdx`](../docs/pages/reference/authentication.mdx)).

## 1. Les secrets

| Secret | Sert à | Si on le perd | Si on le divulgue |
|---|---|---|---|
| `KONET_JWT_SECRET` (ou le fichier `KONET_SECRET_FILE`) | Signer et vérifier **tous** les jetons | Plus aucun jeton existant n'est valide | N'importe qui fabrique une clé service : API HTTP complète, toutes les salles |
| Service key | L'API HTTP (`/api/*`, `/metrics`) | Re-signer avec le secret | Lire la présence de toutes les salles, diffuser partout, lire les métriques |
| Anon key | Se connecter, rejoindre les salles sans restriction | Re-signer | Rien de plus : elle est faite pour être publique |
| `KONET_STUDIO_PASSWORD` | Le Studio | Le changer et redémarrer : les sessions ouvertes tombent | Le Studio entier, dont la rotation du secret |
| `SECRET_KEY_BASE` | Signer le cookie de session du Studio | Les sessions du Studio tombent | Forger une session de Studio connectée |
| `KONET_WEBHOOK_SECRET` | Signer les webhooks | — | Forger des webhooks vers le backend |

Les clés anon et service sont **dérivées** du secret, pas tirées au hasard :
ce sont des JWT `{"role": "anon"}` et `{"role": "service"}` signés. Il n'existe
aucune liste de clés côté serveur ; `KONET_ANON_KEY` et `KONET_SERVICE_KEY` ne
servent qu'à l'affichage dans le Studio.

## 2. Qui a droit à quoi

| Accès | Contrôle | Code |
|---|---|---|
| Ouvrir un socket | signature valide, `exp` s'il existe, budget de l'IP, origine | `KonetWeb.UserSocket.connect/3`, `check_origin` |
| Rejoindre une salle | claim `channels` s'il existe, sinon tout | `RoomChannel.authorized?/2` |
| Diffuser dans une salle | être membre ; claim `publish` s'il existe ; budget du socket | `RoomChannel.can_publish?/2` |
| Émettre du binaire | claim `publish` s'il existe ; le floor (exclusif) ou être membre (multiplex) ; budget | `may_send_binary?/1` |
| API HTTP | jeton `role: "service"` | `AdminController.require_service_key/1` |
| Studio | mot de passe, s'il est défini | plug `:require_studio_auth`, hook `KonetWeb.Studio.Auth` |

Conséquences à connaître :

- **`channels` borne le join, `publish` l'émission.** Sans claim `publish`, un
  membre diffuse partout où il entre.
- **L'anon key contourne `publish`.** Elle n'a aucun claim : qui la détient entre
  dans la même salle et y diffuse. Une salle en lecture seule n'existe donc que
  si chaque client, auditeurs compris, reçoit un jeton émis par le backend.
- **Un auditeur fixe le mode binaire comme un autre.** Premier dans la salle, il
  peut imposer `exclusive` et faire refuser des émetteurs en `multiplex`
  (`binary_mode_mismatch`), et il compte dans le plafond multiplex.
- **Un serveur d'avant la 0.8.0 ignore `publish`** et laisse diffuser : le mettre
  à jour avant d'émettre ces jetons.
- **L'identité est le `sub`.** Les clés partagées n'en ont pas : chaque
  connexion reçoit un `anon_<hex>` aléatoire. Seul un jeton émis par le backend
  donne une identité stable. Deux connexions du même `sub` partagent présence et
  floor.
- **`role` n'est contrôlé que pour l'API HTTP.** Un client avec la clé service
  se connecte comme les autres.

## 3. Révocation et expiration

Un seul secret pour tous les jetons, donc une seule révocation : la rotation,
qui coupe tout le monde, backend compris s'il signe ses propres jetons. Les
clés de `konet keys generate` et de la rotation n'ont pas d'`exp` et ne
périment jamais. Un backend qui émet des jetons par utilisateur doit poser
`exp` lui-même. Rendre `exp` obligatoire invaliderait toutes les clés déjà
distribuées : c'est pour ça qu'il est facultatif
([TECHNICAL_DECISIONS.md](TECHNICAL_DECISIONS.md)).

**La rotation depuis le Studio.** Nouveau secret, deux clés re-signées, effet
immédiat. Avec `KONET_SECRET_FILE`, le secret est écrit (mode 0600) et relu au
démarrage, **avant** `KONET_JWT_SECRET`. Sans, il est perdu au redémarrage et le
serveur revient à l'ancien. Le Studio affiche lequel des trois cas s'est
produit. Pour revenir à la variable d'environnement, supprimer le fichier.

## 4. Le Studio

- Sans mot de passe, il est ouvert à quiconque joint le serveur : salles,
  présence, logs, broadcast. Le compose l'exige ; le serveur avertit au
  démarrage s'il sert sans ; la page Keys masque alors la clé service, cache le
  secret et ignore la rotation **côté serveur**.
- Le mot de passe se compare en temps constant. La session est un cookie signé
  (`_konet_key`, `SameSite=Lax`), protégé contre le CSRF par le pipeline
  `:browser`.
- **Essais limités** sur `/studio/login` : 10 par minute et par IP
  (`KONET_LOGIN_RATE_LIMIT`), comptés avant la vérification, 429 au-delà.
- **La session est liée au mot de passe.** Elle garde un HMAC du mot de passe
  (clé `SECRET_KEY_BASE`), comparé à chaque requête : changer
  `KONET_STUDIO_PASSWORD` et redémarrer déconnecte toutes les sessions.
  Changer `SECRET_KEY_BASE` le fait aussi.

## 5. Le réseau

- **Origines.** `KONET_ALLOWED_ORIGINS` borne les WebSocket et le CORS de l'API
  HTTP. Il ne protège que contre une page web d'un autre site : un client sans
  en-tête `Origin` (serveur, appli mobile) passe toujours.
- **L'IP derrière un proxy.** `KONET_TRUST_PROXY_HEADERS=true` lit
  `X-Forwarded-For` par la droite : l'entrée `KONET_TRUSTED_PROXY_HOPS` (1)
  places avant la fin, celle que le proxy de confiance a écrite. Ce qu'un
  client met devant est ignoré, que le proxy remplace l'en-tête ou y ajoute.
  Le seul réglage qui reste à juste titre est le nombre de sauts : trop bas
  derrière un CDN, tous les clients partagent l'IP du CDN ; trop haut, le
  client choisit de nouveau. Et jamais `true` sans proxy devant.
- **TLS.** Le serveur parle HTTP ; TLS est l'affaire du proxy. Le port 4000 ne
  doit pas rester ouvert à côté.
- **Sorties.** La seule connexion sortante est celle des webhooks, en HTTPS
  vérifié. Le Studio ne charge rien de l'extérieur.

## 6. Abus et limites

| Abus | Protection | Limite |
|---|---|---|
| Ouvrir des connexions en masse | 200 par minute et par IP | inutile derrière un proxy sans `KONET_TRUST_PROXY_HEADERS` |
| Deviner le mot de passe du Studio | 10 essais par minute et par IP | un attaquant aux nombreuses IP ; choisir un mot de passe long |
| Inonder une salle de broadcasts | 60 par seconde par socket | un client ouvre plusieurs sockets |
| Inonder de trames binaires | 120 par seconde par socket ; floor en exclusif | — |
| Grossir un topic multiplex | `KONET_MULTIPLEX_MAX_MEMBERS` (16) | ne compte pas les topics : beaucoup de petits topics passent |
| Mémoire de l'historique | N entrées par salle, TTL de 15 min | N × `KONET_MAX_MESSAGE_BYTES` par salle, et le nombre de salles n'est pas borné |
| Floor gardé indéfiniment | balayage après 30 s | — |
| Webhooks en rafale | 50 livraisons en vol, le reste abandonné | des événements se perdent |

Un message fait au plus `KONET_MAX_MESSAGE_BYTES` (256 Ko) : refusé au-delà,
connexion fermée au-delà de quatre fois ([SERVER.md](SERVER.md#la-taille-dun-message)).

**Le jeton n'est pas écrit dans les journaux.** Phoenix journalise les paramètres de
connexion du socket, et le jeton en est un : `filter_parameters` le masque dans
`config.exs`. Jusqu'à la 0.7.1 il y était en clair. Un proxy inverse qui journalise
les URL l'écrit toujours, puisqu'il voyage dans la query string.

## 7. La chaîne de publication

- Les archives du CLI portent une attestation de provenance
  (`actions/attest-build-provenance`). Ni `install.sh` ni `konet upgrade` ne la
  vérifient (il faudrait `gh`) ; rien n'est signé avec cosign.
- `install.sh` refuse une archive qu'il ne peut pas vérifier par somme de
  contrôle, sauf `KONET_SKIP_CHECKSUM=1`.
- PyPI par publication de confiance (OIDC), npm et les dépôts Homebrew / Scoop
  par jetons stockés dans les secrets GitHub.

## 8. Gestes en cas de fuite

| Fuite | Geste |
|---|---|
| Secret JWT ou clé service | Rotation dans le Studio (avec `KONET_SECRET_FILE` sur un volume), ou nouveau `KONET_JWT_SECRET` et redémarrage après suppression du fichier de secret. Puis redistribuer la clé anon et mettre le nouveau secret partout où un backend signe des jetons |
| Mot de passe du Studio | Le changer et redémarrer : les sessions ouvertes sont déconnectées |
| Secret de webhook | Le changer des deux côtés (serveur et récepteur) en même temps |
| `konet.config.toml` commité | Considérer son `jwt_secret` comme public : ce n'est qu'un secret local, mais s'il a servi ailleurs, appliquer la première ligne |
