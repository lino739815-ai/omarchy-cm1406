# Installer Omarchy sur un ASUS Chromebook CM1406

Tout se passe **sur le Chromebook, depuis ChromeOS, la clé USB branchée**. Pas de
SSH, pas de deuxième ordinateur, aucune modification du disque de ChromeOS.
C'est le même modèle que les deux projets que celui-ci combine.

- Clé de base : [`codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh`](https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh) (MIT), épinglé à la version indiquée dans `versions.env`.
- Omarchy sur ce SoC : [`zoan37/lenovo-slim3-chromebook-omarchy`](https://github.com/zoan37/lenovo-slim3-chromebook-omarchy) (MIT), les constats MT8189/Omarchy.

## Ce qu'il faut

- Un ASUS Chromebook CM1406 (`google,tarkin`, MT8189, Mali-G57) en **mode
  développeur**. ChromeOS reste installé et intact.
- Une clé USB, 8 Gio minimum. **Toutes ses données sont effacées.** 16 Gio
  rendent l'installation des paquets Omarchy confortable.
- Le Wi-Fi auquel ChromeOS est connecté. L'installeur reprend le réseau
  enregistré pour la clé ; l'overlay n'a besoin du réseau que pour les paquets
  (environ 3 à 4 Gio).
- Un appareil qui vous appartient. Un Chromebook géré peut refuser le mode
  développeur ou le démarrage USB.

## Faire venir les fichiers sur le Chromebook

Clonez, ou téléchargez l'archive de la release, **dans ChromeOS** (Fichiers ou
téléchargements de Chrome). Puis ouvrez un shell :

1. `Ctrl+Alt+T` (crosh), tapez `shell`.
2. Passez en VT2 : `Ctrl+Alt+Actualiser` (la touche ⟳), connectez-vous en
   `chronos`.
3. Décompressez l'archive dans `/var/tmp` (la partition « stateful »), là où
   l'installeur attend de s'exécuter :

   ```sh
   cd /var/tmp
   bsdtar -xf ~/MyFiles/Downloads/omarchy-cm1406-v<version>.tar.gz
   cd omarchy-cm1406-v<version>
   ```

## Installer

### Une seule commande

```sh
sudo bash install.sh --list            # facultatif : quels disques USB sont là
sudo bash install.sh --dry-run         # facultatif : le plan complet
sudo bash install.sh --fresh /dev/sda  # clé vierge : clé de base + Omarchy
```

Ou, quand la clé a déjà été fabriquée par `boot-arch-linux-on-CM1406` (son
premier démarrage fait ou non, peu importe) :

```sh
sudo bash install.sh                   # trouve la clé, y installe Omarchy
```

`--fresh` lance d'abord l'installeur de base, puis l'overlay. Les questions de
l'installeur de base restent les siennes : répondez normalement, sauf pour le
bureau — choisissez **aucun bureau** (`--no-desktop` est passé pour vous). Son
Hyprland n'est pas souhaité sur une clé qui va faire tourner Omarchy.

L'installeur de base **redemande lui-même quel disque effacer** (il liste les
clés USB et attend le nom du disque, puis une deuxième confirmation). Ce n'est
pas un doublon : c'est son propre garde-fou, et l'overlay ne peut pas répondre
à sa place. Répondez `/dev/sda` — le même disque que dans votre commande.

Si une clé à moitié écrite par une exécution précédente est branchée, il
propose de **reprendre** : répondez `n` pour repartir de zéro sur la clé
demandée.

Si vous utilisez un clavier autre que `fr` (le défaut de l'installeur de base),
dites-le-lui ; sinon la console de secours et le premier démarrage parlent la
disposition `fr` :

```sh
sudo bash install.sh --fresh /dev/sda --keymap us
```

Une exécution interrompue est reprenable :

```sh
sudo bash install.sh                   # l'overlay propose de reprendre
sudo bash install.sh --fresh /dev/sda  # l'installeur de base propose de reprendre
```

### Ce que fait chaque moitié

**L'installeur de base** (version épinglée, exécuté depuis ChromeOS) :

1. Règle les drapeaux de ChromeOS `dev_boot_usb=1`, `dev_boot_signed_only=0`
   (ceux qui autorisent le démarrage de la clé ; ils survivent à l'usage
   normal).
2. Écrit un GPT façon ChromeOS sur la clé : `p1` KERN-A, `p2` racine Arch Linux
   ARM (ext4). Le disque de ChromeOS n'est jamais touché.
3. Télécharge Arch Linux ARM aarch64 (empreinte vérifiée, signature vérifiée
   quand gpg est disponible), l'extrait, copie depuis ChromeOS les **propres**
   modules du noyau et les firmwares du CM1406.
4. Reprend le Wi-Fi du réseau enregistré dans ChromeOS, demande le mot de passe
   de l'utilisateur.
5. Re-signe le noyau ChromeOS en cours avec les clefs de développement et une
   ligne de commande qui démarre depuis la clé.

**L'overlay** (ce dépôt, dans le même shell ChromeOS) :

1. Vérifie que la clé est bien ce qu'elle prétend (disposition, espace libre,
   empreintes des listes de paquets).
2. Prépare le `pacman` de la cible : trousseau Arch Linux ARM, trousseau
   d'Omarchy et son dépôt aarch64 (canal stable, celui de son installeur ARM),
   plus le miroir HTTPS d'Arch Linux ARM
   d'Omarchy.
3. Installe le jeu de paquets aarch64 d'Omarchy, puis lance
   `omarchy apply system --first-install` **dans la clé**, le matériel réel
   visible à travers `/sys` du noyau ChromeOS. Le noyau, ses modules et les
   fichiers de démarrage sont retenus (`IgnorePkg`) : ils viennent de
   l'installeur de base, et le démarrage de la clé en dépend.
4. Rejoue le `/etc/skel` d'Omarchy sur l'utilisateur de la clé, marque les
   migrations livrées comme faites, et encadre les crochets de l'installeur de
   base pour que la première connexion termine le compte à la manière
   d'Omarchy.
5. Re-signe la partition noyau avec les clefs de développement, en ajoutant la
   seule chose dont cette carte a besoin (`systemd.unified_cgroup_hierarchy=1`),
   et conserve l'image d'origine sur la clé.
6. Installe la session en `omarchy-desktop@<utilisateur>.service` — le schéma
   quigon du Lenovo pour une carte sans VT : `PAMName=login`, `XDG_SEAT=seat0`,
   `seatd` avec `SEATD_VTBOUND=0`, `uwsm start … hyprland.desktop` — et garde la
   console cage+foot de l'installeur de base comme mode de secours.
7. Vérifie le résultat, consigne la version et démonte la clé.

## Démarrer

1. Éteignez ChromeOS proprement, clé branchée.
2. Allumez ; à l'écran **OS verification is OFF**, appuyez sur **Ctrl+U** (ou
   « Boot from external disk »).
3. Omarchy démarre seul (connexion automatique, comme le fait l'autologin SDDM
   d'Omarchy). Au premier démarrage, le premier lancement d'Omarchy termine le
   compte (thème, unités utilisateur, navigateur par défaut) ;
   `omarchy-cmed-first-boot` s'exécute une fois.

Si rien ne s'affiche, `docs/RECUPERATION.md` est l'arbre de décision. Une copie
est sur la clé.

## Mettre à jour

```sh
omarchy-cmed update        # Omarchy update + sa configuration système
omarchy-cmed hold show     # les paquets retenus (le chemin de démarrage)
```

`omarchy-cmed update` retient `linux-aarch64`, ses en-têtes, `linux-firmware`,
`mkinitcpio` et `busybox` : les remplacer change le répertoire de modules avec
lequel le noyau ChromeOS re-signé démarre. `--allow-kernel` lève la retenue
pour une exécution. Voir [`MISES-A-JOUR.md`](MISES-A-JOUR.md).

## Pourquoi une commande et pas l'ISO ARM d'Omarchy

Omarchy publie une image d'installation ARM, et ce projet ne peut pas l'utiliser :
le CM1406 n'a pas d'UEFI (pas de MrChromebox pour MediaTek), seulement
depthcharge, le chargeur de ChromeOS, qui démarre une partition noyau signée
avec les clefs de développement de l'appareil — pas une charge utile UEFI. C'est
le même mur que l'installeur de base et le port Lenovo ont rencontré, et la
raison pour laquelle les deux construisent une clé façon ChromeOS. Le reste
d'Omarchy est standard : ses paquets, ses dépôts, sa session, sa configuration.

## Ce que l'installeur ne fait pas

- Il ne touche pas au disque interne : pas d'installation à côté de ChromeOS,
  pas de remplacement de ChromeOS. Retirer la clé rend la machine telle qu'elle
  était.
- Il ne flashe pas de firmware, et ne peut pas : il n'existe pas de firmware
  alternatif (MrChromebox) pour les Chromebooks MediaTek.
- Il ne désactive pas la vérification du noyau de ChromeOS : la clé démarre par
  Ctrl+U, en mode développeur, avec un noyau signé par les clefs de
  développement — c'est la procédure normale de ChromeOS, pas un contournement.
- Il ne met pas à jour le noyau : voir [`MISES-A-JOUR.md`](MISES-A-JOUR.md).
