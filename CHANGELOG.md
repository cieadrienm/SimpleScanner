Changelog
=========

The version is `VERSION` in `Scripts/bundle.sh` (and `AppVersion.defaultVersion`); each release is tagged `vX.Y.Z` in git.

1.0.0 — 2026-12-11
------------------

- Alignement de version `1.0.0` entre `Scripts/bundle.sh` et `AppVersion.defaultVersion` avec date de build (`CFBundleBuildDate`) dans À propos.
- **Moteur & fiabilité** : `BannerProbe.fetch` interroge désormais aussi les ports `8080` (HTTP) et `8443` (HTTPS) cohérents avec le scan de ports ; `ICMPPinger.receiveLoop` bloque sans réveil périodique (`poll` infini, 0 % CPU au repos) ; `ScanController.runPortScan` et `finishRun`/`stop` mesurent la durée exacte des scans rapides et des analyses de ports ; mode hors-interface (`--snapshot`, `--self-test`) strictement isolé sans écriture dans les préférences utilisateur (`persistEnabled: false`).
- **Mises à jour & menus** : comparaison SemVer pré-versions (`1.0.0` > `1.0.0-beta.1`) et script de remplacement atomique (`set -eu`, attente PID, staging `.new` + rollback `.bak`) dans `SimpleUpdater` ; restauration des raccourcis système Couper/Copier/Coller (`CommandGroup(after: .pasteboard)`, Copier l'IP sur `⇧⌘C`, Nommer sur `⌘L` / `⏎` dans la liste).
- **Durcissement réseau, parseurs, export & mise en page compacte** : assainissement des latences non finies ou négatives (`NaN`/`Inf`/`< 0`) et des ports hors plage (`1…65535`) dans `ExportService` (CSV/JSON) et `ScanSnapshot` ; annulation coopérative immédiate (`withTaskCancellationHandler`) dans `DNSResolver.reverseLookup` et `NetBIOSResolver.resolve` ; filtrage des caractères de contrôle et contrôle de bornes `QDCOUNT` dans `NetBIOSResolver.parseResponse` ; préservation des numéros de ligne après lignes vides et plafond strict `maxAddresses` par jeton dans `TargetFileParser` ; `TopBar` adaptative (`960×560` et `1024×680`) empêchant tout retour à la ligne du sélecteur de profil et calcul dynamique de largeur des puces dans `DeviceList` (`+ --width/--height` sur `--snapshot`).
- **Interface & conformité SimpleFamily** : `AboutSheet` élargie (`680 px`, sous-titre complet sans troncature, cartes `POINTS FORTS` de même hauteur, pied de page sur une ligne avec liens `adrien-m.net` et `adrien-m.net/software`), ordre canonique de la `StatusBar` (`? aide`, `⌘/ raccourcis`, version, `↑ MAJ`), synchronisation immédiate du champ `Nom` dans l'inspecteur, limitation propre des puces dans la colonne `Services et ports` sans découpe à mi-puce, copie française impersonnelle (`G55`/`G56`), pluriel anglais `0 devices`, et ajout de `--view settings` à `--snapshot`.

0.9.0 — 2026-10-23
------------------

Première version numérotée, issue d'iPScanner 1.3.1 (Canberk Kılıçarslan, MIT).

- Scanner réseau natif macOS ultra-léger, paquet SwiftPM sans dépendance, dans la lignée visuelle de SimpleAudio et Simple Recorder ; interface en français.
- Découverte par socket ICMP datagramme (sans privilèges), table ARP du noyau pour les voisins qui ignorent le ping, repli TCP pour les plages routées : un /24 en une à deux secondes au lieu de 32 processus `ping`.
- Bonjour avec enregistrements TXT : modèle matériel, nom d'instance, 27 familles de services dont OSC, OSCQuery et NDI.
- Fiche de l'appareil : identité, type estimé avec ses indices, services, ports, ping en direct (sparkline), actions de connexion, Wake-on-LAN.
- Barre latérale : réseaux de ce Mac, favoris, filtres Bonjour et filtres rapides ; tri par colonne ; colonnes adaptées à la largeur.
- Scans `.simplescan`, comparaison (+ nouveaux, ~ modifiés, − disparus), exports CSV / JSON / IP:port / rapport texte, import de cibles, calculateur de sous-réseau, rescan automatique.
- Ligne de commande intégrée : `--scan`, `--self-test`, `--snapshot`, `--version`.
- Avertissement explicite quand macOS refuse l'accès au réseau local.
- Puces de services et de ports cliquables (SSH, SFTP, Partage d'écran, SMB, AFP, HTTP/HTTPS avec le port Bonjour, OSCQuery…) dans la liste et la fiche ; noms Bonjour nettoyés (`3AB608DB6D2A@Nom` → `Nom`) et pris d'abord sur les services d'identité (SMB, SSH, Companion…) ; sélection immédiate au clic.
- Badges « Ce Mac » et « Passerelle », classifieur par indices pondérés sur 16 familles (switch / point d'accès, caméra, console, Linux, montre…) avec niveau de confiance et indices listés dans la fiche.
