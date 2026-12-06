# ItsyTV pour Home Assistant

[English](../README.md) · [Versions](https://github.com/nodeless-dev/itsytv-ha/releases) · [Signaler un problème](https://github.com/nodeless-dev/itsytv-ha/issues)

ItsyTV est une intégration communautaire qui permet de commander une Apple TV ou un HomePod et d’afficher les informations de lecture sur le réseau local. Les entités Home Assistant sont compatibles avec les cartes natives et Mushroom.

## Compatibilité

- **Home Assistant** 2026.12 ou ultérieur sur Linux 64 bits (ARM64 ou x86-64). Le moteur Swift est fourni pour les deux architectures. Home Assistant doit pouvoir joindre et détecter les appareils sur le réseau local via mDNS.
- **Apple TV** utilise Companion pour la télécommande et la veille, et AirPlay 2 pour les informations de lecture. L’intégration expose un lecteur multimédia, une télécommande et un capteur de focus clavier. Les modèles qui exposent uniquement DMAP ou MRP direct sont hors périmètre.
- **HomePod** utilise AirPlay 2 et expose un lecteur multimédia pour les métadonnées et les commandes de lecture annoncées par l’enceinte. La compatibilité avec le matériel reste à valider.

Les métadonnées AirPlay dépendent de l’appareil source et de son application. ItsyTV affiche le titre, l’artiste, l’album et la pochette lorsqu’ils sont disponibles. La pochette peut être récupérée sur le serveur d’images d’Apple si l’appareil fournit une URL correspondante. Lorsqu’une Apple TV signale des HomePod groupés, leurs noms apparaissent dans l’attribut `audio_outputs`. Chaque HomePod conserve son propre état de lecture.

L’envoi de médias depuis Home Assistant, la lecture aléatoire et la répétition sont hors périmètre.

L’Apple TV fournit un capteur Activité et un attribut `activity` sur le lecteur multimédia pour les cartes et les automatisations. Les valeurs sont `idle` (aucune activité signalée), `home` (écran d’accueil signalé par tvOS), `app` (application multimédia signalée sans lecture) et `media` (lecture en cours ou en pause). L’attribut est absent lorsque l’activité est inconnue. Une app au premier plan qui ne publie pas d’informations multimédias peut apparaître comme inactive.

## Installation et mise à jour

ItsyTV remplace l’intégration Apple TV intégrée à Home Assistant. Effectuer une sauvegarde avant de basculer et conserver les entrées existantes pour préserver les identifiants d’entité et les appairages compatibles.

1. Dans **Paramètres → Marketplace**, ajouter `https://github.com/nodeless-dev/itsytv-ha` comme dépôt personnalisé de type **Intégration**. Le Marketplace peut demander de connecter un compte GitHub.
2. Installer **Apple TV (ItsyTV)**, puis redémarrer Home Assistant. Les mises à jour seront proposées sur la même fiche.
3. Pour ajouter un appareil, ouvrir **Paramètres → Appareils et services → Ajouter une intégration**, sélectionner **Apple TV (ItsyTV)** et saisir son nom ou son adresse IP.

Pour une installation manuelle, extraire le contenu de `apple_tv.zip` dans `custom_components/apple_tv` sous le répertoire de configuration de Home Assistant, puis redémarrer. Lors d’une mise à jour manuelle, conserver une copie du dossier précédent.

## Appairage et dépannage

- Une nouvelle Apple TV utilise les appairages Companion et AirPlay. Si les commandes fonctionnent mais que les informations de lecture sont absentes, utiliser **Reconfigurer** sur l’entrée existante pour renouveler l’appairage AirPlay. Si Home Assistant demande de **Réauthentifier** l’appareil, suivre les instructions d’appairage affichées.
- La télécommande indique l’état d’alimentation de l’Apple TV et envoie les commandes de réveil ou de veille. Le capteur de focus clavier est un diagnostic désactivé par défaut pour les nouvelles entités.
- Pour signaler un problème, indiquer les versions de Home Assistant et d’ItsyTV, le modèle et la version logicielle de l’appareil, les étapes de reproduction et les extraits de journal pertinents. Retirer les identifiants d’authentification et les codes d’appairage avant de partager un journal.
- Pour revenir à l’intégration intégrée, utiliser la sauvegarde réalisée avant le changement. En cas d’installation manuelle, retirer le dossier du composant personnalisé puis redémarrer Home Assistant.

[Documentation du Marketplace](https://www.home-assistant.io/integrations/marketplace/)
