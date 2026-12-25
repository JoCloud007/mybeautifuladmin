# Releases iOS

Journal des builds poussés vers **TestFlight**. Chaque build a un
`CURRENT_PROJECT_VERSION` unique (jamais réutilisé pour une même version
marketing) et, une fois l'upload réussi, un tag git annoté
`testflight-<version>-<build>`.

La source de vérité reste **App Store Connect** (TestFlight) ; ce fichier
permet de relier un build à un état du code sans ouvrir Xcode.

**Numéros jamais réutilisés** : `CURRENT_PROJECT_VERSION` doit rester
**strictement supérieur à tout numéro consommé sur App Store Connect** pour la
version — y compris les builds du bot et les uploads échoués (un numéro uploadé
est consommé même si le traitement échoue). Le 2026-10-18 : 2 à 8 consommés et
la build Xcode Cloud en cours allait consommer 9 → pbxproj à 10. Avant toute
archive **manuelle** (les livraisons normales passent par le bot), vérifier le
numéro max affiché dans TestFlight et incrémenter au-delà.

**Xcode Cloud** : le workflow « TestFlight » (en place depuis le 2026-09-12,
App Store Connect) build et upload automatiquement à tout push sur `main`
touchant le dossier `ios` (trigger « Custom Conditions » : Any File from `ios`,
configuré le 2026-10-18), avec numérotation auto-incrémentée par le bot
(6, 7, 8…) — ces builds ne suivent pas le `project.pbxproj`. Le numéro réel est
celui affiché dans TestFlight. Un push sans changement iOS ne déclenche rien.
Les builds du bot doivent être **ajoutées manuellement au groupe Math** pour
atteindre les testeurs (limitation Apple : « Xcode Cloud builds have to be
manually added ») — les uploads « façon Xcode », eux, y sont distribués
automatiquement.

**Numérotation portée par le repo** : `manageAppVersionAndBuildNumber` est à
`false` dans `ios/exportOptions.plist`, donc la build sort avec exactement le
`CURRENT_PROJECT_VERSION` du `project.pbxproj`. Avant le 2026-10-18, la
distribution réécrivait les numéros tout seul — d'où l'ancienne « build 4 » de
TestFlight, dont l'archive poussée était 0.1(3).

| Date | Version | Build | Tag | Contenu | Statut |
|---|---|---|---|---|---|
| 2026-09-11 | 0.1 | 2 | — | Avant ce journal (poussé via Organizer) | Poussé |
| 2026-09-12 | 0.1 | 3 | — | Avant ce journal (poussé via Organizer) | Poussé |
| 2026-09-12 | 0.1 | 4 | — | Numéro réécrit à la distribution (manageAppVersionAndBuildNumber, alors actif) — l'archive poussée était 0.1(3) | Poussé |
| 2026-10-18 | 0.1 | 5 | `testflight-0.1-5` | UPS/NUT, UniFi, contrôles santé, dashboards personnalisés | Poussé (en traitement Apple) |
| 2026-10-18 | 0.1 | 8 | — | Xcode Cloud (workflow « TestFlight », commit `45ff9e9`) — mêmes features, sans les correctifs Prompt Agent ; numéros 6 et 7 consommés par le bot (vérifier « Build Uploads ») | Poussé (Ready to Test) |
| 2026-10-18 | 0.1 | 9 | `testflight-0.1-9` | Xcode Cloud (commit `1f8161e`) — features + correctifs Prompt Agent (icône, navigation) | Poussé (Ready to Test) — **à tester** |
| 2026-10-18 | 0.1 | 10 | — | Xcode Cloud (commit `73febdb`) — doc + politique de numéros, aucun changement fonctionnel vs 9 | Poussé (GROUPS vide — config non sauvegardée au lancement) |

## Relances

- 2026-12-25 — push `3c0afdf` (alignement fonctionnel iOS ↔ web + durcissement console VNC) : premier lancement Xcode Cloud resté en attente, accord Apple à signer ; build relancée par le push de ce fichier après signature de l'accord.

## Pour chaque push

1. Incrémenter `CURRENT_PROJECT_VERSION` dans `project.pbxproj` (jamais
   `MARKETING_VERSION` sans demande explicite) — c'est lui qui donne le
   numéro de la build.
2. Archiver, exporter, uploader (voir `ios/README.md`).
3. Conserver l'IPA : `ios/dist/MyBeautifulAdmin-<version>.<build>.ipa`
   (`dist/` est ignoré par git — artefact local, jamais versionné).
4. Après un upload réussi : tag annoté
   `git tag -a testflight-<version>-<build> -m "TestFlight <version> (<build>)"`
   puis `git push --tags`.
5. Ajouter la ligne au tableau ci-dessus.
