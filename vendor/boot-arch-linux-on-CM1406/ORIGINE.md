# Origine de ce code

Ce répertoire embarque le travail de
**[codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh](https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh)**,
sous licence MIT (voir `LICENSE`). C'est **le seul code qui a démarré sur cet
appareil**. Sa séquence — noyau ChromeOS repacké avec les devkeys,
`root=PARTUUID=%U/PARTNROFF=1`, `cgpt` avec `-S 1 -T 1 -P 15`,
`wipe_old_signatures` — n'est pas une hypothèse : c'est ce que le firmware de
cette machine accepte. Ce fichier dit exactement ce qui est repris tel quel, et
exactement ce qui a été changé, pour que personne n'ait à le deviner.

## D'où vient la copie, précisément

La copie vient de la branche `main` de l'amont, pas de son tag `v1.70`. Les deux
ne sont pas identiques : le tag `v1.70` contient un `VERSION` à `1.65` et un
`install-hyprland.sh` encore marqué « v1.65 », alors que `main` porte bien
`1.70` partout. Comparer au tag donnait des différences qui n'existaient pas ;
les chiffres ci-dessous sont mesurés **contre `main`**.

## Ce qui est repris tel quel

Vérifié fichier par fichier (`diff`), contre `main` :

| Fichier | État |
|---|---|
| `install/go.sh` | identique |
| `install.sh` | identique |
| `choose-desktop.sh` | identique |
| `install-niri.sh`, `install-xfce.sh`, `install-gpuapp.sh` | identiques |
| `scripts/*.sh` (11 fichiers : `lib-chromeos.sh`, `set-cmdline.sh`, `repair-boot.sh`, `check-usb.sh`, `identify-device.sh`, `preflight-tarkin.sh`, `recover-display.sh`, `repair-pacman-from-host.sh`, `upgrade-stick.sh`, `install-desktop.sh`, `install-vitrum-plus-niri-v10.sh`) | identiques |
| `rootfs/**` | identiques, **plus** un fichier ajouté : `rootfs/usr/local/bin/install-graphic.sh` (voir plus bas) |

`go.sh`, `scripts/lib-chromeos.sh` et `choose-desktop.sh` sont la mécanique de
démarrage elle-même. Elle n'est **pas** touchée : c'est la partie qui a démarré
sur cette machine, et une réécriture ne se justifierait pas.

## Ce qui a été adapté (et pourquoi)

Deux fichiers seulement diffèrent de `main`.

### `install/install-usb.sh` — fabrication de la clé

C'est le fichier le plus changé (~450 lignes de diff). Il ne fabrique plus la
même chose : à l'origine il installe dix paquets et un terminal, ici il prépare
une base pour Omarchy. Les changements portent tous sur **ce qui est installé
dans la rootfs et comment**, jamais sur le partitionnement ni sur le noyau :

- **la sélection du disque** — l'amont prend le premier candidat qui ressemble à
  une clé et continue ; ici, plusieurs candidats sur un terminal non
  interactif arrêtent le script au lieu de choisir à la place de l'utilisateur ;
- **l'identité du support** — l'état d'installation est rattaché au PARTUUID de
  la racine et vérifié avant réutilisation, au lieu du nom de périphérique
  (`sda` est une position, pas une identité : deux clés différentes héritaient
  du même état) ;
- **la liste de paquets** — la liste d'Omarchy, filtrée par disponibilité réelle
  dans les dépôts aarch64, plutôt que les dix paquets de l'amont ;
- **le `pacman -Syu`** — retiré du chemin normal (voir `README.md`, « Le
  `pacman -Syu` de l'upstream a été retiré du chemin normal » : l'image servie
  est un fichier figé, et un `-Syu` y re-télécharge des centaines de Mio sur une
  clé qui vient d'en recevoir 4,5 Gio). Le repli reste présent ;
- **le chronométrage** — `STEP_TIMES` et l'affichage des durées, pour que
  « c'est long » devienne un nombre.

La séquence de boot (devkeys, `cgpt`, `PARTNROFF`, `wipe_old_signatures`) est
**inchangée**.

### `install-hyprland.sh` — le bureau

56 lignes de diff. C'est la seule source connue du userspace Mali-G57 qui dessine
sur cette carte : `libmali` lu dans la partition ROOT-A de ChromeOS, plus un shim
EGL compilé sur place. Le mécanisme GPU n'est pas modifié ; les changements sont
des garde-fous autour de lui :

- **`--no-gnome`** — option ajoutée pour ne pas installer GNOME (le bureau est
  Hyprland, GNOME n'a pas sa place sur une clé de 32 Gio) ;
- **vérification de `gcc`** — le shim EGL se compile sur place ; sans compilateur
  le script échouait plus loin avec un message qui ne parlait pas de `gcc` ;
- **repli quand Hyprland manque** — si le compositeur n'est pas installé après
  l'étape de paquets, le pilote GPU est quand même posé et le script le dit,
  au lieu de laisser croire que le bureau va démarrer.

## Ce qui n'existe pas en amont

- **`omarchy/`** est propre à ce projet. Ce répertoire n'existe pas dans
  l'amont : c'est le payload d'installation d'Omarchy pour cette machine
  (`install-omarchy.sh`, `20-session.sh`, `lists/`, `templates/`), écrit ici.
  Il porte le nom `omarchy/` parce qu'il remplace ce que l'amont appelait
  « install » pour d'autres bureaux, pas parce qu'il en serait copié.
- **`rootfs/usr/local/bin/install-graphic.sh`** est également propre à ce projet.
  C'est la réponse au cas où l'installation se termine sans bureau : il pose la
  pile graphique sur la clé et la rend session de démarrage, sans reconstruire
  une clé (deux heures d'écriture). Il existe aussi dans `omarchy/system/`.
- Les tests amont (`tests/test_*.py`, `docs/REFERENCE.md`, `notes/`) ne sont pas
  embarqués : ils testent des comportements de cette machine que ce projet ne
  modifie pas, et les garder aurait fait croire à une couverture qui n'existe
  pas ici.

## La règle

Un fichier de ce répertoire qui n'apparaît pas dans la liste « adapté »
ci-dessus est identique à l'amont : s'il faut le corriger, c'est en amont.
Les deux fichiers adaptés, eux, appartiennent à ce projet — une correction
dedans se fait ici, et le diff ci-dessus dit ce qu'elle doit préserver.
