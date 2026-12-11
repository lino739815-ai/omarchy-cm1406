# Omarchy sur le CM1406 : architecture

Deux dépôts résolvent deux moitiés différentes de « Omarchy sur un ASUS
Chromebook CM1406 ». Celui-ci garde chaque moitié à sa place et les joint en
exactement un point : la clé.

| | `boot-arch-linux-on-CM1406` | `lenovo-slim3-chromebook-omarchy` | ce dépôt |
|---|---|---|---|
| Carte | `google,tarkin` (CM1406) | `google,obiwan` / quigon (Lenovo Slim 3) | `google,tarkin` |
| Démarrage | depthcharge de ChromeOS, clefs de développement, partition noyau sur USB | idem, sur le disque interne | idem, sur USB (base), re-signé encore une fois (overlay) |
| Noyau | `chromeos-6.6` de ChromeOS, pris sur l'appareil | `chromeos-6.6`, puis un port mainline | `chromeos-6.6` de la clé de base |
| Bureau | Hyprland (config de base), niri, XFCE | **Omarchy** | **Omarchy** |
| GPU | `libmali` de ChromeOS + shim EGL | idem, puis Mesa/Panfrost standard | `libmali` + shim de la clé de base (ou llvmpipe) |
| Démarrage de session | `tarkin-console.service` (cage+foot ou Hyprland), sans VT | `quigon-desktop@.service` avec `PAMName=login`, `XDG_SEAT`, `seatd SEATD_VTBOUND=0`, `uwsm` | `omarchy-desktop@.service`, même schéma |
| Connexion | automatique, sans gestionnaire d'affichage | automatique, sans gestionnaire | automatique, sans gestionnaire |
| Support d'installation | shell ChromeOS, clé USB | le disque de l'appareil, depuis le shell ChromeOS | installeur de base + overlay, les deux depuis le shell ChromeOS |

## Ce qui vient d'où, et pourquoi

### De `boot-arch-linux-on-CM1406` : la clé et la carte

- **Le mécanisme de démarrage.** Un GPT façon ChromeOS (`p1` noyau, `p2`
  données), une partition noyau re-signée avec `futility vbutil_kernel --repack`
  et les clefs de développement, et la ligne de commande que `lib/common.sh`
  conserve octet pour octet (`CMED_CMDLINE`). Rien n'est réinventé : les étapes
  de l'installeur de base sont exécutées telles quelles par `install.sh`.
- **Les modules du noyau et les firmwares** copiés de l'image ChromeOS montée.
  L'overlay ne les remplace jamais ; l'`IgnorePkg` de l'étape 03 en fait une
  règle que pacman applique, pas une habitude.
- **Les réglages matériels** : `seatd` sans VT, `net.ifnames=0`, la vie de la
  clé sans `mount -o ro,noload`, les drapeaux de démarrage USB, et le constat
  « `--flags 0`, sinon cette carte se fige ».
- **La console de secours** (`cage` + `foot`, rendu logiciel) et les
  diagnostics (`tarkin-diag`, `tarkin-gpu-check`) : l'overlay les conserve et
  câble la console en `omarchy-console@<utilisateur>.service`.

### De `lenovo-slim3-chromebook-omarchy` : Omarchy sur un Chromebook MT8189

Le projet Lenovo est le seul relevé public d'Omarchy fonctionnant sur ce SoC, et
ses constats se transposent un pour un parce que les deux cartes sont la même
plateforme (MT8189, Mali-G57, noyau ChromeOS, sans VT, sans UEFI) :

- **Omarchy vient des dépôts aarch64 d'Omarchy.** Le `setup-omarchy.sh` du
  projet Lenovo documentait la forme (`pkgs.omarchy.org/$channel/$arch`, la clef
  `omarchy`) ; aujourd'hui Omarchy livre lui-même les gabarits aarch64
  (`default/pacman/aarch64/`, un par canal), donc ce projet les copie au lieu de
  reconstruire un `pacman.conf` à la main. Le canal suit le choix d'Omarchy pour
  aarch64 : stable, sauf `CMED_OMARCHY_CHANNEL=rc|edge`.
- **La session est une unité systemd, pas un gestionnaire d'affichage.** Le
  mécanisme exact (`PAMName=login`, `Environment=XDG_SEAT=seat0
  XDG_SESSION_TYPE=wayland XDG_SESSION_CLASS=user`, `seatd` avec
  `SEATD_VTBOUND=0`, `uwsm start -g -1 -e -D Hyprland hyprland.desktop`,
  `Restart=always` pour qu'une déconnexion rende une session neuve) est celui du
  `quigon-desktop@.service` + `quigon-omarchy` du projet Lenovo.
- **Les lacunes connues d'Omarchy sur ARM ne sont pas rouvertes.** Les notes du
  Lenovo listent ce que l'installation x86 d'Omarchy fait et qui ne doit pas
  tourner ici : son `pacman.conf` et son mirrorlist (copiés de x86),
  docker/snapper, le backend iwd de NetworkManager, l'archive Node.js de l'ISO.
  L'overlay lance `omarchy apply system` et le code d'Omarchy saute ce qui ne
  s'applique pas ; le remplacement de pacman est ce que `omarchy-refresh-pacman`
  ferait sur x86, et le contournement du Lenovo (réappliquer le gabarit aarch64,
  garder une bonne copie) est conservé dans `omarchy-cmed update`.
- **La configuration de l'utilisateur à la première connexion**
  (`omarchy-provision-first-run`) est la partie que le projet Lenovo lançait à
  la main, avec `OMARCHY_SETUP_CONTEXT` et un mot de passe temporaire. Ici, le
  propre autostart d'Omarchy l'exécute dans la session, qui est le chemin prévu
  par Omarchy ; rien n'est corrigé.

### Ce qui est nouveau ici, parce qu'aucun des deux ne l'avait

- **Installer des paquets dans la clé pendant qu'elle n'est pas démarrée** :
  l'installeur de base le fait pour son petit ensemble ; l'overlay le fait pour
  les ~190 paquets d'Omarchy, avec la gestion complète des échecs de `pacman`
  (nouvelle tentative paquet par paquet, récupération de `db.lck`, `IgnorePkg`
  pour le chemin de démarrage).
- **Un vrai `omarchy apply system --first-install` dans la destination**, avec
  `/sys` et `/proc` de l'appareil réel, puis l'étape « gestionnaire de
  connexion » laissée exprès à l'unité au lieu de greetd (qui a besoin d'un VT).
- **Deux propriétaires de l'écran, un seul commutateur** :
  `omarchy-cmed display desktop|console`,
  l'idée du `tarkin-display` de l'installeur de base, en gardant ses règles de
  dépendance (ne jamais démarrer un second compositeur, ne jamais se battre
  contre un gestionnaire d'affichage).
- **L'étape de vérification** (`08-verify`), qui nomme pour chaque contrôle
  échoué le fichier ou la commande qui le répare.

## Le déroulement, en fichiers

```
VT2 de ChromeOS
  sudo bash install.sh [--fresh /dev/sda]
    |
    |  (sans --fresh, une clé CM1406 déjà faite : run-overlay.sh, voir plus bas)
    v
  vendor/boot-arch-linux-on-CM1406/install.sh      <- le code de référence, ici
    |
    |-- install/go.sh          choix de la clé, reprise, mot de passe
    |-- install/install-usb.sh la séquence complète :
    |
    |     vérifications, noyau de ChromeOS repacké avec les clefs de dev,
    |     dev_boot_external/dev_boot_usb, démontage, wipe_old_signatures,
    |     GPT façon ChromeOS (cgpt add -S 1 -T 1 -P 15), mkfs ext4, extraction
    |     d'Arch Linux ARM                             [de référence, intact]
    |       |
    |       |   >>> Premier point de substitution <<<
    |       +-- pacman -S … cage foot nano
    |             devient
    |           /var/tmp/omarchy-cmed-payload/install-omarchy.sh
    |             trousseau + gabarits pacman aarch64 d'Omarchy
    |             jeu de paquets Omarchy (base + aarch64 - x86_64-only)
    |             omarchy-settings, omarchy
    |             omarchy apply system --first-install
    |               |
    |               +-- 20-session.sh  (le second point de substitution :
    |                     omarchy-desktop@, seatd sans VT, groupe seat,
    |                     IgnorePkg réappliqué, greetd désactivé)
    |       |
    |     mots de passe, Wi-Fi, activation des unités        [de référence, intact]
    |       |
    |       |   >>> Deuxième point de substitution <<<
    |       +-- enable_unit tarkin-console.service
    |             devient : vérifie que la session Omarchy est en place ;
    |             si oui, la console perd son activation (elle reste disponible
    |             en mode de secours)
    |       |
    |     noyau signé écrit en p1, relu, md5 vérifié      [de référence, intact]
    v
  clé prête
```

Il n'y a plus qu'un seul chemin pour fabriquer une clé : celui-là. C'est le but.
Deux chemins qui doivent tomber d'accord finissent toujours par ne plus l'être.

Le seul autre point d'entrée est `run-overlay.sh`, pour une clé fabriquée par le
projet de base **avant** cette version (donc sans Omarchy) : il l'installe sans
réécrire la clé.

```
  run-overlay.sh /dev/sda
    00-preflight    disposition, espace, empreintes des listes ; retient les partitions
    01-rootfs       monte la racine de la clé (btrfs @, ou ext4)
    02-pacman       trousseaux + gabarits pacman aarch64 d'Omarchy
    03-packages     listes Omarchy -> pacman ; omarchy apply system --first-install
    04-skel         /etc/skel sur l'utilisateur de la clé ; migrations marquées faites
    05-kernel       re-signature futility avec les clefs de développement ; image d'origine gardée
    06-session      omarchy-desktop@<utilisateur>.service + wrapper + drop-in seatd
    07-console      console de secours + guide de récupération sur la clé
    08-verify       contrôles, consignation, démontage
```

L'état vit dans `/var/tmp/omarchy-cmed/state-<disque>` et le journal dans
`/var/tmp/omarchy-cmed-install.log` (tous deux survivent à un redémarrage de
ChromeOS, ce qui rend `--resume` possible). Rien en dehors de la clé n'est
modifié, hormis ces deux fichiers temporaires.

## Les décisions d'architecture qui méritent un paragraphe

### Pourquoi une unité systemd et pas un gestionnaire d'affichage

Sans VT, ni greetd ni SDDM ne peuvent dessiner quoi que ce soit : ils attendent
un tty. L'unité `omarchy-desktop@.service` démarre `cmed-omarchy-session` avec
`PAMName=login`, ce qui crée une session logind complète sans tty ; `seatd`
avec `SEATD_VTBOUND=0` fournit le siège sans lui non plus ; `uwsm` reçoit
`XDG_SEAT`/`XDG_SESSION_ID` de cette session au lieu de chercher un VT. C'est le
schéma du Lenovo, et le seul qui fonctionne sur cette plateforme. Le prix : pas
d'écran de connexion — le mot de passe de l'utilisateur ne sert qu'à `sudo`.
`Restart=always` rend la session après une déconnexion d'Omarchy, comme
l'autologin SDDM le ferait.

### Pourquoi l'overlay ne remplace pas le noyau

Le noyau de la clé est celui de ChromeOS, signé avec les clefs de
développement de l'appareil. Ses modules ont été copiés depuis ChromeOS par
l'installeur de base, et le noyau ne peut charger que ceux de son propre
répertoire `uname -r`. Un `pacman -Syu` qui remplacerait `linux-aarch64` ou
`linux-firmware` changerait ce répertoire, et le noyau n'aurait plus de modules
pour le Wi-Fi, l'audio ou l'écran : la clé démarrerait, sans réseau ni son.
C'est pourquoi `IgnorePkg` les retient — exactement ce que fait l'ISO d'Omarchy,
qui épingle son noyau sur le média d'installation. `omarchy-cmed update
--allow-kernel` lève la retenue pour qui sait ce qu'il fait, et le guide de
mise à jour explique comment revenir en arrière.

### Pourquoi la retenue du noyau est réappliquée après Omarchy

Omarchy est propriétaire de `/etc/pacman.conf` : son `omarchy-apply-pacman`
rend son propre gabarit de canal par-dessus, et il le fait à chaque changement
de canal, à chaque `omarchy update` et à la fin de `omarchy apply system`. Une
ligne `IgnorePkg` écrite avant serait effacée à la première de ces occasions, et
la clé prendrait un noyau générique dont les modules ne correspondent plus à
l'image signée sur la partition noyau. pacman n'a pas de répertoire de
configuration en plus (`/etc/pacman.conf.d` n'existe pas ; `/etc/pacman.d` n'est
lu que par un `Include` déjà présent). La retenue est donc écrite après
Omarchy — dans l'étape 03, dans l'étape 08, et par `omarchy-cmed update` — et
vérifiée avec `pacman-conf IgnorePkg`, c'est-à-dire la réponse de pacman, pas
l'apparence du fichier.

### Pourquoi la console de secours est une unité à part

Une session qui ne démarre pas ne montre rien. La console en cage+foot ne
dépend ni du userspace Mali, ni de `uwsm`, ni de la configuration d'Omarchy :
seulement de `cage`, `foot`, `seatd` et du noyau. Elle est désactivée par
défaut et le conflit est réciproque (`Conflicts=` dans les deux unités), donc
une seule des deux possède l'écran. Le script est celui de ce dépôt, pas celui
de l'installeur de base, pour que la récupération ne dépende jamais de
`TARKIN_SESSION` ni d'un fichier de base.

### Pourquoi les listes de paquets sont figées

Omarchy modifie ses listes entre les versions. L'overlay doit installer le jeu
de paquets de la version qu'il prétend installer, même si l'amont change les
listes entre deux versions. `install/lists/` contient donc des copies avec
empreinte dans `versions.env`, et `scripts/sync-omarchy-lists.sh` refuse de
copier autre chose que l'étiquette exacte de `CMED_OMARCHY_VERSION`. Le jeu
aarch64 final est calculé comme `omarchy-pkg-defaults aarch64` le fait :
listes `base` + `aarch64`, moins `x86_64-only`.

### Différences assumées avec le port Lenovo

| Sujet | Lenovo (`quigon`) | Ici (`cmed`) |
|---|---|---|
| Emplacement de la racine | disque interne, ROOT-C | clé USB, `p2` |
| Noyau | port mainline comme pilote quotidien | `chromeos-6.6` de la clé (aucun port mainline publié pour tarkin) |
| Correctifs d'Omarchy | deux correctifs sur les fichiers d'Omarchy | aucun : les fichiers d'Omarchy sont utilisés tels quels |
| Environnement de session | `AQ_DRM_DEVICES` par chemin sur mainline, libmali sur le noyau ChromeOS | le même choix, fait depuis `uname -r` à chaque démarrage |
| Pare-feu, sshd | ufw, sshd en clefs uniquement | valeurs par défaut d'Omarchy, pas de sshd (rien à servir) |
| Veille | s2idle sur mainline | ce que fait le noyau ChromeOS ; l'installeur de base a déjà désactivé la veille dans logind |

Ces choix sont délibérés : combiner les deux projets, c'est dépenser le savoir
du projet Lenovo, pas re-livrer ses batailles sur une carte dont ce projet ne
remplace pas le noyau.
