# Décisions techniques

Les décisions d'architecture **telles qu'elles se lisent dans le code**. Pour
chacune :

- **Constat** : ce qui est fait, et où.
- **Raison** : **[Documentée]** quand un commentaire du code ou un document
  l'explique, **[Déduite]** sinon. Une raison déduite est une hypothèse : à
  l'auteur de la confirmer.
- **Limites**, et **quand y revenir**.

Ce ne sont pas des recommandations de changement. Ce qui demande une décision
est marqué **À décider** et repris dans [A-VERIFIER.md](A-VERIFIER.md).

## 1. Tableau de synthèse

| N° | Décision | Statut |
|---|---|---|
| 1 | Phoenix / Elixir pour le serveur | Solide |
| 2 | Pas de base : tout l'état en mémoire | Solide (choix de produit) |
| 3 | Un seul nœud | Solide, limite connue |
| 4 | Les tables ETS possédées par un processus qui ne fait rien | Solide |
| 5 | Un seul secret pour tous les jetons, `exp` facultatif | Solide, révocation grossière |
| 6 | Rooms ouvertes par défaut, restreintes par claim | Solide |
| 7 | Pas d'accusé pour un broadcast accepté | Solide |
| 8 | Le binaire : floor ou multiplex, mode porté par le topic | Solide |
| 9 | Webhooks au moins une fois, sans ordre, sans file | Solide, à surveiller |
| 10 | Protocole réimplémenté dans chaque SDK | Solide grâce à la conformance |
| 11 | React Native comme sous-classe du cœur JS, en peer dependency | Solide |
| 12 | Une seule version pour tout, publiée par un tag | Solide |
| 13 | Go pour le CLI, Docker comme seul mode | Solide |
| 14 | Le Studio en LiveView, dans le serveur | Solide |
| 15 | Configuration lue à l'exécution, un bloc commun | Solide |
| 16 | Erreurs structurées et en anglais dans tous les SDK | Solide (décidé le 2026-12-09) |
| 17 | Le CLI couvre toutes les variables du serveur, garanti par un test | Solide (décidé le 2026-12-09) |
| 18 | L'IP du client lue par la droite de `X-Forwarded-For` | Solide (décidé le 2026-12-09) |
| 19 | Pas de budget pour le broadcast HTTP | Solide |
| 20 | Reprise après coupure : position dans `ref`, reprise demandée par le client | Solide (décidé le 2027-01-01) |

## 2. Les décisions

### 1. Phoenix / Elixir pour le serveur

- **Constat** : `konet-server`, Phoenix 1.7, Bandit, LiveView.
- **Raison** [Documentée, ancienne doc interne] : des dizaines de milliers de
  sockets surtout silencieux sur un petit VPS. Un processus BEAM d'environ 2 Ko
  par connexion, l'isolation (une trame invalide ne tue que son canal), et
  Channels + Presence + PubSub qui fournissent l'essentiel. Le *fastlane*
  binaire encode une trame une fois pour tous les abonnés, ce qui rend la voix
  en push-to-talk viable.
- **Limites** : un écosystème moins répandu que Node ou Go pour d'éventuels
  contributeurs ; deux versions (Elixir, OTP) à tenir à la main.
- **Quand y revenir** : jamais pour la performance ; seulement si personne ne
  peut plus maintenir de l'Elixir.

### 2. Pas de base : tout l'état en mémoire

- **Constat** : aucune dépendance Ecto ; présence, salles, floors, historique,
  logs dans ETS ou dans l'état des processus.
- **Raison** [Documentée, `history.ex`] : Konet ne doit pas « grossir d'une
  base ». L'historique est un tampon de rejeu, pas un stockage.
- **Limites** : un redémarrage efface tout ; un déploiement coupe toutes les
  connexions (les SDK reconnectent).
- **Quand y revenir** : si un client a besoin d'un historique durable. La
  réponse attendue est alors son propre backend (webhooks, `POST /api/broadcast`),
  pas une base dans Konet.

### 3. Un seul nœud

- **Constat** : pas de `libcluster`, PubSub local, ETS non répliqué.
- **Raison** [Documentée, ancienne doc interne] : éviter de construire à moitié
  une distribution. Passer à plusieurs nœuds demande un PubSub distribué et de
  refaire l'arbitrage du floor, aujourd'hui fondé sur « la table ETS est la seule
  autorité ».
- **Limites** : la montée en charge est verticale ; deux instances donneraient
  le même floor à deux personnes.
- **Mesuré** (2027-01-01, `loadtest/`) : 100 000 messages livrés par seconde à 2 000
  clients, p99 de 11 ms, sur un portable partagé avec le générateur ; environ 60 Ko
  par connexion ([Capacity](../docs/pages/server/capacity.mdx)). Le nœud unique
  n'est donc pas le premier mur : décidé de ne pas faire de cluster pour l'instant.
- **Quand y revenir** : quand un VPS plus gros ne suffit plus, ou quand une
  coupure pendant un déploiement devient inacceptable.

### 4. Les tables ETS possédées par un processus qui ne fait rien

- **Constat** : `Konet.Tables`, démarré en premier, crée toutes les tables
  `:public` et n'a aucun callback qui puisse échouer.
- **Raison** [Documentée, `tables.ex`] : une table meurt avec son propriétaire ;
  un crash de travailleur effaçait les floors et la liste des salles.
- **Limites** : les tables sont `:public`, n'importe quel processus peut y
  écrire. Les moniteurs restent dans les processus et se reconstruisent.
- **Quand y revenir** : non.

### 5. Un seul secret, `exp` facultatif

- **Constat** : HS256 avec un secret partagé ; `exp` vérifié seulement s'il est
  là ; aucune liste de clés.
- **Raison** [Documentée, `auth.ex`] : les clés déjà distribuées n'ont pas
  d'`exp`, le rendre obligatoire les invaliderait toutes. Un secret partagé
  permet au backend de l'utilisateur de signer ses propres jetons.
- **Limites** : révoquer une clé, c'est tout révoquer ; quiconque a le secret
  fabrique une clé service.
- **Alternatives** : une paire de clés (RS256 / EdDSA) où le backend signe et
  Konet ne fait que vérifier ; une liste de révocation.
- **Quand y revenir** : dès qu'il faut couper un seul client sans couper les
  autres.

### 6. Salles ouvertes par défaut, restreintes par claim

- **Constat** : sans claim `channels`, tout jeton rejoint tout ; avec, une liste
  et un joker final.
- **Raison** [Documentée, `room_channel.ex`] : garder le comportement d'origine
  pour les clés partagées, tout en permettant des salles privées par jeton émis
  par le backend.
- **Le droit de diffuser** [Décision du 2027-01-01] : un second claim facultatif,
  `publish`, mêmes motifs. Absent, rien ne change ; mal formé, il ferme le droit.
  Konet ne connaît toujours pas de rôle : le backend décide, le jeton porte le
  droit. `can_publish` absent de la réponse veut dire « inconnu » dans les SDK,
  pour ne pas bloquer une interface devant un ancien serveur.
- **Limites** : le droit vaut pour la salle entière et pour la durée de la
  connexion ; l'anon key, sans claim, y échappe ([SECURITY.md](SECURITY.md)) ;
  les auditeurs comptent dans `KONET_MULTIPLEX_MAX_MEMBERS`.
- **Quand y revenir** : si un direct vocal demande plus d'auditeurs que le
  plafond, ne compter que les émetteurs.

### 7. Pas d'accusé pour un broadcast accepté

- **Constat** : `{:noreply, socket}` sur un broadcast accepté ; seul un refus
  répond.
- **Raison** [Déduite] : une réponse par message doublerait le trafic montant
  pour un événement éphémère.
- **Limites** : un client ne sait jamais qu'un message est passé ; Go et Python
  ne remontent même pas les refus.
- **Quand y revenir** : si un client a besoin d'un accusé, l'ajouter à la
  demande (un champ dans la charge), sans changer le cas par défaut.

### 8. Le binaire : floor ou multiplex, mode porté par le topic

- **Constat** : `exclusive` (un émetteur, arbitré par `Konet.Floor`) ou
  `multiplex` (tous, avec préfixe d'émetteur et plafond de membres) ; le premier
  arrivé fixe le mode.
- **Raison** [Documentée, `binary_mode.ex`, `floor.ex`] : un client push-to-talk
  compte sur le refus d'un second émetteur, un client d'appel sur l'absence de
  refus ; les deux ne peuvent pas partager un topic. Le floor vit dans le canal
  parce que c'est le seul endroit qui décide sans aller-retour de plus.
- **Limites** : pas de mixage ni de SFU ; *n × (n − 1)* flux en multiplex ;
  Konet ne sait rien du codec.
- **Quand y revenir** : pour des appels à beaucoup de participants (au-delà du
  plafond de 16), un vrai SFU sera nécessaire.

### 9. Webhooks au moins une fois, sans ordre, sans file

- **Constat** : une tâche par tentative, pool plafonné, reprises programmées par
  `send_after`, rien sur disque.
- **Raison** [Documentée, `webhooks.ex`] : un récepteur lent ne doit jamais
  bloquer les canaux, et un récepteur en panne ne doit pas occuper le pool.
- **Limites** : ordre non garanti, événements abandonnés au-delà du plafond,
  reprises perdues au redémarrage.
- **Quand y revenir** : si un client a besoin d'un journal fiable des
  événements. La réponse est une file durable, ce qui contredit la décision 2.

### 10. Protocole réimplémenté dans chaque SDK

- **Constat** : aucun SDK ne dépend de `phoenix.js` ni d'une lib commune ; chacun
  a son `binary.*`.
- **Raison** [Déduite] : des SDK sans dépendance lourde, idiomatiques, dans des
  langages où la lib Phoenix n'existe pas (Go, Python).
- **Limites** : quatre implémentations à tenir alignées ; elles divergent déjà
  sur les refus d'envoi et la présence.
- **Quand y revenir** : non ; la conformance est la réponse au risque.

### 11. React Native comme sous-classe du cœur JS

- **Constat** : `KonetNativeClient extends KonetClient`, cœur en peer
  dependency `>=0.6.0`.
- **Raison** [Documentée, `sdk/react-native/src/index.ts`] : une seule copie du
  protocole à l'exécution, les corrections du cœur sans republier RN, aucun
  module natif.
- **Limites** : une plage `>=` qui n'expire jamais ; `--legacy-peer-deps` en
  développement.

### 12. Une seule version pour tout

- **Constat** : un tag `vX.Y.Z` publie CLI, image et quatre SDK ; les versions
  du dépôt sont réécrites à la publication.
- **Raison** [Documentée, README de React Native] : installer les paquets à la
  même version garantit qu'ils s'accordent.
- **Limites** : une version de plus pour des paquets qui n'ont pas changé.

### 13. Go pour le CLI, Docker comme seul mode

- **Constat** : Cobra, client Docker officiel, GoReleaser, `mode = "docker"`
  seulement.
- **Raison** [Documentée, ancienne doc interne et `config.go`] : un binaire
  statique sans runtime ; le travail du CLI est de lancer l'image publiée ; pour
  le serveur sans Docker, `mix phx.server`.
- **Limites** : le CLI ne gère pas un serveur distant (URL en `http`).

### 14. Le Studio en LiveView, dans le serveur

- **Constat** : six LiveViews servies par le serveur, abonnées aux mêmes topics
  PubSub que le reste.
- **Raison** [Documentée, ancienne doc interne] : un tableau de bord temps réel
  sans front, sans build JS conséquent, sans API à maintenir.
- **Limites** : un seul mot de passe, sans comptes. Les essais sont limités par
  IP et la session est liée au mot de passe (voir [SECURITY.md](SECURITY.md#4-le-studio)).

### 15. Configuration lue à l'exécution, un bloc commun

- **Constat** : `runtime.exs` lit tout au démarrage. Un bloc commun à `:dev` et
  `:prod`, puis un bloc par environnement pour ce qui diffère (secret,
  origines, URL publique).
- **Raison** [Documentée, `runtime.exs`] : régler sans recompiler. Le bloc
  commun existe parce que l'ancienne version, deux blocs presque identiques,
  laissait une variable ajoutée à un seul bloc sans effet dans l'autre
  (`KONET_PORT` et `KONET_HOST` en dev).
- **Limites** : aucune connue.

### 16. Erreurs structurées et en anglais dans tous les SDK

- **Constat** : un refus de requête (floor) est un `KonetRequestError` en JS,
  React Native et Python, un `*RequestError` en Go, avec motif et détenteur ;
  un refus d'envoi est un événement `send_error` partout. Messages en anglais.
- **Raison** [Documentée, décision du 2026-12-09] : les SDK sont en anglais, et
  un code qui comparait un message français dépendait d'un texte. En Python,
  `KonetRequestError` hérite de `RuntimeError` pour ne pas casser le code
  existant ; en Go, le message garde le motif (`floor_held`) qu'un code pouvait
  chercher.
- **Limites** : un message qui a changé de langue casse une comparaison de
  chaîne écrite contre l'ancien ; le motif, lui, n'a pas bougé.

### 17. Le CLI couvre toutes les variables du serveur

- **Constat** : chaque variable lue par `runtime.exs` a une clé dans
  `konet.config.toml` ; `TestServerEnvCoversEveryServerVariable` lit
  `runtime.exs` et échoue sinon.
- **Raison** [Documentée, décision du 2026-12-09] : le CLI avait pris du retard
  deux fois, et une configuration de production ne se reproduisait pas en local.
- **Limites** : `KONET_SECRET_FILE` passe par `data_volume`, qui fait gagner le
  secret tourné sur celui du fichier : il faut recopier les clés.

### 18. L'IP du client lue par la droite de `X-Forwarded-For`

- **Constat** : `KonetWeb.ClientIP` prend l'entrée située
  `KONET_TRUSTED_PROXY_HOPS` (1) places avant la fin.
- **Raison** [Documentée, `client_ip.ex`] : l'entrée la plus à gauche est celle
  qu'écrit le client quand le proxy ajoute à l'en-tête ; les dernières sont
  celles des proxys de confiance. Lire par la droite est sûr que le proxy
  remplace l'en-tête ou y ajoute.
- **Limites** : le nombre de sauts doit correspondre au déploiement.
- **Alternatives** : une liste de proxys de confiance par adresse, comme
  `trustedIPs` de Traefik ; plus précis, plus à configurer.

### 19. Pas de budget pour le broadcast HTTP

- **Constat** : `POST /api/broadcast` ne passe par aucun `RateLimiter`.
- **Raison** [Documentée, `admin_controller.ex`] : seule la clé service y mène,
  et elle permet déjà tout le reste ; limiter un backend de confiance perdrait
  ses messages sans bruit.
- **Quand y revenir** : si des clés service sont un jour données à des tiers.

### 20. Reprise après coupure : position dans `ref`, demandée par le client

- **Constat** : le serveur numérote les messages gardés ; la position voyage dans le
  champ `ref` de la trame, nul jusque-là sur un broadcast ; le client la renvoie au
  join.
- **Raison** : seul le client sait ce qu'il a reçu, un serveur croit livrées les
  trames parties dans une connexion morte. La position n'est pas dans la charge, qui
  reste exactement celle de l'émetteur, et un ancien SDK ignore `ref` : rien ne casse.
  Les messages manqués arrivent par `konet:history` et non comme des événements
  ordinaires : une application qui l'écoutait déjà en profite sans changer, et
  `recovered` lui dit s'il faut ajouter ou remplacer.
- **Limites** : ne dépasse pas le tampon ni un redémarrage ; actif seulement avec
  `KONET_HISTORY_LIMIT`. Les trames binaires ne sont pas reprises.
- **Alternatives** : Centrifugo rejoue les messages manqués comme du direct.
