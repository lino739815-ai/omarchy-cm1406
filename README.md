# Omarchy sur ASUS Chromebook CM1406

Faire tourner [Omarchy](https://omarchy.org) **nativement** sur l'**ASUS
Chromebook CM1406** (Google `tarkin`, MediaTek MT8189, Mali-G57), démarré depuis
une clé USB, **sans SSH**, sans deuxième ordinateur et sans toucher au disque de
ChromeOS.

Ce dépôt combine deux projets existants en un seul installeur :

- [**codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh**][base]
  fabrique la clé : un GPT façon ChromeOS avec une partition noyau signée par
  les clefs de développement, une racine Arch Linux ARM, et les modules du
  noyau, les firmwares et le Wi-Fi propres au CM1406 — le tout depuis le mode
  développeur de ChromeOS.
- [**zoan37/lenovo-slim3-chromebook-omarchy**][lenovo] est le seul relevé public
  d'Omarchy fonctionnant sur un Chromebook MT8189 : les paquets aarch64
  d'Omarchy, et le schéma de session pour une carte dont le noyau n'a pas de VT
  (`uwsm` lancé par une unité systemd, `PAMName=login`, `seatd` avec
  `SEATD_VTBOUND=0`).

Aucun des deux, seul, ne donne Omarchy sur cette carte. Le premier s'arrête à
Hyprland ; le second vise le disque interne d'un autre Chromebook. L'overlay de
ce dépôt est la jointure : il installe le vrai jeu de paquets d'Omarchy dans une
clé de base et y démarre la vraie session d'Omarchy.

[base]: https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh
[lenovo]: https://github.com/zoan37/lenovo-slim3-chromebook-omarchy

## État

Expérimental, et honnête à ce sujet :

| Domaine | État |
|---|---|
| Démarrage USB depuis le mode développeur | fourni par l'installeur de base, inchangé |
| Jeu de paquets Omarchy (aarch64, canal stable comme l'installeur ARM d'Omarchy) | installé dans la clé par l'overlay |
| Session Omarchy (`uwsm` + Hyprland) | via `omarchy-desktop@<utilisateur>.service`, schéma quigon du Lenovo |
| GPU Mali | ce que la clé de base a : le lanceur `hyprland-mali` de tarkin, `libmali` de ChromeOS + shim, sinon llvmpipe |
| Console de secours (cage + foot) | présente, désactivée par défaut, `omarchy-cmed display console` |
| Mécanique (syntaxe bash, bibliothèques, disposition de la clé) | testée dans `tests/` (58 tests), sans matériel |
| Clonage de la clé sur l'eMMC (disque interne, à la place de ChromeOS) | `cmed-install-emmc`, sur la méthode validée du port Lenovo ; même réserve que ci-dessous |
| **Une installation complète sur un CM1406** | **pas encore consignée dans ce dépôt.** Considérez la première exécution comme une mise au point, et gardez une photo de la disposition de la clé (sortie de `run-overlay.sh --dry-run`) |

Limites connues, héritées du projet de base et de la plateforme : le noyau
ChromeOS n'a ni VT ni console framebuffer (une session qui échoue, c'est un
écran noir — voir `docs/RECUPERATION.md`), le décodage vidéo matériel n'est pas
mis en place pour ce noyau, et la veille est ce que le noyau ChromeOS sait faire
(l'installeur de base désactive déjà la mise en veille dans logind).

## Installation

Sur le Chromebook, en mode développeur. Pas de SSH : tout se passe dans le shell
VT2 de ChromeOS.

1. Téléchargez la version publiée (l'archive de la release) dans les
   téléchargements de ChromeOS.
2. `Ctrl+Alt+T`, tapez `shell`, puis `Ctrl+Alt+Actualiser` (⟳), connectez-vous
   en `chronos`.
3. Décompressez et lancez :

   ```sh
   cd /var/tmp
   bsdtar -xf ~/MyFiles/Downloads/omarchy-cm1406-v<version>.tar.gz
   cd omarchy-cm1406-v<version>
   sudo bash install.sh --dry-run            # facultatif : le plan complet
   sudo bash install.sh --fresh /dev/sda     # clé vierge, EFFACÉE, puis Omarchy
   ```

   Une clé déjà fabriquée par `boot-arch-linux-on-CM1406` n'a pas besoin de
   `--fresh` :

   ```sh
   sudo bash install.sh
   ```

4. Redémarrez avec la clé branchée, appuyez sur **Ctrl+U** à l'écran
   « OS verification is OFF ». Omarchy démarre.

### Mettre Omarchy sur le disque interne (facultatif)

La clé contient le second outil : elle peut se cloner sur le disque interne, à
la place de ChromeOS, pour démarrer sans clé.

```sh
# depuis la clé, dans un terminal du bureau
cmed-install-emmc                              # le plan, sans rien écrire
sudo cmed-install-emmc --copy                  # garder ChromeOS, écrire dans C
sudo cmed-install-emmc --erase-chromeos --copy # ChromeOS effacé, tout le disque
```

Deux modes, un choix de fond :

- **sans option**, ChromeOS reste sur le disque (ses emplacements A/B et `STATE`
  ne sont pas touchés) et ne démarre simplement plus ; `sudo omarchy-cmed
  chromeos` le remet devant. Sur un disque d'origine, `ROOT-C` fait 0 secteur :
  le script s'arrête et donne les chiffres.
- **`--erase-chromeos`**, la table de partitions est reconstruite (sauvegardée
  avant), `ROOT-C` prend tout le disque et **ChromeOS disparaît**. C'est ce
  qu'il faut pour qu'Omarchy ait réellement le disque. Le retour se fait par
  l'image de récupération officielle.

Le premier démarrage n'a **qu'un essai** : un clone qui ne démarre pas retombe
sur ChromeOS tout seul, et la clé reste le système de secours. Détails, limites
et retour en arrière : [`docs/INTERNE.md`](docs/INTERNE.md).

En détail : [`docs/INSTALLATION.md`](docs/INSTALLATION.md). Récupération :
[`docs/RECUPERATION.md`](docs/RECUPERATION.md). Guide d'usage :
[`docs/GUIDE.md`](docs/GUIDE.md). Mises à jour :
[`docs/MISES-A-JOUR.md`](docs/MISES-A-JOUR.md). Comment les deux projets sont
combinés et pourquoi : [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## Ce qui est installé, et comment

`install.sh` exécute deux moitiés, toutes deux reprenables :

1. **L'installeur de base** (version épinglée, MIT) : partitionne la clé en GPT
   façon ChromeOS, extrait Arch Linux ARM, copie depuis ChromeOS les modules du
   noyau et les firmwares du CM1406, reprend le Wi-Fi enregistré dans ChromeOS,
   demande le mot de passe de l'utilisateur, règle `dev_boot_usb` /
   `dev_boot_signed_only`, et re-signe le noyau ChromeOS en cours avec les clefs
   de développement.
2. **L'overlay** (`run-overlay.sh`, 9 étapes) : prépare le `pacman` de la cible
   avec le dépôt aarch64 d'Omarchy et son trousseau, installe le jeu de paquets
   d'Omarchy, lance `omarchy apply system --first-install` d'Omarchy lui-même
   face au matériel réel, rejoue `/etc/skel` sur l'utilisateur de la clé,
   re-signe le noyau avec la ligne de commande dont le bureau a besoin, installe
   l'unité de session et la console de secours, vérifie, démonte.

Ce que l'overlay ne fait **délibérément pas** : remplacer le noyau, ses modules
ou les firmwares (`IgnorePkg` charge à pacman de le faire respecter), corriger
les fichiers d'Omarchy, ou exiger un PC. La configuration utilisateur reste
celle d'Omarchy : son propre premier démarrage s'exécute à la première
connexion.

## Commandes sur la clé

```sh
omarchy-cmed status              # noyau, session, chemin GPU, paquets retenus
omarchy-cmed doctor              # vérifie les pièces installées par l'overlay
omarchy-cmed display console     # au prochain démarrage : terminal de secours
omarchy-cmed display desktop     # au prochain démarrage : Omarchy
omarchy-cmed update              # mise à jour Omarchy + sa configuration système
omarchy-cmed hold set            # réapplique la retenue du noyau après Omarchy
omarchy-cmed gpu off             # llvmpipe au lieu du userspace Mali

sudo cmed-install-emmc --erase-chromeos --copy   # ChromeOS effacé, tout le disque
```

Les outils de diagnostic de l'installeur de base (`tarkin-diag`,
`tarkin-gpu-check`, `check-usb.sh`) sont conservés : ils connaissent cette carte
mieux que tout ce qui pourrait être réécrit ici.

## Organisation du dépôt

```
install.sh                     une commande : installeur de base + overlay
run-overlay.sh                 l'overlay seul (clés de base existantes)
lib/                           bibliothèques shell (common, state, stick, packages)
install/overlay/steps/         les 9 étapes, dans l'ordre
install/lists/                 listes de paquets Omarchy, figées et vérifiées
install/templates/pacman/      gabarits pacman aarch64 d'Omarchy (3 canaux), verbatim
overlay/root/                  fichiers que l'overlay pose sur la clé
versions.env                   épinglages et empreintes de la version
scripts/build-overlay.sh       l'archive de release (utilisée par les tests et la CI)
scripts/sync-omarchy-lists.sh  mainteneur : rafraîchit listes + gabarits
tests/                         syntaxe bash, bibliothèques, disposition, cohérence
docs/                          installation, récupération, guide, mises à jour, architecture,
                               disque interne, release
```

## Crédits et licences

- La clé de base et son installeur : **codebutnotnerd**, MIT. L'overlay exécute
  son installeur sans modification et conserve ses fichiers d'exécution.
- La mise au point MT8189/Omarchy, le schéma de session, `seatd` et le GPU :
  **zoan37**, MIT.
- Omarchy : **DHH et les contributeurs**, MIT. Ce dépôt installe les paquets,
  listes et gabarits d'Omarchy ; il n'en contient aucun.
- Arch Linux ARM : la racine et les dépôts.

Tout ce dépôt est sous MIT ; voir [`LICENSE`](LICENSE).
