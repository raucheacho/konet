# La documentation interne de Konet

Pour qui travaille **sur** Konet. Chaque information n'est écrite qu'à un
endroit ; les autres y renvoient. Commencer ici.

Le site public (https://raucheacho.github.io/konet/, sources dans
[`../docs/pages/`](../docs/pages/)) s'adresse à qui **utilise** Konet, en
anglais. Le contrat vu des clients (événements, erreurs, variables, webhooks,
API HTTP) y est écrit, et seulement là : les documents ci-dessous y renvoient
au lieu de le recopier.

## Selon ce qu'on veut faire

| Je veux… | Lire |
|---|---|
| Installer ma machine, lancer en local, ajouter une fonction, publier une version | [GUIDE-DEVELOPPEUR.md](GUIDE-DEVELOPPEUR.md) |
| Réparer quelque chose qui casse | [RUNBOOKS.md](RUNBOOKS.md) |
| Avoir la vue d'ensemble : les pièces, qui parle à qui, l'arbre de supervision | [ARCHITECTURE.md](ARCHITECTURE.md) |
| Comprendre le code du serveur (socket, canal, floor, historique, webhooks, Studio, métriques) | [SERVER.md](SERVER.md) |
| Comprendre le CLI et sa façon de piloter Docker | [CLI.md](CLI.md) |
| Comprendre un SDK, ou ce que les quatre doivent respecter | [SDK.md](SDK.md) |
| L'image, le compose, la CI, les publications, le site | [INFRASTRUCTURE.md](INFRASTRUCTURE.md) |
| Les clés, les secrets, les droits, les risques | [SECURITY.md](SECURITY.md) |
| Les tests, la conformance, les corrections à ne pas défaire | [TESTING.md](TESTING.md) |
| Pourquoi le code est fait ainsi | [TECHNICAL_DECISIONS.md](TECHNICAL_DECISIONS.md) |
| Un mot que je ne connais pas | [GLOSSAIRE.md](GLOSSAIRE.md) |
| Ce que personne n'a encore tranché ou corrigé | [A-VERIFIER.md](A-VERIFIER.md) |

Vu des clients, sur le site public :

| Sujet | Page |
|---|---|
| Variables d'environnement, `konet.config.toml`, webhooks | [`server/configuration.mdx`](../docs/pages/server/configuration.mdx) |
| Déploiement, proxy inverse | [`server/deployment.mdx`](../docs/pages/server/deployment.mdx) |
| Protocole WebSocket, erreurs, API HTTP | [`reference.mdx`](../docs/pages/reference.mdx) |
| Jetons et claims | [`reference/authentication.mdx`](../docs/pages/reference/authentication.mdx) |
| Trames binaires, floor, format sur le fil | [`reference/binary.mdx`](../docs/pages/reference/binary.mdx) |
| Commandes du CLI | [`cli.mdx`](../docs/pages/cli.mdx) |

À côté de ce dossier : [`../conformance/README.md`](../conformance/README.md)
décrit le scénario joué par chaque SDK contre un vrai serveur.

## Conventions

- **Piège.** signale un code qui marche mais repose sur un invariant implicite,
  ou un contournement déjà en place. Les pièges ouverts sont aussi listés dans
  [A-VERIFIER.md](A-VERIFIER.md).
- Les chemins sont relatifs à la racine du dépôt : `konet-server/lib/…`.
- Pas d'emoji, ni ici ni sur le site public.

## Entretenir

Un changement de code met à jour, **dans le même commit**, le seul document qui
en parle, et la page publique quand le comportement vu des clients change. La
table de [GUIDE-DEVELOPPEUR.md](GUIDE-DEVELOPPEUR.md#3-ajouter-une-fonction-de-bout-en-bout)
dit quelle page suit quel code.

Le site public est republié à chaque push sur `main` qui touche `docs/` : une
correction de la doc n'est en ligne qu'une fois fusionnée dans `main`. La CI
refuse un site qui ne se construit pas, ou qui contient un emoji.

Une information qui semble manquer : chercher d'abord où elle devrait vivre dans
les tables ci-dessus, plutôt que d'en écrire une copie.
