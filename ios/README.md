# MyBeautifulAdmin — iOS

Application SwiftUI de l'app (`MBA/`), construite avec `MyBeautifulAdmin.xcodeproj`.
Les groupes de fichiers sont synchronisés : un nouveau fichier Swift ajouté sous
`MBA/` est intégré automatiquement, sans toucher au `project.pbxproj`.

## Vérifier un build en local

```bash
bash ios/check.sh
```

Compilation complète pour le simulateur (iPhone 17e) — un simple `swiftc
-typecheck` ne suffit pas. Le script affiche `✅ build OK` ou les erreurs.

> **CoreSimulator périmé** — si `xcodebuild` répond « Unable to find a device
> matching the provided destination specifier » avec « CoreSimulator is out of
> date », le service simulateur est en retard sur Xcode : lancer
> `xcrun simctl list` le répare (« Install Succeeded »), sans redémarrage.

## Pousser dans TestFlight

### 1. Vérifications d'usage

- **Numéro de build** : incrémenter `CURRENT_PROJECT_VERSION` dans
  `project.pbxproj` à chaque envoi — un numéro jamais réutilisé pour une même
  version. `MARKETING_VERSION` ne bouge que sur demande explicite.
- **Signature** : le certificat « iPhone Distribution »
  (`certificates/ios_distribution.cer` + sa clé privée dans le trousseau) et le
  profil `certificates/MyBeautifulAdmin_TestFlight.mobileprovision` doivent être
  installés. Le dossier `certificates/` reste volontairement hors git.
- **App Store Connect** : l'application doit exister avec le même bundle id,
  `com.mybeautifuladmin.ios.app` (team `44K9348WTY`).

### 2. Archiver

Depuis la racine du projet :

```bash
xcodebuild -project ios/MyBeautifulAdmin.xcodeproj -scheme MyBeautifulAdmin \
  -destination 'generic/platform=iOS' -configuration Release \
  -archivePath build/MyBeautifulAdmin.xcarchive archive
```

### 3. Exporter l'IPA

```bash
xcodebuild -exportArchive -archivePath build/MyBeautifulAdmin.xcarchive \
  -exportPath build/export -exportOptionsPlist ios/exportOptions.plist
```

`ios/exportOptions.plist` fixe la méthode `app-store`, l'équipe `44K9348WTY`,
la signature automatique et l'upload des symboles de debug, et
`manageAppVersionAndBuildNumber = false` : l'export ne réécrit pas les numéros,
la build sort avec exactement le `CURRENT_PROJECT_VERSION` du `project.pbxproj`.

### 4. Pousser sur App Store Connect

Deux voies :

- **Xcode Organizer** (la plus fiable) : *Window → Organizer*, sélectionner
  l'archive → *Distribute App → TestFlight*.
- **CLI** : `xcrun altool --upload-app -f build/export/MyBeautifulAdmin.ipa
  -t ios --apiKey <KEY_ID> --apiIssuer <ISSUER_ID>` avec une clé API
  App Store Connect (ou l'app Transporter).

### 5. Après l'upload

Apple traite la construction (quelques minutes) ; elle apparaît dans
App Store Connect → TestFlight. Compléter le questionnaire de confidentialité
si demandé, puis assigner la construction aux testeurs.

### 5bis. Distribution aux testeurs

- **Builds Xcode Cloud** : à ajouter **manuellement** au groupe de test —
  limitation Apple documentée (« Xcode Cloud builds have to be manually
  added ») : *App Store Connect → TestFlight → Build Groups → Math →
  Builds → « + »*.
- **Uploads « façon Xcode »** (Organizer ou `xcodebuild` +
  `destination=upload`) : distribués **automatiquement** au groupe, grâce au
  réglage « Automatic for Xcode Builds » du groupe.

Sur l'iPhone, tirer l'écran TestFlight vers le bas après l'ajout pour voir la
build apparaître.

### 6. Suivi des versions et builds

- **Conserver l'IPA** : `ios/dist/MyBeautifulAdmin-<version>.<build>.ipa`
  (`dist/` est ignoré par git — artefact local, jamais versionné).
- **Tag git** après un upload réussi :
  `git tag -a testflight-<version>-<build> -m "TestFlight <version> (<build>)"`
  puis `git push --tags` — le tag relie le build à l'état exact du code.
- **Journal** : ajouter la ligne dans [RELEASES.md](RELEASES.md) (date,
  version, build, tag, contenu, statut).

La source de vérité reste App Store Connect → TestFlight, qui liste tous les
builds uploadés quelle que soit la voie (Organizer ou CLI).
