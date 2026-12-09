# Mises à jour sur le CM1406

Deux choses mises à jour, deux mécanismes, et un paquet qu'il ne faut pas
laisser partir : le noyau.

## La commande

```sh
omarchy-cmed update          # l'ensemble : paquets, Omarchy, configuration système
omarchy-cmed hold show       # ce qui est retenu, et pourquoi
```

Elle enchaîne :

1. **`omarchy update -y`** — la mise à jour d'Omarchy lui-même. Elle fait
   `pacman -Syu` par sa propre chaîne (analyse, migration, paquets orphelins,
   redémarrage des services), puis vérifie la chaîne de démarrage via
   `omarchy-update-boot`. C'est le chemin normal, pas un `pacman -Syu` à la main.
2. **`omarchy apply system --install-user <u>`** — la configuration système
   d'Omarchy réappliquée, avec le matériel réel. Idempotent.
3. **Les fichiers de démarrage** — rien à reconstruire sous noyau ChromeOS : la
   partition noyau est indépendante de pacman. Une ligne le dit à l'écran.

## Le canal de paquets est celui d'Omarchy

La clé suit le dépôt **stable** d'Omarchy, parce que c'est le canal qu'Omarchy
choisit lui-même sur aarch64 (`omarchy_pacman_default_channel` dans
`install/helpers/pacman.sh`). Le changer sur la clé, si besoin, se fait avec
l'outil d'Omarchy, jamais en éditant `pacman.conf` :

```sh
omarchy channel-set edge     # ou rc ; recharge puis met à jour
omarchy-cmed hold set        # Omarchy a réécrit pacman.conf : on remet la retenue
```

`omarchy-cmed status` affiche le canal lu dans `pacman.conf`, donc ce qu'Omarchy
utilise réellement.

## Le noyau est retenu, exprès

`/etc/pacman.conf` contient :

```
IgnorePkg = linux-aarch64 linux-aarch64-headers linux-firmware mkinitcpio busybox
```

Ces paquets appartiennent au **noyau ChromeOS** que la clé démarre :

- `linux-aarch64` et ses en-têtes installeraient un second noyau dont les
  modules remplaceraient `/usr/lib/modules/<version>` ; la clé démarrerait
  toujours, mais sans modules pour le Wi-Fi, le son ou l'écran ;
- `linux-firmware` remplace les firmwares copiés depuis ChromeOS, dont ceux du
  MT7925 (Wi-Fi) et du codec audio ;
- `mkinitcpio` et `busybox` interviennent dans l'image de démarrage, que la
  partition noyau ChromeOS n'utilise pas.

`omarchy update` respecte `IgnorePkg` : c'est pacman qui refuse, pas un script
qui contourne. Mais Omarchy **réécrit `pacman.conf`** à chaque changement de
canal, à chaque mise à jour et pendant `omarchy apply system` : la retenue
disparaît alors. C'est pour cela qu'elle est réappliquée après, par l'overlay
comme par `omarchy-cmed update`, et que `omarchy-cmed hold set` existe. C'est l'équivalent de l'ISO d'Omarchy, qui épingle son noyau sur
le média d'installation.

### Prendre un noyau plus récent, en connaissance de cause

`omarchy-cmed update --allow-kernel` lève la retenue pour une exécution (le
fichier `pacman.conf` est sauvegardé et restauré). **Ne le faites que si** les
modules du nouveau noyau sont ceux qui vont avec l'image re-signée sur la
partition noyau — c'est-à-dire après avoir re-signé cette image avec le noyau
correspondant. Sur cette plateforme, ce n'est pas prévu : il n'y a pas de port
mainline publié pour `tarkin`, et le noyau ChromeOS est ce qui fait fonctionner
le matériel.

## Mettre à jour Omarchy lui-même (nouvelle version d'Os)

Quand Omarchy publie une nouvelle version et que ce dépôt s'y aligne :

```sh
# sur ChromeOS, avec la clé débranchée
git fetch && git checkout v<nouvelle-version>
sudo bash run-overlay.sh --from 02-pacman /dev/sda   # refait pacman, paquets, session
```

Le script de maintenance côté dépôt est :

```sh
git clone --depth 1 --branch v4.6.0 https://github.com/omacom/omarchy.git /tmp/omarchy
bash scripts/sync-omarchy-lists.sh /tmp/omarchy      # refuse une autre étiquette
# reporter les deux empreintes et CMED_OMARCHY_VERSION dans versions.env, commit
```

`install/lists/` et `install/templates/pacman/aarch64/` doivent venir de la
**même étiquette** que `CMED_OMARCHY_VERSION` : c'est ce que le script vérifie,
et c'est ce qui garantit que la clé installe le jeu de paquets de la version
annoncée.

## Les paquets retenus, à la main

`omarchy-cmed hold set` réécrit `IgnorePkg` avec la liste en vigueur (après une
mise à jour d'Omarchy qui aurait réécrit `pacman.conf`). `omarchy-cmed hold show`
l'affiche. L'étape `08-verify` de l'overlay fait la même vérification au moment
de fabriquer la clé.

## Si une mise à jour casse quelque chose

| Symptôme | Cause probable | Geste |
|---|---|---|
| plus de Wi-Fi après une mise à jour | `linux-firmware` ou un module a été remplacé | `sudo omarchy-cmed hold set`, puis réinstaller les modules de la clé (voir ci-dessous) |
| la session ne démarre plus | un paquet d'Omarchy ou de Hyprland a changé | console de secours, `journalctl -b -u omarchy-desktop`, puis revenir au paquet précédent dans `/var/cache/pacman/pkg` |
| `omarchy update` échoue à la vérification de démarrage | `omarchy-update-boot` ne trouve pas de chaîne gérée | sans conséquence ici : la partition noyau n'est pas gérée par un paquet, la session reste utilisable |

Remettre les modules de la clé (ceux de ChromeOS) sans refaire la clé :

```sh
sudo mount /dev/sda2 /mnt/o
sudo pacman -U --root /mnt/o --dbpath /mnt/o/var/lib/pacman --cachedir /var/cache/pacman/pkg \
  linux-aarch64-<version>-aarch64.pkg.tar.zst      # la version d'origine, depuis le cache
```

En pratique, le plus simple reste de refaire la moitié « base » de l'installeur
(`install.sh --base`) puis de relancer l'overlay : c'est plus court que de
réparer un répertoire de modules à la main.

## Mise à jour du pilote de la clé lui-même

`omarchy-cmed` porte la version de l'overlay qui a fabriqué la clé :

```sh
omarchy-cmed status | grep overlay
```

Pour passer à une version plus récente du dépôt, relancez `run-overlay.sh` avec
la nouvelle copie : les étapes sont idempotentes, seuls les fichiers modifiés
sont réécrits (`cmed_install_if_changed`), et la session est remplacée à la fin.
