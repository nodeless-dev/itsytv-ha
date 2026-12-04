# Apple TV (ItsyTV) pour Home Assistant

Préversion pour Home Assistant 2026.12 ou ultérieur.

Cette intégration utilise le moteur Swift d’ItsyTV sur Home Assistant 2026.12. Le paquet embarque les exécutables Linux statiques ARM64 et x86-64. Il s’appuie sur la découverte réseau de Home Assistant.

Companion pilote l’Apple TV. AirPlay transporte les informations de lecture et les commandes MediaRemote, dont la progression. Les cartes natives et Mushroom utilisent les entités `media_player` et `remote` existantes. L’envoi de fichiers, de sons ou de vidéos depuis Home Assistant est hors périmètre. Cette V1 ne reprend pas les réglages de lecture aléatoire et de répétition.

## Installer via le Marketplace

1. Dans **Paramètres → Marketplace → Dépôts personnalisés**, ajouter `https://github.com/nodeless-dev/itsytv-ha` comme **Intégration**.
2. Sur la fiche du dépôt, activer **Préversion**. Si le contrôle est masqué, ouvrir **Paramètres → Appareils et services → Marketplace**, sélectionner le dépôt, activer l’entité **Préversion**, puis basculer son interrupteur.
3. Installer la version proposée et redémarrer Home Assistant. Conserver l’entrée Apple TV actuelle pour reprendre les appareils, les entités et les appairages compatibles.

Le Marketplace suit les releases de ce dépôt personnalisé et propose les nouvelles versions via son entité de mise à jour. Pour certaines instances, la connexion à GitHub est nécessaire. [Documentation du Marketplace](https://www.home-assistant.io/integrations/marketplace/)

## Installation manuelle de la préversion

1. Faire une sauvegarde de la configuration Home Assistant.
2. Dans le répertoire de configuration, créer `custom_components/apple_tv` et y extraire le **contenu** de `apple_tv.zip`. Conserver une copie à part si ce dossier existe déjà.
3. Redémarrer Home Assistant. Garder l’intégration Apple TV et ses appareils existants. L’extension reprend leur domaine, leurs identifiants et leurs appairages HAP permanents.
4. Vérifier la télécommande, le titre, la pochette et la progression sur les cartes existantes. Tester une mise en veille, un réveil depuis la télécommande physique et le retour après une coupure réseau.

Pour revenir à l’intégration officielle en gardant les entités, utiliser la sauvegarde prise avant l’installation Marketplace. Pour une installation manuelle, retirer uniquement le dossier `custom_components/apple_tv`, puis redémarrer Home Assistant.

Les appairages HAP permanents sont repris automatiquement. Si l’appairage AirPlay est ancien ou transitoire, la télécommande Companion fonctionne avec ses identifiants existants. Utiliser **Reconfigurer** sur l’intégration pour rétablir les métadonnées via un nouveau PIN AirPlay. L’entrée HA et les trois identifiants d’entité sont conservés. Une authentification Companion invalide exige de ressaisir le PIN via **Réauthentifier**.

Les Apple TV qui exposent seulement DMAP ou MRP direct, ainsi que les HomePod, sortent du périmètre de ce moteur. L’ajout d’une nouvelle Apple TV compatible demande les codes Companion et AirPlay.

## Développement

- `swift test` pour le moteur Swift.
- Avec Home Assistant 2026.12 installé dans un environnement Python de test, `ITSYTV_TEST_ENGINE=… python -m unittest discover -s Tests/Python` pour les échanges avec le moteur et la reprise des identifiants dans le registre HA.
- `scripts/build-linux-engine.sh <aarch64|x86_64> <dossier>` avec la chaîne Swift 6.4.3 et le SDK Linux statique correspondant. `ITSYTV_SWIFT` et `ITSYTV_SWIFT_SDKS` permettent de pointer vers une chaîne de compilation isolée.
- `scripts/package-marketplace.sh <dossier-des-binaires> <dossier-de-sortie>` crée l’archive à joindre à une version Marketplace.

Pour publier une mise à jour, faire correspondre le tag GitHub à `version` dans le manifeste, joindre `apple_tv.zip` à la release et conserver les releases précédentes. Utiliser le statut GitHub **Pre-release** pour les versions d’essai.

## Licence

Le moteur dérive d’[ItsyTV Core, commit 0a09f06](https://github.com/nickustinov/itsytv-core/tree/0a09f06f5bd52287ae415d7a210eea7e181bbf27), que Nick Ustinov déclare sous licence MIT. Le fichier [LICENSE](LICENSE) reprend le texte MIT et l’attribution publiés par le même auteur dans ItsyTV macOS. Le README d’origine et les notices des bibliothèques sont inclus. [Déclaration amont](https://github.com/nickustinov/itsytv-core#license) · [Fichier MIT d’ItsyTV macOS](https://github.com/nickustinov/itsytv-macos/blob/main/LICENSE)
