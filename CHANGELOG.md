# Journal des versions

Les versions suivent le dépôt (`VERSION`), pas Omarchy ni l'installeur de base :
`versions.env` dit quel Omarchy et quel `boot-arch-linux-on-CM1406` chaque
version de l'overlay cible.

## Non publié

### Performance : l'extraction, pas les copies

Onzième audit, orienté performance. Les quatre optimisations proposées ont été
**mesurées avant** d'être retenues :

| Proposition | Mesure | Décision |
|---|---|---|
| Ne plus copier l'archive (~800 Mio) | **1 144 ms** | faite — pour la justesse, pas la vitesse |
| Ne plus copier `vendor/` | **17 ms** (3,1 Mio, 114 fichiers) | **non** : le gain est nul, le risque de reprise ne l'est pas |
| Grouper les `find`/`chown`/`chmod` de `rootfs/` | **149 ms** (51 fichiers) | **non** : 149 ms |
| Réduire les `sync` | `sync "$f"` ne touche qu'un fichier | **non** : les autres protègent la reprise |

Total des quatre : **environ 1,3 seconde**. Aucune n'expliquait une installation
de plusieurs heures.

### La vraie cause, trouvée dans le code

`throttle_writeback` plafonnait `vm.dirty_bytes` à **32 Mio**. Le noyau devait
donc écrire après 32 Mio et **bloquer l'écrivain** dès que le cache était plein :
un démarrage-arrêt permanent sur 4,5 Gio d'extraction.

Mesuré sur une arborescence de 20 000 fichiers et cinq fichiers de 100 Mio (la
forme d'une extraction) : **5,1 s sans vidage intermédiaire, 7,6 s avec un
vidage tous les 4 000 fichiers.** Une limite basse, c'est le second cas :
**+49 %**.

La limite est maintenant `RAM ÷ 3`, plafonnée à 2 Gio — pas une constante. Un
`dirty_bytes` de 3 Gio sur une machine à 4 Gio serait 75 % de la mémoire, et le
noyau ne distingue pas une page sale d'une page utile quand il manque de RAM.

### Vérification de l'archive locale

Une version antérieure de ce journal affirmait que `--alarm <fichier>`
n'appliquait **aucun** contrôle. C'était faux, et la vérification l'a montré :
le md5 et la signature étaient déjà contrôlés, non pas dans `get_rootfs` mais
dans le bloc global qui suit, **317 lignes avant** le premier effacement.

Ce que ce bloc ne peut pas attraper : une archive **vide** ou tronquée dont le
`.md5` concorde avec elle — le md5 d'un fichier vide est un
`d41d8cd98f00b204e9800998ecf8427e` parfaitement valide et concordant. C'est ce
trou, et lui seul, que comble le test de taille ajouté ici, avec un message qui
nomme la cause au lieu de laisser `bsdtar` échouer des heures plus tard.

### `install.sh` ne copie plus l'archive

Elle était copiée vers `/var/tmp` pour que `go.sh` la trouve. Le chemin est
maintenant transmis par `--alarm <chemin absolu>`, l'option propre de
l'installeur de référence : rien de nouveau à comprendre pour `go.sh`, et
800 Mio de moins écrits. Un `.md5` doit accompagner l'archive, ce que `go.sh`
exigeait déjà quand il la trouvait lui-même.

**143 tests** (142 + 1), dont un qui vérifie que l'archive locale ne peut plus
être acceptée sans contrôle.

 Non publié

Correctifs issus d'un audit comparatif contre `codebutnotnerd` v1.70. La règle
suivie : comprendre l'écart, pas recopier. Chaque correctif ci-dessous répare
un défaut qui échouait **en silence**.

### Installation

- **Le plan de paquets ne perd plus ses préfixes.** `cmed_plan_packages`
  terminait par un `sed 's/^%//p'` *avant* le `tee` qui écrit le fichier que
  relit l'appelant. `PLAN.install` était donc **vide**, la transaction était
  sautée par le garde `if [[ -s ... ]]`, et l'étape annonçait un succès.
  Mesuré : 0 paquet à installer au lieu de 2.
- **Les interrogations pacman sont groupées.** La disponibilité est vérifiée par
  un seul `pacman -Sddp --print-format '%n'` au lieu d'un `chroot` + pacman par
  paquet (~181), et la liste des paquets déjà installés est lue en un
  `pacman -Qq` au lieu d'un appel par paquet.
- **`cmed_pacman_install` ne signale plus un échec après une réussite.** Le
  code retournait `rc=1` posé par la transaction groupée même quand toutes les
  réinstallations individuelles avaient réussi.
- **`crossystem` n'est plus obligatoire.** Il était dans la liste des commandes
  exigées par tous les chemins, alors que seul `install.sh` l'interroge
  (`--needs-crossystem`). `run-overlay.sh` n'en dépend plus.
- **Le support est choisi explicitement.** Une clé est décrite par sa taille et
  le PARTUUID de sa racine ; plusieurs candidates sur un terminal non
  interactif arrêtent le script au lieu de prendre la première.

### État et fichiers personnels

- **L'état est rattaché au support, pas au nom de périphérique.** Le fichier
  d'état est nommé d'après le PARTUUID de la racine, et ce PARTUUID est
  **vérifié** avant réutilisation : une autre clé ne peut plus hériter des
  `STEP_*=done` de la précédente. (`STICK_PARTUUID` était écrit et jamais relu.)
- **`04-skel.sh` sauvegarde tous les fichiers qu'il remplace.** Seul `.config`
  était copié ; `.bashrc`, `.profile`, `.local` étaient écrasés sans copie.

### Session et identités

- **Les GID ne sont plus aléatoires.** `printf '%s:x:986%s:' "$g" "$RANDOM"`
  pouvait produire deux fois le même identifiant, et un GID différent de celui
  attendu par les paquets donne une session sans GPU ni son, sans message qui
  parle de groupes. Les identifiants sont maintenant fixes et vérifiés libres.
- **`02-pacman.sh` documente pourquoi il fait `-Sy` et pas `-Syu`** : il
  n'installe qu'un trousseau (aucune dépendance de bibliothèque), et la mise à
  jour complète a lieu juste après, dans `install-omarchy.sh`, avant les 181
  paquets.

### Omarchy 4.6.1

- Mise à jour de la référence **4.6.0 → 4.6.1** (tag `9cf54d3`) : `versions.env`,
  `lib/common.sh`, `install/lists/OMARCHY_COMMIT`, le payload `vendor/…/omarchy/`
  et les quatre listes de paquets, resynchronisées ensemble. Vérifié par `diff`
  contre l'amont : un seul paquet a bougé (`asus-proart-p16-audio`, ajouté à
  `omarchy-other-aarch64`). Aucun fichier de paquets d'`omarchy-base` n'a changé.

### Documentation

- **`vendor/…/ORIGINE.md` dit la vérité mesurée.** Il affirmait « copiés tels
  quels » et « rien de ce code n'est réécrit ici ». Faux : contre la branche
  `main` de l'amont, `install/install-usb.sh` (~450 lignes) et
  `install-hyprland.sh` (56 lignes) sont adaptés, et `omarchy/` ainsi que
  `rootfs/usr/local/bin/install-graphic.sh` n'existent pas en amont. Le document
  liste désormais fichier par fichier, et précise que la copie vient de `main`
  et non du tag `v1.70` (dont le `VERSION` interne était resté à 1.65).

### Tests

- **13 tests ajoutés** (142 au total, tous locaux) : plan de paquets, état lié au
  PARTUUID, sélection du support, retour de `cmed_pacman_install`, appels pacman
  groupés, sauvegarde de `04-skel.sh`, GID, cohérence de la version Omarchy,
  et `ORIGINE.md`. Aucun ne certifie un démarrage : c'est dit dans le README.

## v0.1.0

Première version publiable. Le tag `v0.1.0` est poussé sur GitHub.

Pas d'archive binaire jointe à la release : la page Releases du dépôt ne peut
pas recevoir de fichier depuis l'environnement qui a préparé cette version
(`uploads.github.com` y est inaccessible). Ce n'est pas bloquant, parce que
l'archive est **entièrement reconstructible** depuis le tag — et c'est vérifié :

```sh
curl -L -o omarchy-cm1406.tar.gz \
  https://codeload.github.com/lino739815-ai/omarchy-cm1406/tar.gz/refs/tags/v0.1.0
bsdtar -xf omarchy-cm1406.tar.gz
cd omarchy-cm1406-*/
bash scripts/build-overlay.sh     # -> dist/omarchy-cm1406-v0.1.0.tar.gz
```

Le contenu obtenu est identique (vérifié par `diff -r`) à l'archive construite
ici ; seul le sha256 diffère, parce que le `tar` enregistre des horodatages.
`install.sh --help`, `--list` et `run-overlay.sh --help` ont été exécutés sur
l'archive reconstruite par ce chemin.

## Non publié — le `-Syu` de la clé disparaît, et le pas qui attend le dit

« Lancé depuis plus d'une heure et c'est toujours en cours. » La cause restante
n'était pas l'extraction : c'était le **`pacman -Syu`** de l'étape des paquets.

- **Le `-Syu` est retiré du chemin normal.** Il est écrit pour l'image que
  l'auteur de l'upstream a testée, extraite le jour même. L'image réellement
  servie a des semaines de retard, donc ce `-Syu` re-télécharge et ré-extrait
  toute la base : glibc, gcc, python, systemd, mesa. Les 10 paquets installés
  n'en ont pas besoin — ce sont des applications. `-Sy` puis installation, et le
  `-Syu` complet reste en repli si un conflit de version apparaît.
- **La mise à jour complète est la bonne, mais ailleurs** : elle a lieu depuis la
  clé, par `omarchy-cmed install`, sur la machine et sur le disque qui servira.
- **Le pas des paquets affiche maintenant le temps écoulé**, toutes les 15 s,
  avec la mention que le cache survit à un redémarrage. C'est le deuxième pas qui
  pouvait ressembler à un blocage, et il n'affichait rien.
- **Le payload n'est plus copié deux fois** : un lien symbolique vers la copie
  durable, plutôt que 41 fichiers écrits deux fois sur l'USB.

## Non publié — la clé ne fabrique plus le bureau, elle le porte

Décision d'architecture, après la comparaison avec le projet de référence : il
installe **10 paquets** pendant la fabrication de la clé et **copie** ses scripts
de bureau dessus ; nous en installions **181**, en plein milieu de l'écriture de
la clé.

- **L'installeur ne lance plus `install-omarchy.sh`.** Il copie la charge utile
  sur la clé (`/var/lib/omarchy-cmed/payload`) et s'arrête là. C'était la
  dépense : 181 paquets, 3-4 Gio par le réseau, écrits sur l'USB pendant qu'on
  écrivait déjà 4,5 Gio dessus — et perdus si ChromeOS redémarrait.
- **`omarchy-cmed install`** fait le travail depuis la clé, sur la machine.
  Elle vérifie le réseau avant de commencer, chronomètre ses étapes, refuse de
  dire « réussi » si Hyprland est absent, et **reprend** si elle s'interrompt.
  `omarchy-cmed desktop` reste, comme alias historique.
- **Le premier démarrage automatique n'est plus armé.** Il lançait la même chose
  en silence derrière un écran de boot ; une panne y ressemblait à une machine
  morte. Rien ne se lance plus sans que l'utilisateur le demande.
- **Une clé sans bureau n'est plus un échec.** La branche qui faisait
  `PKG_OK=0` quand `omarchy-desktop@` manquait faisait sortir l'installeur en
  erreur, avec « les paquets n'ont pas pu être installés » — faux, et inquiétant.
- **Le panneau de connexion est enfin installé.** `shell-notice` était écrit
  depuis des tours et **jamais copié** sur la clé (`grep -c` valait 0 dans
  l'étape qui installe les fichiers) : une clé sans bureau démarrait sur une
  invite nue, sans rien à lire.

## Non publié — l'installeur dit enfin où passe le temps

Question posée dix-huit fois : « ça prend toujours beaucoup trop de temps ».
Réponse possible depuis le début : aucune. L'installeur ne chronométrait **rien**
— chaque réponse était une déduction sur un nombre de paquets ou une vitesse de
lien supposée, et c'est ainsi qu'un correctif faux survit quatre exécutions.

- **Quatre étapes sont chronométrées** (`download`, `extract`, `packages`,
  `modules`) et le total s'affiche à la fin, **y compris quand l'installation
  échoue**, avant le message d'erreur. Les nombres vont aussi dans le journal.
- **Le repli paquet-par-paquet est devenu une dichotomie.** Quand la transaction
  unique échoue, l'ancienne forme lançait jusqu'à 362 processus — un `pacman -S`
  et un `pacman -Qq` par paquet — et **chacun ouvre la base de paquets, qui est
  sur la clé USB** : petits accès aléatoires sur le périphérique le plus lent du
  système, strictement séquentiels. Mesuré sur le pire cas (20 paquets cassés sur
  181) : **47 appels au lieu de 362**. Sur une liste saine, 1 au lieu de 362.
- **`catchup` et `install` sont chronométrés séparément** : rattraper la racine et
  installer les 181 paquets n'ont pas le même remède.

Ce que cela ne change pas, et qui est dit franchement : la racine publiée est
**figée au 16 novembre** (791 Mio), donc chaque installation paie des semaines de
mises à jour. L'extraction, elle, reste limitée par le port USB.

## Non publié — l'installeur de référence entre dans le dépôt

Ce qui a changé, et pourquoi : la version précédente **enveloppait**
`boot-arch-linux-on-CM1406` (elle le téléchargeait, puis le lançait via
`install.sh`). Une enveloppe ajoute un chemin de plus entre l'utilisateur et le
code qui démarre, et ce chemin a produit `Unknown argument: /dev/sda` de façon
répétée : `go.sh` ajoute lui-même `"$DEV"`, l'enveloppe le passait aussi, et
`install-usb.sh` recevait deux disques.

L'enveloppe est supprimée. `vendor/boot-arch-linux-on-CM1406/` contient la
v1.65 complète, sous sa licence MIT (`ORIGINE.md` dit d'où elle vient). C'est
elle qui s'exécute, et **aucun code du dépôt ne lui ajoute d'argument**.

### Ce qui est modifié dans l'installeur de référence

Deux endroits, tous deux signalés `omarchy-cmed:` dans le fichier :

- **l'étape des paquets** — à la place de `pacman -S … cage foot nano`,
  `omarchy/install-omarchy.sh` installe le jeu de paquets d'Omarchy pour
  aarch64, `omarchy-settings` et `omarchy`, puis lance `omarchy apply system
  --first-install` ;
- **l'étape de session** — à la place de `enable_unit tarkin-console.service`,
  `omarchy/20-session.sh` installe `omarchy-desktop@<utilisateur>.service`,
  règle seatd sans VT, ajoute l'utilisateur au groupe `seat` et réapplique la
  retenue `IgnorePkg` qu'`omarchy-apply-pacman` efface.

Le reste — noyau repacké avec les clefs de développement, `wipe_old_signatures`,
`cgpt -S 1 -T 1 -P 15`, `root=PARTUUID=%U/PARTNROFF=1`, relecture md5 — est
celui de la v1.65, octet pour octet. C'est cette séquence qui démarre sur cet
appareil ; la réécrire n'aurait aucune raison d'être meilleure que l'original.

### Le piège que l'enveloppe ne pouvait pas voir

`in_chroot` appelle `unshare … chroot … env -i`. **Rien** ne traverse : ni
variable, ni chemin de l'hôte. Le payload doit donc être un dossier à chemin
fixe, copié dans la cible. C'est pour ça que `install.sh` le dépose dans
`/var/tmp/omarchy-cmed-payload` (à côté du `WORK` de l'installeur) et que
`install-usb.sh` le recopie sous `$MNT` au moment des paquets.

### Corrigé en chemin

- `CMED_OMARCHY_VERSION` était utilisée sans être définie : `set -u` aurait
  arrêté `install.sh` à la troisième ligne. Elle est maintenant lue dans
  `vendor/…/omarchy/OMARCHY_VERSION`, donc la version affichée, la version
  écrite sur la clé et celle que pacman installe ne peuvent plus diverger.
- Le mode `both` aurait installé Omarchy deux fois (une par l'installeur, une
  par l'overlay). Il ne l'installe plus qu'une fois.
- `omarchy-cmed payload` dit ce qui est installé, depuis quel canal, à quelle
  version, et si la retenue du noyau tient toujours.

### Tests

72 (contre 62). Les dix nouveaux verrouillent l'architecture : la licence et la
provenance sont là, le disque n'est jamais passé à `go.sh`, la séquence de
démarrage est intacte, il n'y a que deux points de modification, et le release
ne télécharge plus l'installeur de base.

## Non publié — GNOME n'a rien à faire sur une clé Omarchy

La vingtième capture est décisive, et elle montre autre chose que la précédente :

```
Creating group 'gdm' with GID 128
Creating user 'colord' with UID 958
(19/19) Compiling GSettings XML schema files...
[-] Hyprland is missing after the package step
```

**C'était GNOME.** `install-hyprland.sh` installe 19 paquets GNOME, parce que sur
un Arch nu c'est GNOME le bureau. Ici le bureau est Hyprland : ces 19 paquets
étaient téléchargés, extraits et configurés **pour rien**, par-dessus les 181
d'Omarchy.

### C'est une régression que j'ai créée

Ce script n'atteignait jamais son étape paquets avant : il mourait à l'étape 3
avec `gcc is missing`. En installant `gcc` au tour précédent, je l'ai rendu
vivant — et il a fait tout ce qu'il fait, GNOME compris. Le correctif d'un
problème a révélé le suivant, ce qui est le lot de ce projet depuis le début.

### Ce qui change

1. **`--no-gnome`** : l'option existe, et `install-omarchy.sh` comme
   `install-graphic.sh` la passent. 19 paquets sortent du chemin.
   `--with-gdm` la refuse, puisque GDM fait partie de GNOME.
2. **`hyprland` manquant n'est plus fatal.** Le script s'arrêtait là — après
   avoir tout installé, et **avant** de construire le GPU. Résultat : ni bureau,
   ni accélération. Le userspace Mali n'a besoin ni de Hyprland ni de son
   config : seulement d'un compilateur. `gcc` reste fatal, `Hyprland` non, et
   `test_wrapper` ne fait plus échouer un run dont il connaît la cause.

### Trois tests à moi étaient faux en écrivant ceux-ci

- l'un cherchait `|| die "` et la régression écrit `die "` seul : insensible à la
  forme, maintenant ;
- un autre excluait les commentaires, mais pas la ligne `gcc` qui porte **le même
  message** et doit rester fatale : il se piégeait lui-même ;
- un troisième échouait sur le code sain parce qu'un commentaire cite l'ancien
  message — il filtre maintenant les commentaires.

Chacun a été vérifié en réintroduisant la régression : il échoue bien.

122 tests (contre 120).

## Non publié — l'installeur dit enfin sur quel port on est

Demande : « copie exactement le projet de base et adapte-le ». Vérifié avant de
répondre : **c'est déjà ce dépôt**. `go.sh` et `install-hyprland.sh` sont
identiques à l'octet à l'amont v1.70 ; seul `install-usb.sh` diffère, de 200
lignes, et ce sont les ajouts Omarchy. Il n'y avait donc rien à recopier — mais
en regardant ce qu'Arch fait et que je ne faisais pas, il restait deux choses.

### 1. Le port USB, tu

C'est **le** facteur de durée, et l'installeur n'en disait pas un mot : 4,5 Gio
en USB 2 se comptent en heures, en USB 3 en dizaines de minutes. Le noyau expose
la vitesse négociée dans `/sys`, elle est maintenant lue, dite, et c'est tout —
l'installeur ne choisit pas le port à ta place, mais tu ne peux pas corriger ce
qu'on ne te dit pas.

### 2. Un débit, pas seulement un total

`~33 MiB/s` à côté des MiB écrits. C'est le débit qui tombe à zéro qui veut dire
« bloqué » ; un total qui stagne ne distingue pas « lent » de « mort ».

Un défaut attrapé en écrivant : ma première formule était
`(used - last_used) * 60 / 15`, qui **multiplie par quatre** au lieu de diviser.
Mesuré, corrigé, et un test vérifie l'absence de la mauvaise forme dans le code
exécutable.

Un second, plus grave : `last_used` n'était pas initialisé avant la boucle, sous
`set -u`. C'est **exactement** la forme du bug « line 525: todo: unbound
variable » qui a coûté un run entier. Initialisé, et la simulation de trois
échantillons passe sans erreur.

120 tests (contre 118). Les deux nouveaux ont été vérifiés en réintroduisant
chaque défaut : ils échouent bien.

## Non publié — la clé est montée comme un disque, pas comme une clé jetable

Question posée : « pourquoi ça prend autant de temps alors qu'Arch, ça va
vite ? ». La réponse n'était pas « c'est mal codé ». Elle est mesurable :

```
mount "$part2" "$MNT"      # options du noyau : relatime, data=ordered, barrier=1
```

Sous ces options, chaque transaction de métadonnées est ordonnée puis émise
**derrière un flush de cache**, sur un périphérique dont la latence d'écriture
est le goulot. L'extraction crée **~40 000 fichiers** (30 000 dans la racine, le
reste via les paquets) : c'est le pénalité « beaucoup de petits fichiers », et
c'est **la vraie différence entre écrire une ISO et écrire une distribution**.

Une ISO est un fichier de 700 Mo écrit en séquentiel : rien à ordonner entre
métadonnées et données, donc rapide même sur une clé lente. Arch sur une clé, ce
sont 40 000 inodes, 40 000 entrées de répertoire, 40 000 mises à jour de blocs
de bitmap — chacun soumis à la même règle.

Pendant cette fenêtre la clé ne contient **rien qui vaille** : elle est écrite
une fois, par cet installeur, puis seulement lue. La cohérence après coupure
n'achète donc rien et coûte beaucoup. D'où :

```
mount -o noatime,nobarrier,data=writeback
```

avec repli sur les défauts si le noyau refuse, et un test qui vérifie les deux
sites de montage et le repli.

**Ce que je ne prétends pas** : le gain exact, en minutes ou en pourcentage. Il
n'y a pas d'USB 2 ici, et `mkfs.ext4` n'y est même pas installé. Ce qui est
certain, c'est que le chemin n'est plus soumis à une synchronisation par
transaction.

### Un correctif que j'ai écrit puis retiré

J'avais ajouté `CacheDir` en croyant éviter l'écriture double des paquets
(téléchargés *et* extraits sur la clé). Vérification faite : `CacheDir` vaut
déjà `/var/cache/pacman/pkg` par défaut, et **il n'empêche pas l'extraction**.
Zéro effet. Je l'ai retiré plutôt que de laisser du code qui ne fait rien tout en
ayant l'air de servir.

118 tests (contre 117).

## Non publié — un flush au lieu de deux

En regardant où passe le temps, un défaut net dans l'étape d'extraction :

```
bsdtar ...        # 2 h sur une USB 2
sync              # purge TOUT le cache d'écriture de la machine
mkdir ...; date > marqueur    # ecrit deux lignes
sync              # re-purge tout, pour deux lignes
```

`sync()` ne connaît pas de portée : il vide chaque page sale du système, y
compris celles de l'extraction qui sont **déjà** sur la clé. Le second appel
n'existe que pour deux lignes de marqueur, et sur une USB 2 il coûte le temps de
réécrire tout ce qui est encore en cache. Le marqueur est maintenant écrit
**avant** un seul flush, et `mark_done` toujours après.

L'ordre est verrouillé par un test : marqueur → `sync` → `mark_done`. Un
`mark_done` avant le flush ferait croire à une reprise réussie sur des données
qui ne sont pas encore sur la clé.

Ce que je n'affirme pas : le gain exact en minutes. Il n'y a pas d'USB 2 dans
l'environnement de développement, et `mkfs.ext4` n'y est même pas installé — donc
rien de tout cela n'est mesurable ici. Ce qui est certain, c'est que sur une
extraction de deux heures, 480 parcours complets de 30 000 fichiers et un flush
total ont disparu du chemin.

117 tests (contre 116).

## Non publié — le cache ne mourait à chaque fois

Vérification de ce qui est **réellement** intégrables, et de ce qui ne l'est pas.
Mon environnement ne joint que GitHub : `archlinuxarm.org`, `mirror.archlinuxarm.org`,
`pkgs.omarchy.org` et `git.kernel.org` répondent tous `000`. Il n'y a donc aucun
moyen d'obtenir les 800 Mo de racine ni les 181 paquets, et **les embarquer dans
le dépôt (3,6 Mo) n'est pas une question de choix** — c'est impossible d'ici.

### Le défaut trouvé en vérifiant, et il était de moi

Au tour précédent j'avais monté le cache pacman depuis
`$M/var/cache/pacman/pkg` — **sur la clé**. Or `--fresh` appelle `mkfs.ext4` sur
cette même partition : le cache était détruit à chaque reconstruction,
c'est-à-dire exactement dans le seul cas où il sert. Un cache qui ne survit pas
à la reconstruction ne sert qu'à réparer la clé qu'on vient de faire.

Il vit maintenant sur le **côté ChromeOS** :
`/var/tmp/tarkin-install/packages`, à côté de la racine qui survit déjà entre les
essais. Une variable exportée (`CMED_PKG_STORE`) la fait traverser `go.sh`, qui
lance `install-usb.sh` avec `env CONFIRM_ERASE=…` — l'environnement est conservé,
vérifié.

Limite écrite dans le README : un **redémarrage de ChromeOS** vide `/var/tmp`.
Le cache survit aux installations, pas à un reboot.

### Ce qui est déjà intégré, et ne se télécharge pas

- **Firmwares MT7925** : copiés depuis le `/lib/firmware` de ChromeOS. Le
  téléchargement depuis `git.kernel.org` n'est qu'un repli si un binaire manque.
- **Modules du noyau** : copiés depuis ChromeOS.
- **Racine ALARM** : utilisée telle quelle si le tarball est à côté de l'archive.
- **Clé Omarchy** : tirée du paquet `omarchy-keyring` quand les serveurs de
  clés sont injoignables.

### Ce qui restera toujours téléchargé

Les mises à jour publiées après la fabrication de l'archive. Une clé faite
aujourd'hui et reprise dans trois mois doit les récupérer — c'est le prix d'un
système à jour, et le présenter autrement serait mentir sur ce que fait
`pacman -Syu`.

116 tests (contre 115).

## Non publié — les téléchargements évités, pas embarqués

Demande : « le script télécharge plein de trucs, intègre-les dans les fichiers
pour que ça aille plus vite ». Le but — que ça aille plus vite — est atteint.
La méthode ne peut pas être « tout embarquer dans le dépôt », et voici pourquoi,
vérifié :

- la racine Arch Linux ARM pèse **~800 Mo** compressée ;
- les **181 paquets** d'Omarchy plus leurs dépendances aarch64, **1,5 à 2,5 Gio** ;
- le dépôt fait **3,6 Mo**, et l'environnement de développement ne peut même pas
  joindre les miroirs Arch (vérifié : `000` sur `archlinuxarm.org` et
  `mirror.archlinuxarm.org`). Il n'y a donc aucun moyen d'obtenir ces fichiers,
  ni de les livrer.

Ce qui est fait à la place, et qui supprime les téléchargements au lieu de les
accélérer :

### 1. La racine est déjà évitée — maintenant, sans manipulation

`go.sh` cherche `ArchLinuxARM-aarch64-latest.tar.gz` dans `/var/tmp` puis dans
les dossiers Téléchargements, mais **pas à côté de ses propres fichiers** — or
c'est là qu'on dépose une image pour « l'intégrer ». `install.sh` la copie
maintenant à l'endroit où `go.sh` la cherche déjà. Rien à changer dans
l'installeur de référence, et 800 Mo qui ne passent pas par le réseau.

### 2. Les bases de paquets ne sont plus retéléchargées

Un run fait plusieurs `pacman -Sy` (4b, la config de secours, les reprises de
l'étape 6). Un marqueur `/var/lib/omarchy-cmed/synced-at` note la dernière
réussite, et une reprise de moins de 30 minutes saute le rafraîchissement. Le
marqueur n'est écrit **qu'après** un `-Syy` réussi : un échec ne peut pas passer
pour un succès.

### 3. Les paquets ne sont plus retéléchargés à la 2ᵉ installation

`in_chroot` monte en `--bind` le `/var/cache/pacman/pkg` de la cible. pacman
réutilise un paquet déjà présent au lieu de le récupérer : **la deuxième clé ne
télécharge pas les 181 paquets.** C'est le plus gros du trafic.

Le montage n'est fait que si le dossier existe déjà (rien n'est créé sur un
système de fichiers que ce code n'a pas choisi d'écrire) et un échec n'est jamais
fatal — on retombe simplement sur le téléchargement.

### Ce qui n'est pas vérifié, et qui est écrit comme tel

Le montage n'a **pas pu être testé ici** : le bac à sable n'autorise pas
`mount`. La condition (`-d`) et le repli (`|| true`) le sont. Sur la machine,
c'est une ligne de plus dans le chroot de l'installeur de référence.

### Deux tests faux, corrigés

- Un test faisait de la chirurgie sur une chaîne puis vérifiait l'absence de ce
  qu'il venait de retirer : il ne pouvait pas échouer.
- L'autre filtrait les commentaires avant de chercher une apostrophe dans un
  bloc `bash -c '…'` — donc il était **aveugle au seul cas possible**. Une
  apostrophe dans un commentaire de ce bloc ferme le quote et casse le script ;
  c'est arrivé pendant ce tour (`ChromeOS's`), `bash -n` l'a dit. Le test lit
  maintenant le texte brut, et il a été vérifié en réintroduisant l'apostrophe :
  il échoue bien.

115 tests (contre 112).

## Non publié — le README repasse à la vérité

Vérification demandée : « le README est-il à jour ? » Il ne l'était pas. Neuf
erreurs, dont trois qui auraient induit en erreur sur le fonctionnement même.

- **« deux modifications » à l'installeur de base** → il y en a quatre, et deux
  ne viennent pas d'Omarchy mais des essais réels (le compteur d'extraction, le
  message dans le shell). Compté, pas estimé.
- **« tout le reste du fichier est celui de la v1.70, octet pour octet »** →
  faux, et vérifiable : `diff` avec l'amont fait 109 lignes sur 4 hunks. Le
  texte dit maintenant que c'est la *séquence d'amorçage* qui est intacte, ce
  qui est la vraie affirmation.
- **la ligne de progression** était décrite telle qu'elle existait avant le
  tour précédent (`… 1834 MiB, 12840 entries written`). Elle affiche
  `… 1834 MiB written, 2266 MiB left on the stick`, et le README explique
  pourquoi elle lit `df` et non l'arborescence.
- **111 tests** → 112 (deux endroits).
- **un bloc de commande dupliqué** (`sudo install-graphic.sh` deux fois de suite).
- **l'étape 4e manquait** dans le tableau : la sortie de `hyprland` du lot, qui
  est le correctif de durée du tour précédent.
- **les étapes 5 et 6** ne mentionnaient ni le retrait de `hyprland` du lot ni
  `alarm/hyprland`.
- Un commentaire de `20-session.sh` affirmait encore qu'« Arch Linux ARM ne
  publie pas hyprgraphics » : c'est désormais faux et c'est écrit ailleurs.

Vérifié après coup, contre le code et pas contre la prose : la ligne de
progression existe telle que décrite, le diff fait bien 109 lignes, les quatre
hunks correspondent, `alarm/hyprland` est dans le code, les 112 tests passent,
aucun lien interne n'est mort, et les six documents cités existent.

## Non publié — la durée : un seul lot, pas cent quatre-vingts

`hyprland` est le paquet n° 68 sur 181 de `omarchy-base.packages`, et l'étape 5
l'installait avec les autres. pacman résout une transaction de sync **en bloc** :
un seul membre dont la dépendance ne peut pas être satisfaite fait échouer la
préparation de **toute** la transaction.

C'est ce qui s'est passé. Le lot de 181 échouait à cause de `hyprland`, puis le
repli installait les 180 autres **un par un** : 180 téléchargements, 180
transactions, et un mur d'avertissements. Toute la durée de l'étape paquets était
là, et c'est indépendant du rapporteur corrigé au tour précédent.

`hyprland` quitte donc la liste du lot (`sed -i '/^hyprland$/d'`, correspondance
exacte : `hyprland-guiutils`, `hyprland-preview-share-picker`, `hyprpicker` et
`hyprsunset` restent). Les 180 autres s'installent en **une** transaction, et
`hyprland` est installé par l'étape 6, avec la vérification de soname et le
dépôt ALARM nommé.

Le projet de référence installe `hyprland` dans son lot uniquement parce que,
chez lui, il est résoluble — il n'a pas de section `[omarchy]`. Même résultat
ici, une transaction au lieu de cent quatre-vingts.

112 tests (contre 111).

## Non publié — Hyprland vient d'Arch Linux ARM

Les quatre derniers essais se sont battus contre la même erreur sans jamais
trouver sa cause. Elle est trouvée, et elle n'est pas là où je la cherchais.

### Le fait vérifié (archlinuxarm.org, 2026-12-09)

| paquet | version | déclare |
| --- | --- | --- |
| `hyprgraphics` (ALARM `extra`) | `0.8.0-1` | `libhyprgraphics.so=7-64` |
| `hyprland` (ALARM `extra`) | `0.57.2-4`, compilé le même jour | — |

**ALARM n'a jamais publié de soname `6`.** Le `hyprland` de la clé réclamait
`6-64`, donc il **ne venait pas d'ALARM** : il venait du dépôt Omarchy, qui
compile contre un `hyprgraphics` qu'il ne publie pas pour aarch64.

Je disais « deux dépôts distants sont en désaccord, rien à faire localement ».
C'était faux : ils ne sont pas deux à se disputer, c'est **Omarchy seul** qui
publie une paire incohérente. ALARM publie une paire cohérente. Il suffisait de
la prendre.

### Pourquoi la première tentative ne pouvait pas marcher

La version précédente demandait `pacman -S hyprland`, puis, en désespoir de
cause, une build **antérieure** d'Omarchy. Les deux sont dans le même dépôt
cassé : une build plus ancienne d'Omarchy reste compilée contre un
`hyprgraphics` qu'Omarchy ne publie pas.

Et `pacman -S hyprland` ne **peut pas** atteindre ALARM : `pacman.conf(5)` dit
que le premier dépôt l'emporte *« quel que soit le numéro de version »*, et
`[omarchy]` est en premier exprès.

### Le correctif

```
pacman -S alarm/hyprland    # le dépôt est nommé, l'ordre ne décide plus
```

« Nommer un dépôt explicitement fonctionne quel que soit son niveau `Usage` » —
c'est la garantie documentée, et c'est exactement ce que le projet de référence
obtient en n'ayant **aucune** section `[omarchy]` : chez lui, `pacman -S
hyprland` ne peut désigner qu'ALARM.

- `hyprland` est demandé **à ALARM en premier**, Omarchy en second recours.
- S'il est **déjà installé** avec la mauvaise soname, il est **remplacé** — la
  vraie réparation, puisque le réinstaller à l'identique ne peut rien changer.
- `install-graphic.sh` refait le contrôle (`pacman -Qi … Provides`, comparaison
  de sonames) : réparable **sur une clé déjà bootée**, sans rien reconstruire.
- Si ALARM n'offre pas `hyprland` dans les données de synchronisation, le message
  le dit au lieu de laisser croire à un problème local.

111 tests (contre 108), dont 3 qui verrouillent ce raisonnement : ALARM nommé
avant Omarchy, la réparation présente dans les trois copies du script, et
l'absence d'arithmétique sur les versions (c'est elle qui avait produit `0.51.-1`).

## Non publié — la boucle du GPU, et un rapporteur qui ralentissait tout

Douzième essai : **15 heures**, et « Hyprland is not installed » à nouveau.

### La boucle

`install-hyprland.sh` **compile** le shim EGL et deux sondes. Il vérifie donc ses
outils avant tout :

```
gcc is missing: sudo pacman -S gcc
```

`gcc`, `binutils`, `libglvnd`, `libdrm` ne sont **dans aucune liste de paquets**
d'Omarchy. Sur une clé qui ne les a jamais eus, l'étape GPU mourait à la
ligne 165, à chaque fois. Et la boucle est là : le userspace Mali est ce qui fait
dessiner Hyprland, et Hyprland est ce que `install-graphic.sh` lit pour décider
si le bureau existe. L'un manquait parce que l'autre manquait.

Ce n'était pas `/dev/mali0` : les notes du projet d'origine confirment que ce
noyau l'expose (KBase `r54p1-12eac0`).

- L'étape 6b installe désormais `gcc binutils libglvnd libdrm mesa` **avant**
  d'appeler le script.
- `install-graphic.sh` retente le userspace Mali **séparément et explicitement**,
  après l'étape des paquets — c'est la seconde chance, et elle ne demande pas de
  refaire la clé.

### Le rapporteur était le problème, pas la solution

Le compteur ajouté au tour précédent utilisait `du -sm` et `find | wc -l`
**toutes les 15 secondes** sur un arbre de 30 000 fichiers. Sur une clé USB 2 à
cache froid, c'est de l'ordre de plusieurs minutes d'E/S par échantillon, en
concurrence avec l'extraction qu'il est censé mesurer. **Un affichage de
progression ne doit pas être la raison pour laquelle tout est lent.**

Remplacé par `df -m`, qui lit le superbloc : O(1), sans parcours d'arborescence.
Un test interdit maintenant `du -sm` et `find "$MNT"` dans le code du rapporteur.

108 tests (contre 107).

## Non publié — la ligne 525, et le script qui installe le bureau

Onzième essai. La photo contient la ligne qui explique **tout** :

```
/var/lib/omarchy-cmed/payload/install-omarchy.sh: line 525: todo: unbound variable
```

`todo` est un **fichier** (`mktemp`), pas un tableau. L'écrire `${#todo[@]}`
sous `set -u` est une erreur, et elle a tué l'étape des paquets **juste après**
avoir affiché « 9 packages to install ». **Hyprland n'a donc jamais été
installé** — et `install-graphic.sh` avait raison de dire qu'il n'y en avait pas.

Mon erreur, et elle est nette : deux photos disaient « 9 packages to install »
puis plus rien, et j'ai cherché la cause dans les dépôts au lieu de lire la
sortie d'erreur qui était à l'écran.

**`/etc/pam.d/greetd` manquait aussi.** `omarchy-login` d'Omarchy commence par
`auth include greetd` — écrit pour une machine avec gestionnaire de connexion.
Il n'y en a pas ici, donc `greetd` n'était pas installé et l'`include` échouait.
Un `include` PAM de fichier absent est fatal : c'était l'écran noir suivant,
déjà en place.

**Et `install-graphic.sh`, comme demandé.** Sur la clé, dans `/usr/local/bin/`,
avec la même philosophie que `tarkin-desktop` du projet d'origine : un script
qu'on lance à la demande, qui installe Hyprland et le bureau d'Omarchy, et qui
rend le bureau par défaut au démarrage.

```sh
sudo install-graphic.sh            # installe et démarre sur le bureau
sudo install-graphic.sh --status   # ce qui démarre au boot
```

Il est dans les trois endroits où il doit être pour survivre : l'overlay (installé
sur la clé), `rootfs/` (copié par l'installeur) et le payload (conservé dans
`/var/lib/omarchy-cmed/payload`). Et la console l'annonce d'elle-même, dans le
premier shell que l'utilisateur ouvre.

107 tests (contre 104).

## Non publié — l'étape silencieuse

Dixième essai : **30 minutes bloqué sur « Extracting the Arch Linux ARM
rootfs... »**, avec rien d'autre à l'écran.

Ce n'est probablement pas un blocage. C'est l'étape la plus longue de
toutes : **4,5 Go et 30 000 fichiers écrits sur une clé USB**. Sur du USB 3
rapide, 25 minutes ; sur une clé USB 2 lente, **deux heures**. Rien ne le disait,
et l'instinct devant une étape muette est de débrancher la clé en pleine
écriture — la seule chose qui détruit vraiment l'installation.

- Une ligne toutes les 15 secondes : combien de Mo, combien d'entrées écrites.
  La réponse à « est-ce que ça bouge ? » est maintenant à l'écran.
- L'attente annoncée **avant** d'attendre, avec la fourchette réelle.
- Le code de sortie de `bsdtar` est vérifié : une extraction échouée continuait
  silencieusement et produisait une clé qui ne démarre pas.
- Le rapporteur est arrêté dans tous les cas, sinon l'installation se bloquait
  **après** l'extraction avec du texte qui continue de défiler.

Pour savoir, pendant que ça tourne, dans une autre fenêtre :

```sh
df -h /var/tmp/tarkin_alarm_root    # la taille doit augmenter
```

104 tests (contre 103).

## Non publié — réparer la base, répondre au prompt, et une erreur de ma part

Neuvième essai. La photo montre trois choses, dont une que j'avais mal lue.

**1. La base de paquets locale est corrompue.**

```
error: could not open file /var/lib/pacman/local/linux-firmware-nvidia-.../desc
```

Un dossier de paquet sans son `desc` est une écriture interrompue — une batterie
qui lâche sur un Chromebook suffit. pacman ne connaît plus la version de ce
paquet et **toute résolution suivante peut échouer** pour une raison sans rapport
avec ce qu'on installe. L'étape 4a retire ces entrées seules (celles qui ont
`files` mais pas `desc` : `files` est écrit après `desc`, donc sa présence prouve
que les fichiers sont là), et les paquets sont réinstallés ensuite.

**2. `--noconfirm` ne répond pas à « quel fournisseur ? ».**

```
:: There are 14 providers available for ttf-font:
Enter a number (default=1):
```

`--noconfirm` répond oui/non. Il ne peut pas choisir parmi 14 paquets, donc
pacman attendait sur un terminal qui est un fichier de log, et la transaction
échouait avec un message qui ressemble à un problème de dépendances. L'étape 4d
installe `noto-fonts` et `ttf-jetbrains-mono-nerd-basic` d'avance : le paquet
virtuel existe, la question ne se pose plus.

**3. Mon erreur : `hyprgraphics` existe.**

J'avais conclu qu'il n'avait aucune build aarch64. La photo dit
`hyprgraphics-0.8.0-1 is up to date -- skipping` : il est **installé**. Le
problème est une **version** — il fournit une soname différente de
`libhyprgraphics.so=6-64` qu'exige `hyprland`.

Un paquet manquant et une version trop ancienne se ressemblent dans la sortie de
pacman et demandent des conseils opposés. Le message regarde désormais ce qui est
installé avant de conclure, et `hyprland` tente une **version antérieure** du
dépôt (pas du cache pacman, qui est vide à ce moment) — une build plus ancienne
peut correspondre à l'`hyprgraphics` qui existe réellement.

103 tests (contre 100).

## Non publié — le bureau, d'abord et par défaut

L'exigence, dite depuis le début : **Hyprland installé et démarré tout seul, du
premier coup.** Trois endroits la contredisaient.

**1. `hyprland` pouvait être sauté.** Le filtre `pacman -Sp` de la version
précédente est juste pour la longue traîne — un greffon de barre de titre dont la
bibliothèque n'existe pas en aarch64 — et faux pour le paquet sans lequel la
machine n'a pas de bureau. `hyprland` est maintenant demandé **explicitement,
avant le méta-paquet**, et s'il ne peut pas être installé, le message est un
encadré que personne ne peut lire de travers.

**2. Sa mise à jour impossible n'est plus ignorée, elle est retenue.**
« cannot be **UPGRADED** » veut dire installé et fonctionnel. Le retenir, comme on
retient le noyau, garde ce qui marche et arrête de réessayer ce qui ne peut pas
marcher. Seules les mises à jour réellement cassées sont retenues, et la raison
est écrite dans `/etc/omarchy-cmed/held-desktop`.

**3. La session se décidait sur `omarchy`, pas sur Hyprland.** `omarchy` est un
méta-paquet dont le graphe est insatisfiable sur aarch64 — `hyprland` a besoin de
`libhyprgraphics`, qu'Arch Linux ARM ne publie pas — alors que **Hyprland
s'installe très bien** depuis le dépôt aarch64 d'Omarchy. Une clé avec un
compositeur parfaitement fonctionnel était donc envoyée sur la console. La
question est désormais « y a-t-il un compositeur », et rien d'autre.

100 tests (contre 97).

## Non publié — un paquet impossible est sauté, pas fatal

Huitième essai. La mise à jour système **a marché** : 158 paquets, `libhyprutils`
résolu, `hyprland` déjà installé. Il ne restait que `hyprgraphics`, et il ne
peut pas être résolu :

**Arch Linux ARM ne publie aucun paquet `hypr*`.** Vérifié : rien sous
`core/`, `extra/` ni `alarm/` dans `archlinuxarm/PKGBUILDs`. Omarchy construit
Hyprland contre une `hyprgraphics` qu'il ne publie pas lui-même. Ce n'est pas
réparable par un `-Syu`, et ce n'était pas dans le paquet qu'il fallait chercher.

Le projet d'origine avait déjà la réponse : sa fonction `installable()` teste
chaque paquet avec `pacman -Sp` et **saute** ceux dont les dépendances n'existent
pas sur l'architecture, au lieu de faire échouer l'ensemble.

- Les 9 paquets restants sont maintenant filtrés avant installation : 8 passent,
  1 est sauté et **nommé**, avec la raison.
- Le `-Syu` porte `--ignore` en plus de `IgnorePkg`, comme upstream : une
  réécriture de `pacman.conf` ne peut plus libérer le noyau en silence.
- `omarchy-cmed desktop` juge sur ce qui est **installé** (`Hyprland`), pas sur
  le code de sortie d'un script : une clé avec 158 paquets en place et un seul
  paquet impossible a un bureau, et le script disait le contraire.

97 tests (contre 95).

## Non publié — la mise à jour du système, que j'avais supprimée

Septième essai. La photo montre quatre lignes qui n'auraient pas dû exister.

```
warning: cannot resolve "libhyprgraphics.so=6-64", a dependency of "hyprland"
warning: cannot resolve "libhyprutils.so=9-64",    a dependency of "hyprland"
error: failed to prepare transaction (could not satisfy dependencies)
[-] the recovery console could not be installed: the stick would boot to a black screen.
```

**`libhyprutils` est la propre bibliothèque de Hyprland.** Si elle manque,
Hyprland a été compilé contre une version plus récente que celle de la clé.
Installer Hyprland ne peut pas régler ça : ce sont les *autres* paquets qui sont
trop vieux.

Le projet d'origine exécute `pacman -Syu` à cet endroit exact, dans la cible.
**Ce payload avait remplacé cette commande par une liste de paquets** — et la
mise à jour complète a donc silencieusement disparu. C'est ma régression, et
aucun test qui ne regardait que la liste ne pouvait la voir.

Trois corrections :

- **Étape 4b : `pacman -Syu`** avant la liste de paquets, une seule fois, avec un
  marqueur pour que la reprise ne la repaie pas (`--refresh` la force). Sûre :
  la retenue du noyau est déjà posée en étape 4 et vérifiée par `pacman-conf`,
  et `linux-firmware` est dedans — le Wi-Fi ne sera pas cassé.
- **Le secours, un paquet à la fois.** Neuf paquets dans une transaction : un
  seul insatisfiable et pacman refusait les neuf, `seatd` et `sudo` compris.
  « The stick would boot to a black screen » était imprimé sur une clé dont la
  console tenait à un `pacman -S seatd sudo`. Maintenant, `seatd`, `sudo` et les
  outils Wi-Fi passent **en premier**, et le message dit ce qui reste.
- **La cascade est expliquée, pas répétée.** Quatre cents lignes de « could not
  install » enterraient la cause. La première erreur affiche maintenant la sortie
  de pacman et nomme le remède.

95 tests (contre 93).

## Non publié — le userspace Mali, enfin installé

**La cause probable de l'écran noir, trouvée en lisant le projet d'origine.**
Son README dit « Hyprland on the Mali-G57 », et il a raison — mais par un
chemin que ce fork n'empruntait pas.

Le CM1406 a un GPU Mali-G57. Omarchy ne fournit **aucun userspace GPU aarch64**
pour ce chip. Le seul qui fonctionne sur cette carte est celui de ChromeOS :
`libmali` extrait de la partition ROOT-A, plus un petit shim EGL. C'est
`install-hyprland.sh` du projet d'origine qui le fabrique — et ce script était
**déjà sur la clé**, dans `/home/alarm/`, sans que rien ne l'appelle.

`cmed-omarchy-session` cherchait `/usr/local/bin/hyprland-mali` et ne le trouvait
jamais : un chemin qui ne pointe sur rien, le défaut récurrent de ce projet.

Désormais, l'étape 6b appelle `install-hyprland.sh --gpu-only --skip-gpu-test` :
le pilote, le lanceur et la sonde, rien d'autre. `--gpu-only` ne touche ni aux
paquets, ni à la configuration, ni à l'unité d'affichage — le bureau reste celui
d'Omarchy. Il lit `libmali` en lecture seule depuis ChromeOS, donc il fonctionne
depuis la clé, sans second ordinateur.

Si ChromeOS a été effacé, il n'y a plus rien à lire : c'est un avertissement,
pas un échec, et `omarchy-cmed gpu off` donne le rendu logiciel.

**Et la base passe en v1.70**, qui corrige quatre défauts vus pendant les essais :

- un verrou sur le premier démarrage (deux configurations simultanées corrompaient
  la base de paquets) ;
- une attente de `pypi.org` avant d'installer LIEF, avec `tarkin-dns` en secours ;
- une attente de l'horloge — un Chromebook n'a pas d'horloge sauvegardée, et une
  date fausse casse HTTPS ;
- une attente de `pacman` en cours plutôt que de démarrer par-dessus.

93 tests (contre 91).

## Non publié — un écran noir ne peut plus rester un écran noir

Sixième essai. Pendant l'installation, des dépendances ont manqué puis se sont
installées ; la clé a démarré. Le bureau a été installé, la machine
redémarrée — **écran noir**, sans aucun moyen d'en sortir.

C'est la pire issue possible sur cette machine : le noyau de ChromeOS n'a pas
de VT, donc Ctrl+Alt+F2 ne donne rien. Seul un redémarrage ramène la main, et
il ramène le même écran.

Quatre corrections, dans l'ordre de ce qu'elles empêchent :

- **Une minuterie rend la console.** 45 secondes après le démarrage, si
  `omarchy-desktop@` ne tourne pas, la console (cage + foot) est réactivée pour
  le démarrage suivant et la raison est écrite dans le journal. Demander la
  console n'est jamais annulé par cette minuterie.
- **La console est installée même quand le bureau réussit.** `cage` n'est dans
  aucune liste de paquets : il n'arrivait que par l'étape de secours, qui tourne
  avant que les dépôts soient de confiance. Quand elle a échoué et qu'`omarchy` a
  réussi ensuite, le bureau était activé sans rien derrière. C'était exactement
  la situation.
- **La session refuse de démarrer sans ses pièces.** Une unité qui démarre à
  moitié tourne dans le vide ; une unité qui échoue tout de suite dit pourquoi.
  Le fichier PAM `omarchy-login`, que l'unité nomme, est désormais fourni en
  secours par l'overlay au lieu de dépendre d'`omarchy-settings`.
- **Le journal survit au redémarrage.** `Storage=persistent` : jusqu'ici toutes
  les causes devaient être devinées à partir d'une photo, la machine ayant déjà
  oublié ce qui s'était passé.

Et `omarchy-cmed why` imprime la raison en une commande, avec la piste GPU
(`omarchy-cmed gpu off`) quand Hyprland dit ne pas pouvoir ouvrir de contexte
EGL.

90 tests (contre 86).

## Non publié — installer le bureau depuis la clé

**La clé démarre.** Cinquième photo de la machine : console active, seatd avec
`SEATD_VTBOUND=0`, `IgnorePkg` bien vu par pacman, shell sur `asus-cm1406`. Le
démarrage n'a plus besoin d'être touché.

Ce qui manquait : **rien sur la clé ne permettait d'installer Omarchy**. Les
listes de paquets vivaient uniquement dans l'installeur, sur le Chromebook ;
`omarchy-cmed omarchy` sert à remonter le disque interne, pas à installer un
bureau. La clé bootait donc sur un terminal, sans recours.

- **`omarchy-cmed desktop`** installe Omarchy sur la clé, sans la refaire. Il
  réutilise le payload que l'installeur a laissé, donc les listes et les
  gabarits pacman sont ceux de cette version exacte. Il rend ensuite la session
  Omarchy par défaut et propose de redémarrer. La console continue de
  fonctionner pendant toute l'opération.
- **Le payload est conservé** dans `/var/lib/omarchy-cmed/payload` : `/var/tmp`
  est nettoyé par systemd au bout de 30 jours, et « installer le bureau plus
  tard » est précisément une opération à un mois d'intervalle.
- Un test vérifie que le script du payload et celui de l'overlay sont
  **identiques** : une copie qui diverge est une promesse qui ne tient pas.

86 tests (contre 85).

## Non publié — IgnorePkg ignoré, et un échec d'Hyprland qui emportait tout

Cinquième essai réel. **Les paquets s'installent enfin** (« omarchy-settings
installed » sur la photo), donc la clé, les miroirs et le réseau sont réglés.
Deux défauts restants, tous deux sérieux.

### La protection du noyau ne s'appliquait pas

```
warning: config file /etc/pacman.conf, line 34: directive 'IgnorePkg' in section 'alarm' not recognized.
```

`IgnorePkg` était ajouté **à la fin** de `pacman.conf`, donc dans la section
`[alarm]` — la dernière — où pacman ne l'accepte pas. Conséquence : la retenue
du noyau ChromeOS **n'était pas active**, et un `pacman -Syu` ultérieur aurait
pu le remplacer, ce qui casse le démarrage de la clé. La clé est maintenant
écrite dans `[options]` (fonction `conf_set_option`, idempotente), et le script
lit la réponse de pacman lui-même (`pacman-conf IgnorePkg`) au lieu de croire
que le fichier suffit.

### Un paquet manquant emportait toute l'installation

```
warning: cannot resolve "libhyprgraphics.so=6-64", a dependency of "hyprland"
warning: cannot resolve "hyprland", a dependency of "omarchy"
error: failed to prepare transaction (could not satisfy dependencies)
```

`hyprgraphics` n'est pas résolu par les dépôts de cette clé. `omarchy` en
dépend par `hyprland`, donc les deux ont échoué — et un `die` arrêtait tout.
Résultat : ni bureau, ni console de secours. Une machine avec un Hyprland cassé
mais un terminal qui marche se répare en cinq minutes ; un écran noir, non.

Désormais :

- l'échec de `omarchy` n'arrête plus rien, il est expliqué à l'écran avec les
  lignes de pacman et la piste à suivre ;
- le secours est **retenté** une seconde fois à ce moment-là, quand le réseau
  et le trousseau sont prouvés par plusieurs centaines de paquets déjà installés ;
- si `omarchy` est absent, c'est **`omarchy-console@`** qui est activée et non
  `omarchy-desktop@` : activer une unité dont l'`ExecStart` n'existe pas donne
  exactement l'écran noir qu'on cherche à éviter.

85 tests (contre 82).

## Non publié — le certificat TLS, et un secours qui dépendait du problème

Quatrième essai réel. **La clé Omarchy est maintenant acceptée** (« Omarchy's key
is trusted », sur la photo) : cette partie est réglée. Le blocage a changé de
nature.

```
error: failed retrieving file 'core.db' from mirror.archlinuxarm.org
       : SSL: no alternative certificate subject name matches target hostname
error: failed retrieving file 'core.db' from eu.mirror.archlinuxarm.org
       : Could not resolve host: eu.mirror.archlinuxarm.org
```

Deux choses, sur la même ligne :

- **Le certificat servi pour `mirror.archlinuxarm.org` ne couvre pas ce nom**
  dans cet environnement. La preuve que ce n'est pas une erreur de ma part :
  l'installeur de référence, lui, teste la connectivité en **HTTP**
  (`curl http://mirror.archlinuxarm.org/aarch64/core/core.db`) et jamais en
  HTTPS. Les miroirs sont donc en HTTP, comme dans la base. Rien n'est perdu :
  Arch Linux ARM ne signe pas ses bases de dépôt, elles étaient déjà acceptées
  sans authentification en HTTPS ; ce sont les signatures de **paquets** qui
  protègent l'installation, et elles restent vérifiées.
- **`eu.mirror.archlinuxarm.org` n'existe pas** (il a été ajouté par moi, sans
  vérification). Il est retiré, et le miroir est désormais un seul hôte, celui
  que l'installeur de référence utilise réellement.

### Le secours dépendait de ce qui était cassé

Le terminal de secours avait déjà sa propre configuration pacman, mais elle
faisait encore `Include /etc/pacman.d/mirrorlist` — c'est-à-dire exactement les
hôtes qui venaient d'échouer. Un secours qui dépend de la panne n'est pas un
secours. Il a maintenant son propre `mirrorlist`, en HTTP, et ne partage plus
rien avec le chemin principal.

### Les erreurs disent maintenant pourquoi

`pacman -Sy` et l'installation du secours affichent les dernières lignes de
pacman à l'écran. C'est ce qui manquait : la ligne utile (« SSL: no alternative
certificate subject name matches ») n'était que dans le journal, et il fallait
un second voyage jusqu'à la machine pour la lire.

82 tests (contre 81). Le nouveau vérifie que nos miroirs sont **exactement**
celui que l'installeur de référence teste lui-même.

## Non publié — la clé Omarchy, le miroir IPv6, et le secours

Troisième essai réel. On arrive enfin jusqu'à pacman. Trois défauts, tous dans la
même zone : la confiance entre pacman et les dépôts.

### La clé Omarchy était signée après l'avoir utilisée

```
error: omarchy-keyring: signature from "Omarchy (pkgs@omarchy.org)" is unknown trust
error: File .../omarchy-keyring-...pkg.tar.zst is corrupted (invalid or corrupted package (PGP signature))
Do you want to delete it? [Y/n] error: failed to commit transaction
```

`pacman-key --lsign-key` arrivait **après** `pacman -S omarchy-keyring` : la
transaction qui devait apporter la clé était celle qui en avait besoin. La clé
est maintenant obtenue et signée **avant** toute lecture d'un paquet Omarchy,
par deux chemins indépendants de pacman (le fichier `.gpg` livré dans
`omarchy-keyring`, lu depuis la liste du dépôt ou sa base ; puis un serveur de
clés). `pacman -Sw` ne pouvait pas servir : il refuse de télécharger un paquet
qu'il ne peut pas vérifier — exactement le problème.

### Le miroir Arch Linux ARM ne résolvait pas

```
error: failed retrieving file 'core.db' from arm-stable-mirror.omarchy.org
       : Could not resolve host: arm-stable-mirror.omarchy.org
```

Ce nom ne publie que des adresses **IPv6** ; le Wi-Fi de ChromeOS ne route pas
forcément l'IPv6, d'où « could not resolve host » sur la machine alors que le
même nom résout ailleurs. Le miroir est maintenant celui d'Arch Linux ARM
(`mirror.archlinuxarm.org`), qui publie les deux familles d'adresses et que
l'installeur de référence utilise déjà pour la rootfs.

### Le secours échouait à cause du dépôt Omarchy

Le terminal de secours s'installe en premier — mais sa transaction passait
encore par `/etc/pacman.conf`, qui contient le dépôt Omarchy. Comme sa clé
n'était pas fiable, **rien** ne s'installait : ni `seatd`, ni `cage`, ni `foot`,
ni le Wi-Fi. Le secours utilise maintenant sa propre configuration pacman, avec
Arch Linux ARM seul, et ne dépend plus d'Omarchy.

81 tests (contre 78).

## Non publié — trois chemins qui ne désignaient rien

Deuxième essai réel sur le CM1406. La clé a été partitionnée, formatée, la rootfs
extraite, puis :

```
install: cannot stat '.../omarchy-cmed-payload/templates/mirrorlist-stable'
[-] The Omarchy install failed
```

et, en mode overlay, `00-preflight` a échoué avant tout contrôle :

```
/vart/tmp/omarchy-cm1406-main/install/lib/common.sh: No such file or directory
```

Trois causes, toutes de la même famille — un chemin qui ne désigne rien, et rien
pour le vérifier :

- **`install-omarchy.sh` cherchait `templates/mirrorlist-stable`** alors que le
  payload range ces fichiers dans `templates/aarch64/`. Mon remplacement de
  chemin, à l'étape précédente, n'avait pas été appliqué (échappement) — et
  aucun test ne comparait le chemin écrit au chemin réel.
- **Les neuf étapes de l'overlay calculaient la racine du dépôt à `../..`**, ce
  qui donne `install/`, où il n'y a pas de `lib/`. Aucune étape n'avait donc
  jamais pu démarrer : elle mourait à la première ligne de `source`.
- **Rien n'était installé quand Omarchy échouait.** L'installeur écrivait quand
  même le noyau signé, donc la clé démarrait — vers un écran noir, sans seatd,
  sans cage, sans foot, sans Wi-Fi (`seatd.service` et
  `wpa_supplicant@.service` introuvables sur la photo). Le terminal de secours
  s'installe maintenant **avant** tout ce qui peut échouer, depuis Arch Linux
  ARM, indépendamment des dépôts Omarchy.

### Tests

78 (contre 76). Les deux nouveaux résolvent les chemins au lieu de lire des
chaînes :

- chaque étape doit trouver `lib/common.sh` en partant de son propre
  répertoire ;
- chaque fichier que `install-omarchy.sh` nomme — avec `$CHANNEL` résolu — doit
  exister dans le payload.

## Non publié — les deux défauts du premier essai réel

Le premier lancement sur un vrai CM1406 a écrit la table de partitions, le
système de fichiers et la rootfs (jusque-là tout allait bien), puis s'est arrêté
à l'installation de la configuration Tarkin. Deux causes, toutes deux dans ce
dépôt :

- **`vendor/` était incomplet.** J'y avais copié `install/` et `scripts/`, mais
  ni `rootfs/` — les 50 fichiers de configuration propres au CM1406 (touchpad,
  audio, seatd, bootcheck, console) — ni les `install-*.sh` que l'installeur
  appelle. D'où `cp: cannot stat '/var/tmp/.../rootfs/.': No such file or
  directory`, et l'arrêt immédiat. `rootfs/` est maintenant là, et un test
  vérifie que **chaque** `$REPO_ROOT/...` que l'installeur nomme existe dans la
  version publiée.
- **`run-overlay.sh` n'a jamais pu exécuter une seule étape.** Il appelait
  `ls $step_script "$step"`, alors que `step_script` est une **fonction** : sous
  `set -u`, cela donne `step_script: unbound variable`. Et même corrigé, le
  motif était `%s-*.sh` (donc `00-preflight-*.sh`) alors que les fichiers
  s'appellent `00-preflight.sh` : toutes les étapes étaient « manquantes ».
  C'est corrigé, et les neuf étapes sont résolues une par une dans le test.

Ces deux erreurs ne pouvaient apparaître qu'à l'exécution : elles sont
maintenant couvertes, parce qu'un test qui ne fait que lire des fichiers ne
voit pas qu'un chemin ne correspond à rien.

76 tests (contre 73).

## v0.1.0 — première version publiable

Rien de tout cela n'a encore été exécuté sur un CM1406 : voir la section « État »
du README. C'est la version à mettre au point, pas une version stable.

### Corrigé après relecture du script de clonage

Cinq défauts qui auraient empêché le clone de démarrer, plus une affirmation
fausse dans la documentation :

- `KERN-C`/`ROOT-C` étaient cherchés avec `blkid -L` (label de **système de
  fichiers**). Une partition noyau n'a pas de système de fichiers : la recherche
  ne trouvait rien. Désormais par `PARTLABEL`.
- `KERN-C` était marqué **réussi avant le premier démarrage**, ce qui supprime
  le repli du firmware : un clone qui ne démarre pas laissait un écran noir
  sans retour. Désormais `-S 0 -T 1`, et c'est `boot-good` qui le marque.
- La priorité de `KERN-C` valait « KERN-A + 1 », ce qui **égale** la priorité de
  `KERN-B` sur un ChromeOS à jour : ce n'était pas un ordre de démarrage.
  Désormais au-dessus de tous les emplacements.
- Le nouveau `fstab` adressait `/` par `LABEL=OMARCHY`, unique seulement tant
  qu'il n'existe qu'une copie sur la machine. Désormais par `PARTUUID`.
- Rien n'arrêtait une copie plus grosse que `ROOT-C` : `rsync` échouait à
  mi-chemin et le clone était inutilisable. L'espace est mesuré avant d'écrire.
- La doc promettait que ChromeOS restait « sélectionnable au menu du firmware ».
  Il n'y a pas de menu de ce genre. `omarchy-cmed chromeos` a été ajouté, et il
  refuse quand `KERN-C` est le seul emplacement amorçable.

### Corrigé après un second audit, fichier par fichier

Six défauts de plus, dont trois qui auraient cassé le clone sur la machine :

- **`boot-good` ne trouvait jamais `KERN-C`.** Il utilisait encore `blkid -L`
  sur une partition noyau (donc sans système de fichiers) : la recherche
  échouait, le script sortait en silence avec le code 0, et `KERN-C` n'était
  jamais marqué réussi. Il perdait son unique essai et le firmware revenait à
  ChromeOS **au deuxième démarrage**. Désormais par `PARTLABEL`, et vérifié par
  un test qui exécute la fonction sur un disque simulé.
- **`--erase-chromeos` gardait les numéros de partition de l'ancienne table.**
  `kern_c_no` valait 6 (position de `KERN-C` sur un disque ChromeOS) ; après la
  reconstruction, `KERN-C` est la partition 1. Le `cgpt add` final aurait donc
  réglé l'ordre de démarrage sur une partition qui n'est plus le noyau. Les
  numéros sont maintenant relus dans la table reconstruite, et leur adjacence
  revérifiée.
- **Le clone ne recevait pas l'unité `boot-good`.** `cmed-install-emmc` la
  copiait depuis `/usr/local/libexec/omarchy-cmed/boot-good.service`, où elle
  n'existe pas (elle est dans `/etc/systemd/system`). Le disque interne se
  serait donc installé **sans** le mécanisme qui empêche le retour à ChromeOS.
- **Le plan affirmait « le disque n'est pas repartitionné » même avec
  `--erase-chromeos`**, et l'écran final promettait encore « retour à ChromeOS »
  après l'avoir effacé. Les deux textes distinguent maintenant les deux modes.
- **L'utilisateur n'était pas garanti d'être dans le groupe `seat`.** `seatd`
  ne donne le siège qu'aux membres de ce groupe ; rien dans Omarchy 4.6.0 ne
  l'accorde (l'installeur de base le fait, lui). Sans lui, Hyprland démarre et
  meurt sur « could not open seat », ce qui ressemble exactement à une panne
  GPU. L'étape 06 le vérifie et corrige, l'étape 08 échoue si ce n'est pas le
  cas.
- **`crossystem dev_boot_signed_only=0` n'était pas reposé** par
  `cmed-install-emmc` (seule l'étape 05 le faisait, pour la clé). C'est un
  réglage global du firmware : s'il avait été refusé, `KERN-C` ne serait jamais
  essayé. Il est maintenant posé, relu, et signalé s'il ne vaut pas 0.

### Corrigé après le premier essai sur la machine

Deux défauts que seule une exécution réelle pouvait révéler.

- **`install.sh --fresh` mourait avant de toucher la clé**, avec
  `[-] Unknown argument: /dev/sda`. La cause : l'installeur de base n'accepte
  pas le disque en argument. Son `go.sh` liste les clés USB, demande laquelle
  effacer, puis ajoute lui-même `$DEV` en lançant `install-usb.sh` ; en le
  passant aussi, `install-usb.sh` voyait deux disques et refusait. `--fresh`
  n'est pas une option de `go.sh` non plus : il n'est plus transmis, et
  `install.sh` prévient qu'il faut répondre `n` si une reprise est proposée.
- **Une clé « éjectée » mais encore tenue ouverte était acceptée.** ChromeOS
  garde `/dev/sda2` ouvert (processus 4106, « has a file open ») après
  l'éjection dans l'app Fichiers : le contrôle ne regardait que les montages.
  Il interroge maintenant `fuser` et nomme le processus fautif.

### Aligné sur `boot-arch-linux-on-CM1406` après comparaison ligne à ligne

Comparaison avec le projet de référence, dont les scripts encodent ce que le
firmware fait réellement (ils ont été écrits contre la machine). Quatre
corrections, dont une qui contredisait leur règle explicite.

- **`KERN-C` était écrit `-S 0 -T 1`.** Le `repair-boot.sh` de référence dit
  noir sur blanc ce que le firmware fait d'un tel emplacement : « successful=0
  (tries=N): every boot uses up a try, then the stick stops booting ». Autrement
  dit, le clone démarre **une fois** puis cesse de démarrer — l'inverse du repli
  automatique que le commentaire prétendait obtenir. Leurs slots ChromeOS
  portent `-S 1 -T 1 -P 15`, et c'est cet état qui est normal. `KERN-C` est donc
  maintenant écrit `-S 1 -T 1`, et `boot-good` devient un filet de sécurité qui
  réaffirme l'état au lieu d'être le seul mécanisme.
- **`omarchy-cmed omarchy` ajouté.** Revenir à Omarchy après
  `omarchy-cmed chromeos` demandait de relancer `cmed-install-emmc --copy`,
  c'est-à-dire de recopier tout un système de fichiers pour changer une
  priorité. C'est maintenant une seule commande, avec la vérification que le
  noyau est toujours signable avant de le remettre en tête.
- **Les signatures fantômes ne sont plus laissées en place.** `sgdisk --zap-all`
  efface les GPT primaire et de secours mais pas les anciennes signatures de
  système de fichiers là où les nouvelles partitions seront : `blkid` peut alors
  voir un système de fichiers fantôme sur le `KERN-C` fraîchement créé. La
  référence zérote ces plages à la main ; `--erase-chromeos` le fait maintenant
  aussi, avant d'effacer la table.
- **Détection des drapeaux firmware alignée.** Le projet de référence demande à
  `crossystem` quels drapeaux il connaît (`dev_boot_external` sur firmware
  récent, `dev_boot_usb` sur l'ancien) et pose tous ceux qui existent ; le mien
  supposait `dev_boot_usb` et ne testait l'autre qu'en cas d'échec. Testé avec
  les deux firmwares simulés.
- **Contrôle du firmware Wi-Fi et du touchpad** ajouté à l'étape 08 : ce sont
  les deux pièces qui viennent de l'arbre ChromeOS et non d'un paquet, donc les
  deux qui peuvent manquer sans que rien ne le dise.


### Ce qui fonctionne, par conception et par test

- **`cmed-install-emmc`** : le second temps, depuis la clé. Copie son noyau
  dans `KERN-C`, formate `ROOT-C` et y copie le système, arme `KERN-C` avec
  **un seul essai** (un clone qui ne démarre pas retombe sur ChromeOS tout
  seul), puis `omarchy-cmed-boot-good` le marque réussi une fois Omarchy
  debout. Ne repartitionne jamais. Sur un disque d'origine, `ROOT-C` fait
  0 secteur : le script s'arrête et donne les chiffres, la découpe de `STATE`
  est décrite dans `docs/INTERNE.md`, pas automatisée.
- **`cmed-install-emmc --erase-chromeos`** : efface ChromeOS et donne tout le
  disque à Omarchy (table reconstruite : `KERN-C` 64 Mio en partition 1,
  `ROOT-C` tout le reste ; ancienne table sauvegardée avant, confirmation
  `ERASE`). C'est le mode « Omarchy remplace ChromeOS » ; sans lui, ChromeOS
  reste sur le disque.
- **`omarchy-cmed chromeos`** : remet ChromeOS en tête du démarrage depuis
  Omarchy (il n'y a pas de choix de noyau à l'écran développeur).
- **`install.sh`** : une commande depuis la VT2 de ChromeOS. Choisit tout seul
  entre « clé déjà fabriquée » (overlay seul) et `--fresh` (installeur de base
  épinglé puis overlay). `--list`, `--dry-run`, `--base`, `--overlay`,
  `--help`. Pass-through des arguments vers l'installeur de base.
- **`run-overlay.sh`** : 9 étapes idempotentes et reprenables, état dans
  `/var/tmp/omarchy-cmed/`, confirmation tapée avant la première écriture,
  bannière finale qui renvoie au guide de récupération.
- **Paquets** : dépôt `stable/aarch64` d'Omarchy (le canal que son installeur ARM
  choisit ; `CMED_OMARCHY_CHANNEL=rc|edge` pour un autre) et son trousseau, gabarits
  pacman aarch64 d'Omarchy verbatim, listes figées avec empreintes, jeu calculé
  comme `omarchy-pkg-defaults aarch64` (base + aarch64 − x86_64-only), gestion
  des échecs paquet par paquet, `db.lck` récupéré, journal complet.
- **Configuration système** : `omarchy apply system --first-install` exécuté
  dans la clé, avec `/sys` et `/proc` de l'appareil ; `/etc/skel` d'Omarchy
  rejoué sur l'utilisateur ; migrations marquées faites.
- **Démarrage** : noyau ChromeOS re-signé avec `futility` et les clefs de
  développement, seule la ligne de commande change (ajout de
  `systemd.unified_cgroup_hierarchy=1`), image d'origine conservée sur la clé,
  vérification par relecture et par `futility vbutil_kernel --verify`,
  `crossystem dev_boot_usb=1 dev_boot_signed_only=0` vérifié.
- **Session** : `omarchy-desktop@<utilisateur>.service` (`PAMName=login`,
  `XDG_SEAT=seat0`, `uwsm start -g -1 -e -D Hyprland hyprland.desktop`,
  `Restart=always`), `seatd` avec `SEATD_VTBOUND=0`, wrapper qui choisit le
  chemin GPU à chaque démarrage (`hyprland-mali` → libmali+shim → llvmpipe) et
  signale une ligne par démarrage dans le journal.
- **Secours** : `omarchy-console@<utilisateur>.service` (cage + foot, pixman),
  désactivée, conflit réciproque avec la session ; `tarkin-display` redirigé
  vers `omarchy-cmed display` ; suite de diagnostic de l'installeur de base
  intacte ; guide de récupération recopié sur la clé.
- **`omarchy-cmed`** : `status`, `doctor`, `display desktop|console`,
  `gpu auto|off`, `hold show|set`, `update [--allow-kernel]`.
- **`tests/`** : 62 tests sans matériel — syntaxe de tous les scripts, noms de
  partitions, détection USB sur un faux `/sys`, fichier d'état (permissions,
  suppression, reprise), sélection de l'utilisateur, analyse d'arguments
  d'`install.sh`, cohérence de la release (fichiers installés, unités,
  empreintes, listes), et la règle du jeu aarch64.

### Installation sur le disque interne (nouveau)

- **`cmed-install-emmc`**, livré sur la clé : clone la clé sur le disque interne
  à la place de ChromeOS, depuis la clé. Même méthode que le port Lenovo sur la
  même puce : `KERN-C` reçoit l'image noyau de la clé, `ROOT-C` (les ~100 Gio
  libres d'un disque ChromeOS) reçoit une copie ext4 du système, l'ordre de
  démarrage est mis à jour. **Aucun repartitionnage** : ChromeOS reste sur le
  disque, sélectionnable au menu du firmware, et l'image de récupération
  ChromeOS reste une voie de retour valide.
- `omarchy-cmed-boot-good.service` : marque `KERN-C` « réussi » une fois le
  système réellement démarré, sinon le firmware ChromeOS finit par retomber sur
  ChromeOS. Il ne fait rien quand on tourne depuis la clé.
- La clé embarque désormais `rsync`, `e2fsprogs` et `vboot-utils` (donc `cgpt`),
  sans quoi elle ne peut pas se cloner.
- `docs/INTERNE.md` dit ce qui est certain, ce qui ne l'est pas (le firmware du
  CM1406 acceptera-t-il `KERN-C` sur son eMMC ?) et comment revenir en arrière.

### Décisions notables de cette version

- **Pas de fabrication de clé depuis un PC.** Une première tentative
  (`scripts/make-stick.sh` + `lib/chroot.sh`, qemu-aarch64 + devkeys) a été
  écrite puis retirée : sans les clefs de développement et le noyau ChromeOS de
  l'appareil, elle ne pouvait pas produire une clé qui démarre. La voie PC est
  documentée comme ce qu'elle est : faire tourner l'installeur de base depuis un
  PC, pas l'overlay.
- **Pas de correctif des fichiers d'Omarchy.** Tout ce qui est spécifique à la
  machine est une unité systemd, un fichier dans `/etc/omarchy-cmed/`, ou un
  fichier utilisateur créé seulement s'il n'existe pas.
- **Le noyau ne bouge pas.** `IgnorePkg` est écrit par l'overlay et vérifié à
  chaque fabrication.
- **`--no-desktop` vers l'installeur de base** : son Hyprland et son premier
  démarrage ne sont pas installés, puisque l'overlay apporte Omarchy.

### Corrigé pendant la mise au point de la v0.1.0

- **Les paquets `omarchy` et `omarchy-settings` n'étaient jamais installés.**
  Les listes de paquets d'Omarchy sont le jeu de la *machine* : les deux
  paquets qui portent Omarchy n'y figurent pas, une ISO les cuit dans son image.
  Sans eux la clé aurait eu Hyprland et les dépendances, mais aucune commande
  `omarchy`, pas de `/usr/share/omarchy`, pas de `/etc/skel` — et toutes les
  étapes suivantes seraient tombées sur quelque chose qui *paraissait* installé.
  L'étape 03 les installe maintenant explicitement, puis vérifie que
  `/usr/bin/omarchy`, `/usr/share/omarchy` et `/etc/skel/.config/hypr` existent
  vraiment. Un test interdit la régression.
- **La session utilisait `PAMName=login`** au lieu du service PAM d'Omarchy,
  `/etc/pam.d/omarchy-login` (fourni par `omarchy-settings`), qui pose
  `XDG_SESSION_TYPE=wayland` et `XDG_SESSION_DESKTOP` avant `pam_systemd` :
  sans cela logind enregistre une session `tty` et lit son état d'inactivité sur
  un VT qui n'existe pas sur ce noyau. C'est aussi le service que greetd
  utiliserait.

- `02-pacman` utilisait `"${run[@]}"` sans jamais définir `run` : sous
  `set -u`, l'étape aurait échoué à sa première commande. Un `cmed_target_run`
  unique dans `lib/packages.sh` remplace désormais les quatre copies de la
  logique arch-chroot/chroot, et un test vérifie qu'aucune étape n'utilise
  `run` sans l'initialiser.
- `versions.env` déclarait `CM1406_BASE_VERSION` alors que le code lit
  `CMED_BASE_VERSION` : l'installeur aurait téléchargé l'archive d'une version
  vide. Renommé.
- Les listes de paquets venaient d'un clone HEAD d'Omarchy, pas du tag : quatre
  paquets d'écart avec la v4.6.0. Ressynchronisées depuis le tag, et
  `scripts/sync-omarchy-lists.sh` refuse maintenant tout commit autre que celui
  de `CMED_OMARCHY_VERSION`.
- Le canal pacman est celui d'Omarchy pour aarch64 (stable), pas edge : sinon le
  premier `omarchy apply system` basculait silencieusement la clé de canal.
  Les trois canaux sont livrés verbatim.
- La retenue du noyau est écrite **après** `omarchy apply system`, qui réécrit
  `pacman.conf` depuis son propre gabarit et effaçait l'`IgnorePkg`. Elle est
  vérifiée par `pacman-conf`, pas en lisant le fichier.
- `systemd` et `glibc` ne sont plus refusés par la liste de l'overlay : ils ne
  viennent pas d'Omarchy, et les geler aurait privé la clé de mises à jour de
  sécurité.
- `omarchy-cmed gpu off` n'avait aucun effet (le marqueur n'était jamais lu) ;
  il est maintenant lu par la session, et `status`/`doctor` en tiennent compte.
- La console de secours ne dépend plus du script de l'installeur de base ni de
  `TARKIN_SESSION` : elle a le sien, `omarchy-console@<utilisateur>`.
- `--list` fonctionne sans root, comme il doit : c'est la première commande
  qu'on lance quand rien ne va.

### Connu, non résolu

- Aucune exécution complète sur matériel réel n'est consignée ici.
- Le décodage vidéo matériel n'est pas mis en place pour ce noyau.
- Pas d'écran externe (pas de sortie active dans `chromeos-6.6` sur cette
  carte).
- La veille reste celle du noyau ChromeOS.
- `omarchy update` peut échouer à sa vérification de démarrage
  (`omarchy-update-boot`), qui ne connaît pas cette chaîne de démarrage ; c'est
  sans effet sur la clé, la partition noyau n'étant gérée par aucun paquet.
