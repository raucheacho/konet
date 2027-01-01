# À vérifier

La seule liste des points que le code ne tranche pas, ou des défauts connus pas
encore corrigés : les autres documents renvoient ici. Un point réglé se retire,
et sa réponse va dans le document qui en parle (un bug corrigé avec son test
va dans [TESTING.md](TESTING.md#4-les-corrections-à-ne-pas-défaire)).

Relevé le 2026-12-09. Le même jour, les défauts relevés dans le code ont été
corrigés (présence JS, refus d'envoi et erreurs structurées dans tous les SDK,
export React Native, variables du CLI, IP derrière un proxy, Studio, `POST
/api/broadcast`, longpoll, `runtime.exs`, `.env.example`) : voir
[TESTING.md](TESTING.md#4-les-corrections-à-ne-pas-défaire).

## Défauts dans le code

1. **Télémétrie sans reporter** : `KonetWeb.Telemetry.metrics/0` déclare des
   métriques que personne ne collecte.
2. **Le CLI ne parle qu'en `http`** : `channels`, `presence`, `publish` et
   `status` visent `http://host:port` et ne savent pas joindre un serveur
   distant derrière TLS ([CLI.md](CLI.md#4-le-chemin-http--internalapi)).
3. **Fenêtres fixes du limiteur** : un client peut passer deux fois sa limite à
   cheval sur deux fenêtres ([SERVER.md](SERVER.md)).
4. **Refus de connexion muets** : un socket refusé reçoit un 403 au corps vide ;
   le client ne sait pas si c'est le jeton, l'origine ou le budget. C'est le
   comportement de Phoenix sans `error_handler`.

## Production et accès

1. **Le nombre de sauts en production** : Coolify ou Dokploy derrière un CDN
   demandent `KONET_TRUSTED_PROXY_HOPS=2`. À vérifier sur l'installation
   réelle (une connexion, puis l'IP vue dans les logs).
2. **Le binaire de 8,6 Mo** (`conformance/go/go`) retiré de l'historique : les
   branches et tags distants sont réécrits, mais GitHub garde les anciens
   commits joignables (anciens SHA, `refs/pull/*` des PR 6 et 7) tant que son
   support ne les a pas purgés. La demande a-t-elle été faite ?
3. **Qui a accès** aux jetons de publication (`HOMEBREW_TAP_TOKEN`, `SCOOP_BUCKET_TOKEN`), aux projets PyPI et npm (publication de confiance), au paquet GHCR,
   et avec quelle authentification.
4. **Signature des releases** : provenance seulement ; ni `install.sh` ni
   `konet upgrade` ne la vérifient, rien n'est signé avec cosign. Suffisant ?

## Non couvert par les tests

1. React Native dans la conformance (demande un runtime RN).
2. Les webhooks et l'API HTTP de bout en bout, hors tests du serveur.
3. Le CLI contre un vrai démon Docker en CI.
4. La charge, en CI : `loadtest/` se lance à la main. Et sur un VPS, le générateur
   partageait les deux cœurs du serveur : rien n'a encore été mesuré avec le
   générateur sur une machine voisine.
