# Releases iOS

Journal des builds poussés vers **TestFlight**. Chaque build a un
`CURRENT_PROJECT_VERSION` unique (jamais réutilisé pour une même version
marketing) et, une fois l'upload réussi, un tag git annoté
`testflight-<version>-<build>`.

La source de vérité reste **App Store Connect** (TestFlight) ; ce fichier
permet de relier un build à un état du code sans ouvrir Xcode.

| Date | Version | Build | Tag | Contenu | Statut |
|---|---|---|---|---|---|
| 2026-09-11 | 0.1 | 2 | — | Avant ce journal (poussé via Organizer) | Poussé |
| 2026-09-12 | 0.1 | 3 | — | Avant ce journal (poussé via Organizer, 2 uploads) | Poussé |
| 2026-10-18 | 0.1 | 4 | `testflight-0.1-4` | UPS/NUT, UniFi, contrôles santé, dashboards personnalisés | Prêt à pousser |

## Pour chaque push

1. Incrémenter `CURRENT_PROJECT_VERSION` dans `project.pbxproj` (jamais
   `MARKETING_VERSION` sans demande explicite).
2. Archiver, exporter, uploader (voir `ios/README.md`).
3. Conserver l'IPA : `ios/dist/MyBeautifulAdmin-<version>.<build>.ipa`
   (`dist/` est ignoré par git — artefact local, jamais versionné).
4. Après un upload réussi : tag annoté
   `git tag -a testflight-<version>-<build> -m "TestFlight <version> (<build>)"`
   puis `git push --tags`.
5. Ajouter la ligne au tableau ci-dessus.
