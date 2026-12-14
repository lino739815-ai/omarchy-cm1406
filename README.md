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
  (`uwsm` lancé par une unité systemd, `PAMName=omarchy-login`, `seatd` avec
  `SEATD_VTBOUND=0`).

Aucun des deux, seul, ne donne Omarchy sur cette carte. Le premier s'arrête à
Hyprland ; le second vise le disque interne d'un autre Chromebook.

**L'installeur de base est recopié dans ce dépôt** (`vendor/boot-arch-linux-on-CM1406`,
**v1.70**, MIT, avec sa licence et sa provenance). Ce n'est pas une enveloppe
autour de lui : c'est son code, exécuté ici. Sa séquence de démarrage est
intacte — le repacking du noyau, la commande de boot, le GPT façon ChromeOS —
parce que c'est la seule qui ait démarré sur cette machine. Ce qui change est
ailleurs, et c'est dit exactement plus bas (§ *Ce qui est installé*).

[base]: https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh
[lenovo]: https://github.com/zoan37/lenovo-slim3-chromebook-omarchy

## État

**Le matériel est testé maintenant, et pas seulement la mécanique.** Plus de
vingt installations réelles sur un CM1406 ont eu lieu pour en arriver là.

| Domaine | État |
|---|---|
| Démarrage USB depuis le mode développeur | **vérifié sur matériel** |
| Clé qui démarre, console ou bureau | **vérifié sur matériel** (cage + foot, `SEATD_VTBOUND=0`) |
| Noyau, firmware, Wi-Fi (MT7925), `pacman` | **vérifié sur matériel** |
| Retenue du noyau (`IgnorePkg`, `--ignore`) | **vérifiée** — `pacman-conf` la voit |
| Jeu de paquets Omarchy (aarch64, canal stable) | installé, `hyprland` pris chez **Arch Linux ARM** — voir ci-dessous |
| `install-graphic.sh` sur la clé | fourni, à lancer si le bureau manque |
| Bureau Hyprland démarré tout seul | **pas encore observé sur cette machine** |
| GPU Mali (libmali de ChromeOS + shim EGL) | chaîne installée, **rendu non observé** |
| Clonage sur l'eMMC (`cmed-install-emmc`) | fourni, **pas encore essayé** |
| Mécanique (syntaxe, bibliothèques, disposition) | **156 tests**, sans matériel |

**Ce que ces 156 tests ne prouvent pas.** Ils lisent le dépôt et exécutent des
fonctions bash sur des faux périphériques : ils attrapent une liste de paquets
vide, un état rattaché au mauvais support, un GID en collision. Ils ne font pas
démarrer un noyau. Rien ici ne remplace un démarrage sur la CM1406, et il n'y a
**aucune intégration continue** sur ce dépôt : les chiffres sont locaux.

### Le blocage, et comment il est contourné

Pendant quatre essais, la même boucle : `hyprland` réclame
`libhyprgraphics.so=6-64`, et `hyprgraphics` refuse de bouger. Voici la cause,
vérifiée sur archlinuxarm.org le 2026-12-09 :

| paquet | version | déclare |
| --- | --- | --- |
| `hyprgraphics` (ALARM `extra`) | `0.8.0-1` | `libhyprgraphics.so=**7**-64` |
| `hyprland` (ALARM `extra`) | `0.57.2-4`, compilé le même jour | — |

**ALARM n'a jamais publié de soname `6`.** Le `hyprland` de la clé, qui réclame
`6-64`, **ne vient donc pas d'Arch Linux ARM** : il vient du dépôt Omarchy, qui
le compile contre un `hyprgraphics` qu'il ne publie pas pour aarch64.

D'où le contournement, qui est celui du projet de référence :

```sh
pacman -S alarm/hyprland     # le dépôt est nommé, donc l'ordre ne décide plus
```

`pacman.conf(5)` est explicite : le premier dépôt l'emporte **« quel que soit le
numéro de version »**, et `[omarchy]` est en premier exprès. Nommer le dépôt est
la seule forme qui passe outre — et nommer un dépôt explicitement fonctionne
« quel que soit son niveau `Usage` ». C'est exactement ce que le projet de
référence obtient en n'ayant **aucune** section `[omarchy]` : chez lui,
`pacman -S hyprland` ne peut désigner que la build d'ALARM. La sienne et son
`hyprgraphics` sont compilés ensemble, donc ils ne peuvent pas se contredire.

Concrètement : `hyprland` vient maintenant d'ALARM **en premier**, et s'il est
déjà installé avec la mauvaise soname, il est **remplacé** par la build d'ALARM.
Le même contrôle est refait par `install-graphic.sh`, donc c'est réparable sur
une clé déjà bootée, sans rien reconstruire :

```sh
sudo install-graphic.sh
```

Si ALARM lui-même n'offre pas `hyprland` dans les données de synchronisation, le
message le dit au lieu de faire croire à un problème local.

Limites héritées de la plateforme : le noyau ChromeOS n'a ni VT ni console
framebuffer — une session qui échoue est un écran noir, ce qui est arrivé six
fois ; c'est pourquoi une minuterie rend la console au bout de 45 s
(`omarchy-cmed-fallback.timer`). Le décodage vidéo matériel n'est pas en place
pour ce noyau. La veille est ce que le noyau ChromeOS sait faire.

## Installation

Sur le Chromebook, en mode développeur. Pas de SSH : tout se passe dans le shell
VT2 de ChromeOS.

1. Récupérez le projet dans les téléchargements de ChromeOS : soit l'archive
   d'une release si la page Releases en propose une, soit le tag voulu, qui
   contient tout le nécessaire :

   ```sh
   curl -L -o ~/MyFiles/Downloads/omarchy-cm1406.tar.gz \
     https://codeload.github.com/lino739815-ai/omarchy-cm1406/tar.gz/refs/tags/v0.1.0
   ```

2. `Ctrl+Alt+T`, tapez `shell`, puis `Ctrl+Alt+Actualiser` (⟳), connectez-vous
   en `chronos`.
3. Construisez l'archive de release :

   ```sh
   cd /var/tmp
   bsdtar -xf ~/MyFiles/Downloads/omarchy-cm1406.tar.gz
   cd omarchy-cm1406-*/
   bash scripts/build-overlay.sh      # produit dist/omarchy-cm1406-v<version>.tar.gz
   ```

4. Décompressez-la et lancez l'installation :

   ```sh
   cd /var/tmp
   bsdtar -xf omarchy-cm1406-*/dist/omarchy-cm1406-v<version>.tar.gz
   cd omarchy-cm1406-v<version>
   sudo bash install.sh --dry-run            # facultatif : le plan complet
   sudo bash install.sh --fresh /dev/sda     # clé vierge, EFFACÉE
   ```

   Une clé déjà fabriquée par `boot-arch-linux-on-CM1406` n'a pas besoin de
   `--fresh` : elle reçoit Omarchy sans être réécrite.

   ```sh
   sudo bash install.sh
   ```

4. Redémarrez avec la clé branchée, appuyez sur **Ctrl+U** à l'écran
   « OS verification is OFF ».

5. La clé démarre sur un **terminal**. Le bureau s'installe **depuis la clé**,
   quand vous le décidez :

   ```sh
   sudo tarkin-wifi "NomDuRéseau"     # le Wi-Fi d'abord : c'est un téléchargement
   sudo omarchy-cmed install          # 3-4 Gio, 20 à 60 minutes
   ```

   Le terminal reste utilisable pendant toute l'installation, et la commande
   **reprend** si elle s'interrompt. Rien ne se lance tout seul au démarrage.

### La clé ne contient pas le bureau, et c'est voulu

Une clé, c'est 4,5 Gio de fichiers écrits à travers l'USB. Y ajouter le bureau,
c'est 181 paquets de plus et 3-4 Gio par le réseau : **fait pendant la
fabrication de la clé, cela double l'attente** — et si ChromeOS redémarre ou que
le Wi-Fi tombe, tout le téléchargement est perdu avec.

C'est aussi ce que fait le projet de référence : il copie ses scripts de bureau
sur la clé et s'arrête là.

Donc la fabrication ne pose que le système bootable, et le bureau s'installe
ensuite, sur la machine qui va s'en servir. Ce n'est pas une dégradation : c'est
la même chose, faite au bon endroit — avec la machine qui n'a plus ChromeOS pour
interrompre le travail.

### Combien de temps, et pourquoi c'est long

| Étape | Durée | Ce qui la raccourcit |
|---|---|---|
| Racine Arch Linux ARM (~800 Mo) | 5–15 min | **évitée** si le fichier est à côté de l'archive |
| **Extraction sur la clé (4,5 Go, ~30 000 fichiers)** | **25 min en USB 3, jusqu'à 2 h en USB 2** | rien : c'est de l'écriture USB pure |
| ~~`pacman -Syu` (mise à jour complète de la racine)~~ | **plus pendant la fabrication** | remplacé par une installation directe des 10 paquets |
| `pacman` : les 10 paquets de la console | 2–5 min | le cache de paquets survit d'une clé à l'autre |
| ~~Paquets d'Omarchy (181 + dépendances)~~ | **plus pendant la fabrication** | faite depuis la clé : `sudo omarchy-cmed install` |

Quatre choses ont été retirées du chemin critique et ne coûtent plus rien : le
compteur qui parcourait les 30 000 fichiers toutes les 15 secondes (480 parcours
complets sur une extraction de 2 h), la transaction de 181 paquets qui échouait
puis se rejouait paquet par paquet (voir plus bas : elle se résout
maintenant en UN appel, au lieu de 183), et le double `sync` qui purgait deux fois
tout le cache d'écriture, et le montage de la clé avec les options du noyau
(`data=ordered`, `barrier=1`, `relatime`) qui font payer une synchronisation par
transaction de métadonnées — sur ~40 000 créations de fichiers, c'est la vraie
différence entre écrire une ISO et écrire une distribution. La clé est montée
avec `noatime,nobarrier,data=writeback` pendant l'installation, et retombe
proprement sur les défauts si le noyau refuse.

**Ce qui ralentissait vraiment l'extraction : une limite d'écriture trop basse.**
Le script plafonnait `vm.dirty_bytes` à 32 Mio. L'intention était de ne pas
laisser s'accumuler des pages sales ; l'effet est que le noyau doit écrire
après 32 Mio et **bloque l'écrivain** dès que le cache est plein. Sur 4,5 Gio
d'extraction, c'est un démarrage-arrêt permanent pendant toute l'opération.

Mesuré ici sur une arborescence de 20 000 fichiers et cinq fichiers de 100 Mio
— la forme d'une extraction : **5,1 s sans vidage intermédiaire, 7,6 s avec un
vidage tous les 4 000 fichiers**. Une limite basse, c'est ce second cas, environ
**50 % de plus**.

La limite est donc maintenant **RAM ÷ 3** (1,3 Gio sur un CM1406 à 4 Gio,
plafonnée à 2 Gio). Elle n'est pas fixée en dur : 3 Gio sur une machine à 4 Gio
serait 75 % de la mémoire, et le noyau ne fait pas la différence entre une page
sale et une page utile quand il manque de RAM.

Deux choses **ne sont pas** le problème, contrairement à ce qu'on pourrait
croire : `data=writeback` ne change pas le débit des données (il ne touche qu'à
l'ordre de journalisation des métadonnées), et `sync "$fichier"` ne synchronise
qu'un fichier (coreutils ≥ 8.24), pas le disque entier. Les autres `sync` du
script protègent la table de partitions et le noyau signé : ils restent.

**L'installeur dit maintenant où le temps est passé.** Il ne chronométrait
aucune étape : pendant dix-huit tours, répondre à « c'est trop long » n'a été
que déduction. Il mesure désormais quatre choses, qui ont quatre causes
différentes et dont une seule est réparable ici :

```
== Time spent (this run):
   download   7m12s      le réseau : rien à accélérer, seulement à éviter
   extract    1h04m      la clé et son port : USB 2, c'est de la physique
   packages   23m40s     réseau + clé : le seul que l'installeur peut réduire
   modules    0m18s      microprogrammes ChromeOS copiés sur l'USB
```

Le total s'affiche **aussi quand l'installation échoue**, avant le message
d'erreur : « ça a échoué après 3 h » et « ça a échoué après 4 minutes » sont deux
problèmes différents. Les nombres vont dans `/var/tmp/tarkin-install.log`, donc
une photo n'est même plus nécessaire.

À l'intérieur du pas `packages`, deux durées sont séparées parce que leurs
solutions n'ont rien en commun : `catchup` (le `pacman -Syu` qui rattrape la
racine) et `install` (les 181 paquets d'Omarchy).

Ce qui **reste** téléchargé, et qui ne peut pas être évité : ce que les dépôts
publient après la fabrication de l'archive. Une clé installée aujourd'hui et
reprise dans trois mois doit récupérer les mises à jour — c'est le prix d'un
système à jour, pas un défaut de l'installeur.

**Le `pacman -Syu` de l'upstream a été retiré du chemin normal.** L'upstream
installe ses 10 paquets avec un `-Syu`, c'est-à-dire une **mise à jour complète
du système**. Sur l'image que son auteur a testée, extraite quelques minutes plus
tôt, c'est presque gratuit. L'image réellement servie est un fichier de release
figé, construit le 16 novembre : au moment de l'extraction, elle a des semaines
de retard. Le même `-Syu` re-télécharge alors **glibc, gcc, python, systemd,
mesa…** — des centaines de mégaoctets écrits sur une clé qui vient d'en recevoir
4,5 Gio.

Aucun des 10 paquets n'en a besoin : ce sont des applications, pas une chaîne de
bibliothèques système. La fabrication fait maintenant `-Sy` (rafraîchir les
index) puis installe. **Le repli existe** : si un conflit de version apparaît,
elle refait le `-Syu` complet, mais seulement dans ce cas.

La mise à jour complète a lieu **plus tard, depuis la clé**, par
`omarchy-cmed install` — sur la machine, sur le disque qui va servir. C'est là
qu'elle a un sens.

**Et cette archive ne bouge pas.** La racine Arch Linux ARM servie par défaut est
un fichier de release GitHub figé : **791 Mio, construit le 16 novembre**. Elle
est essayée *avant* l'officielle, donc chaque installation part avec quelques
semaines de retard, et le `pacman -Syu` du pas `catchup` paie cet écart — en
téléchargement *et* en écriture, sur la clé. C'est la part de durée qui ne
diminuera jamais toute seule, et c'est exactement ce que le chronomètre
`catchup` mesure. Le jour où ce nombre sera affiché, il dira s'il faut publier
une image plus récente ou préchauffer le cache de paquets.

**GNOME n'est plus installé sur une clé Omarchy.** Le script du projet de base
l'installait parce que, sur un Arch nu, c'est lui le bureau. Ici le bureau est
Hyprland : ses 19 paquets étaient téléchargés, extraits et configurés pour rien —
une bonne part des heures. `--no-gnome` le dit explicitement, et nos deux appels
le passent.

**L'installeur dit maintenant sur quel port USB la clé est branchée.** C'est le
facteur le plus lourd de toute la durée, et il n'en disait rien : 4,5 Gio en USB 2
se comptent en heures, en USB 3 en dizaines de minutes. Si la machine a un port
bleu, le message le dit. Le compteur affiche aussi un **débit** (`~33 MiB/s`), pas
seulement un total : c'est le débit qui tombe à zéro qui veut dire « bloqué »,
pas un compteur qui stagne.

Deux choses évitent les téléchargements, et aucune ne demande de reconstruire
quoi que ce soit :

- **La racine.** L'installeur de référence cherche tout seul
  `ArchLinuxARM-aarch64-latest.tar.gz` dans `/var/tmp`, puis dans les dossiers
  Téléchargements. Déposez-le **à côté de l'archive** (`omarchy-cm1406-v<version>/`)
  et il est utilisé tel quel : 800 Mo qui ne passent pas par le réseau.
- **Les paquets.** Ils sont gardés sur le côté **ChromeOS**
  (`/var/tmp/tarkin-install/packages`), pas sur la clé — et c'est délibéré :
  `--fresh` reformate la partition de la clé, donc un cache posé là serait
  détruit à chaque installation, c'est-à-dire exactement quand on en a besoin.
  Ce dossier-là survit entre les essais, et pacman réutilise un paquet déjà
  présent au lieu de le retélécharger. **La deuxième clé ne télécharge donc
  aucun des 181 paquets Omarchy** — les quelques gigaoctets qui pèsent le plus
  lourd.

  Limite : un **redémarrage de ChromeOS** vide `/var/tmp`. Le cache survit aux
  installations, pas à un reboot de la machine.

**L'extraction est le gros du temps, et c'est de l'écriture USB pure : il n'y a
pas de raccourci.** Une clé USB 3.0 divise ce temps par cinq environ. Une ligne
s'affiche toutes les 15 s (`… 1834 MiB written, 2266 MiB left on the stick`),
donc « est-ce bloqué ? » a une réponse à l'écran. Cette ligne lit `df`, pas
l'arborescence : la version qui comptait les fichiers ralentissait elle-même
l'extraction qu'elle mesurait.

Pour vérifier depuis une seconde fenêtre VT2 (`Ctrl+Alt+→`) :

```sh
df -h /var/tmp/tarkin_alarm_root     # la taille doit augmenter
```

**Ne débranchez pas la clé pendant l'extraction.** C'est la seule chose qui
détruit vraiment une installation en cours.

### Si le bureau manque au démarrage

La machine démarre alors sur la console. Elle vous le dit dans le premier shell
que vous ouvrez, et la commande est là :

```sh
sudo install-graphic.sh            # installe Hyprland + le bureau Omarchy
sudo install-graphic.sh --status   # ce qui démarre au boot
omarchy-cmed why                   # pourquoi, avec les lignes du journal
```

Il n'y a **pas besoin de refaire la clé** pour réessayer.

### Mettre Omarchy sur le disque interne (facultatif)

La clé contient le second outil : elle peut se cloner sur le disque interne, à
la place de ChromeOS, pour démarrer sans clé.

```sh
# depuis la clé, dans un terminal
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

`install.sh` exécute **un seul** installeur, reprisable : celui de
`boot-arch-linux-on-CM1406` v1.70, recopié dans `vendor/`. Il fait exactement ce
qu'il a toujours fait — partitionner la clé en GPT façon ChromeOS, extraire Arch
Linux ARM, copier depuis ChromeOS les modules du noyau et les firmwares du
CM1406, reprendre le Wi-Fi enregistré dans ChromeOS, demander le mot de passe,
régler `dev_boot_usb` / `dev_boot_signed_only`, re-signer le noyau ChromeOS avec
les clefs de développement — sauf à quatre endroits : deux pour mettre Omarchy à la place
du terminal d'Arch (la liste de paquets, la session), et deux que seuls les
essais réels ont imposés (le compteur d'extraction, et le message dans le shell
qui dit quoi taper quand le bureau manque).

| Ce que fait l'installeur de référence | Ce qu'il fait ici |
|---|---|
| `pacman -S … wpa_supplicant cage foot nano` (un terminal, pas de bureau) | `omarchy/install-omarchy.sh` : réparation de la base pacman, `pacman -Syu`, le jeu de paquets d'Omarchy pour aarch64, `omarchy-settings` et `omarchy`, le userspace Mali, puis `omarchy apply system --first-install` |
| active `tarkin-console.service` (cage + foot sur l'écran) | `omarchy/20-session.sh` : `omarchy-desktop@<utilisateur>.service`, seatd sans VT, groupe `seat`, console gardée en mode de secours et minuterie de retour automatique |
| — | `/home/alarm/.bashrc` reçoit un message qui dit quoi taper si le bureau manque |

La séquence d'amorçage, elle, est celle de la v1.70 sans changement : le
repacking du noyau avec les clefs de développement, la commande de boot, le GPT
façon ChromeOS, `wipe_old_signatures`, `cgpt`. C'est délibéré — c'est cette
séquence qui démarre sur cet appareil, et une réécriture n'aurait aucune raison
d'être meilleure que l'original. Pour le reste, `diff` entre le fichier vendu et
l'amont fait 109 lignes : les quatre endroits ci-dessus, plus leurs commentaires
qui expliquent chacun quel essai les a rendus nécessaires. La provenance et la
licence sont dans `vendor/boot-arch-linux-on-CM1406/ORIGINE.md`.

### Ce que l'installateur d'Omarchy fait, étape par étape

C'est ce que plus de vingt essais réels ont appris à rendre robuste. Chaque étape existe
à cause d'un échec observé.

| Étape | Rôle | L'échec qui l'a fait ajouter |
|---|---|---|
| 4a | réparer les entrées pacman sans `desc` | `could not open file …/desc` : une écriture interrompue cassait toute résolution |
| 4b | `pacman -Syu` avant les paquets | `libhyprutils.so=9-64` : la racine était trop vieille pour le `hyprland` du dépôt |
| 4e | `hyprland` retiré du lot, installé seul | une transaction de 181 paquets échouait à cause de lui ; il est installé à part, et les 180 autres passent maintenant en **une seule transaction** |
| 4c | retenir les mises à jour impossibles | `cannot be UPGRADED` : réessayer indéfiniment ne sert à rien, il faut garder ce qui marche |
| 4d | installer les fournisseurs de polices d'avance | `There are 14 providers available for ttf-font` : `--noconfirm` ne sait pas choisir parmi 14 |
| 5 | filtrer avec `pacman -Sp`, sauter l'insatisfiable, sortir `hyprland` du lot | un paquet impossible refusait les 160 autres, et le repli les installait un par un |
| 6 | `hyprland` demandé à **ALARM** (`alarm/hyprland`), soname vérifiée, puis `omarchy` | le méta-paquet ne doit pas retenir le compositeur en otage, et la build d'Omarchy réclamait un `hyprgraphics` inexistant |
| 6b | userspace Mali (`install-hyprland.sh --gpu-only`) | sans lui, Hyprland ne dessine pas sur le Mali-G57 |
| 7 | vérifications Omarchy, sans `die` | `die` ici coûtait le bureau **et** la console |
| 9 | session : bureau si `Hyprland` existe | la décision portait sur le méta-paquet, pas sur le compositeur |

L'ancien overlay (`run-overlay.sh`, 9 étapes) existe toujours et sert à un seul
cas : une clé déjà fabriquée par le projet de base **avant** cette version, qui
n'a donc pas Omarchy. Il l'installe sans réécrire la clé.

Ce que l'overlay ne fait **délibérément pas** : remplacer le noyau, ses modules
ou les firmwares (`IgnorePkg` et `--ignore` chargent à pacman de le faire
respecter), corriger les fichiers d'Omarchy, ou exiger un PC. La configuration
utilisateur reste celle d'Omarchy : son propre premier démarrage s'exécute à la
première connexion.

## Commandes sur la clé

```sh
install-graphic.sh               # installe Hyprland + le bureau Omarchy, le met au boot
install-graphic.sh --status      # ce qui démarre au boot

omarchy-cmed status              # noyau, session, chemin GPU, paquets retenus
omarchy-cmed why                 # pourquoi le bureau n'est pas venu (journal)
omarchy-cmed desktop             # équivalent de install-graphic.sh
omarchy-cmed doctor              # vérifie les pièces installées par l'overlay
omarchy-cmed display console     # au prochain démarrage : terminal de secours
omarchy-cmed display desktop     # au prochain démarrage : Omarchy
omarchy-cmed update              # mise à jour Omarchy + sa configuration système
omarchy-cmed hold                # affiche la retenue du noyau
omarchy-cmed hold set            # réapplique la retenue après une mise à jour Omarchy
omarchy-cmed gpu off             # llvmpipe au lieu du userspace Mali
omarchy-cmed payload             # ce que la clé garde pour se réparer elle-même

sudo cmed-install-emmc --erase-chromeos --copy   # ChromeOS effacé, tout le disque
```

Si l'installation des paquets de la console échoue pendant la fabrication, le
script en imprime maintenant la cause : chaque étape (trousseau, rafraîchissement
des bases, installation) a son propre statut, et la sortie complète de `pacman`
est conservée dans `/var/tmp/pacman-target.log`. Les 25 dernières lignes
s'affichent à l'écran. Sans ce fichier, un échec de paquet ne disait rien : la
sortie partait vers `/dev/null` et l'écran ne montrait qu'un avertissement
générique sur le réseau.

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
overlay/root/                  fichiers posés sur la clé : omarchy-cmed,
                               install-graphic.sh, unités systemd, console, PAM
vendor/boot-arch-linux-on-CM1406/  l'installeur de base v1.70 et son payload Omarchy
                               (omarchy/install-omarchy.sh, omarchy/20-session.sh)
versions.env                   épinglages et empreintes de la version
scripts/build-overlay.sh       l'archive de release (utilisée par les tests et la CI)
scripts/sync-omarchy-lists.sh  mainteneur : rafraîchit listes + gabarits
tests/                         156 tests : syntaxe bash, bibliothèques, disposition,
                               cohérence, et un test par échec réellement observé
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
