# Installer Omarchy sur le disque interne

Deux moitiés, dans cet ordre :

1. **Depuis ChromeOS (VT2)** : `install.sh` met Omarchy complet sur la clé USB.
2. **Depuis la clé** : `sudo cmed-install-emmc --copy` met Omarchy sur le disque
   interne. La machine démarre ensuite sur Omarchy, sans clé.

La clé reste un système de secours complet : c'est elle qui vous sauve si le
disque interne ne démarre plus.

## Deux façons d'occuper le disque, et une seule qui efface ChromeOS

| | Sans option (défaut) | Avec `--erase-chromeos` |
|---|---|---|
| `KERN-C` / `ROOT-C` | écrits dedans, table intacte | la table est **reconstruite** |
| `ROOT-C` | reste la taille qu'elle a | prend **tout le reste du disque** |
| ChromeOS | reste sur le disque, ne démarre plus | **effacé**, plus rien à démarrer |
| Retour à ChromeOS | `omarchy-cmed chromeos` | image de récupération officielle |
| Répartition | aucune | oui, avec la table sauvegardée avant |

Le défaut est prudent : il n'écrit que dans deux partitions existantes. Sur un
disque **d'origine**, elles font 0 secteur et il ne peut donc rien faire — voir
« La question de l'espace ». `--erase-chromeos` est la voie qui donne vraiment le
disque à Omarchy, et c'est celle qui correspond à « remplacer ChromeOS ».

## Ce que fait `cmed-install-emmc`

**Avec `--erase-chromeos`**, d'abord, et avant toute copie :

1. sauvegarde de la table actuelle (`sgdisk --backup`, `cgpt show`) sur la clé
   puis dans le clone ;
2. reconstruction : `KERN-C` (64 Mio, type noyau ChromeOS) en partition 1,
   `ROOT-C` (tout le reste, type données Linux) en partition 2, alignées 1 Mio ;
3. la demande de confirmation est différente : il faut taper **`ERASE`**, pas
   `YES`.

Puis, dans les deux modes :

4. copie l'image noyau de la clé dans `KERN-C` et la vérifie avec `futility` ;
5. formate `ROOT-C` en **ext4** — pas btrfs : le noyau ChromeOS n'a pas
   d'initramfs et monte `/` avec son pilote ext4 compilé en dur ;
6. copie le système en cours (`rsync -aHAX`, sans `/proc`, `/sys`, `/dev`,
   `/run`, ni les montages externes) ;
7. écrit un `fstab` adressant `/` par **PARTUUID**, installe
   `omarchy-cmed-boot-good` et enregistre `internal-disk` ;
8. met `KERN-C` au-dessus de tous les autres emplacements, **avec un seul essai
   et non marqué réussi** (`cgpt add -S 0 -T 1 -P …`).

Le point 8 est le cœur du filet de sécurité. Un noyau ChromeOS a trois
attributs : priorité, essais, « successful ». Le firmware démarre la priorité la
plus haute ; si le noyau ne se marque pas réussi avant la fin de ses essais, il
passe au suivant. `KERN-C` est donc écrit avec **un seul essai** : si le clone ne
démarre pas, la machine revient à ChromeOS toute seule (ou, si ChromeOS a été
effacé, redémarre sur le même noyau et laisse la clé faire le sauvetage). C'est
`omarchy-cmed-boot-good` qui marque `KERN-C` réussi, et seulement une fois
Omarchy réellement démarré (il vérifie que `/` est bien sur `ROOT-C`).

## Utilisation

```sh
# sur la clé, dans un terminal du bureau Omarchy
cmed-install-emmc                          # le plan, sans rien écrire
sudo cmed-install-emmc --copy              # garder ChromeOS, écrire dans C
sudo cmed-install-emmc --erase-chromeos --copy   # ChromeOS effacé, tout le disque
```

Options utiles : `--device /dev/mmcblk0` si la détection échoue,
`--firstboot <utilisateur>` pour choisir qui se connecte, `--wipe-state` (sans
objet avec `--erase-chromeos`), `--force` pour taire l'avertissement « ce disque
démarre encore ChromeOS ».

Durée : 10 à 15 minutes pour ~12 Gio.

## La question de l'espace

Sur un disque d'origine, `KERN-C` et `ROOT-C` font **0 secteur** : ChromeOS
réserve les numéros, pas l'espace. Deux issues :

- **`--erase-chromeos`** : la table est reconstruite et `ROOT-C` prend tout le
  disque. C'est la réponse à « je veux Omarchy sur le disque, pas ChromeOS ».
  La contrepartie est réelle : plus de ChromeOS, donc plus de démarrage de
  secours intégré, et le retour se fait par l'image de récupération officielle.
- **Sans option** : il n'y a pas de place. Le script s'arrête en donnant les
  chiffres. Le port Lenovo a obtenu cette place en réduisant `STATE` à 8 Gio ;
  cette découpe reste une opération manuelle sur la table, décrite dans
  l'historique du dépôt, et elle n'est plus nécessaire si vous prenez
  `--erase-chromeos`.

Le script refuse aussi une reconstruction qui ne gagnerait pas d'espace, et il
refuse `sgdisk` absent (paquet `gptfdisk`, installé sur la clé).

## La règle du firmware pour un emplacement noyau

Établie par `boot-arch-linux-on-CM1406` (son `repair-boot.sh` la vérifie et la
répare), et c'est elle qui dicte les valeurs que ces scripts écrivent :

| `priority` | `successful` | `tries` | Ce que le firmware fait |
|---|---|---|---|
| 0 | — | — | ignore l'emplacement |
| >0 | 0 | 0 | considère le noyau comme défectueux |
| >0 | 0 | >0 | **chaque démarrage consomme un essai, puis cesse de démarrer** |
| >0 | 1 | — | emplacement normal |

Les emplacements ChromeOS portent `-S 1 -T 1 -P 15`. `KERN-C` est donc écrit de
la même façon : marqué réussi, priorité au-dessus des autres. Un emplacement
laissé « non prouvé » ne retombe pas sur ChromeOS, il **meurt** au bout de ses
essais.

## Retour en arrière

- **Si ChromeOS est encore là** (mode par défaut) : `sudo omarchy-cmed chromeos`,
  puis redémarrer. La commande abaisse `KERN-C` à la priorité 0 ; le firmware
  démarre `KERN-A`/`KERN-B`. Elle refuse si `KERN-C` est le seul emplacement
  amorçable.
- **Pour revenir à Omarchy ensuite** : `sudo omarchy-cmed omarchy`. C'est
  l'inverse exact — `KERN-C` remonte au-dessus de tous les emplacements et est
  marqué réussi (`-S 1 -T 1`). Aucune copie n'est refaite : c'est un changement
  d'attribut GPT, pas une réinstallation.
  > L'écran développeur **n'offre pas** de choix de noyau : il n'y a pas de
  > « menu du firmware » où l'on sélectionnerait ChromeOS.
- **Si ChromeOS a été effacé** : `omarchy-cmed chromeos` refuse et le dit. Deux
  voies : l'image de récupération officielle (elle réécrit la table et rend la
  machine d'origine), ou restaurer la table sauvegardée avec
  `sudo sgdisk --load-backup=/var/lib/omarchy-cmed/gpt-before.bin /dev/mmcblk0`
  — mais les partitions restaurées ne contiennent plus ChromeOS, seulement la
  géométrie : l'image de récupération est la vraie réponse.
- **La clé reste bootable** en Ctrl+U, avec le même système : c'est le filet de
  sécurité immédiat, y compris quand ChromeOS n'existe plus.

## Ce qui est incertain, et qu'il faut vérifier sur la machine

1. **Le firmware accepte-t-il `KERN-C` sur l'eMMC ?** C'est le pari du port
   Lenovo sur la même puce, mais sur *sa* carte. Si le CM1406 refuse, le
   symptôme est un écran noir puis le retour à ChromeOS (voir le point 4
   ci-dessus), pas une brique : rien n'est perdu.
2. **`cgpt` sur la clé** : le script en a besoin pour l'ordre de démarrage, et
   Arch Linux ARM ne le fournit pas. Il vient de ChromeOS (`/usr/bin/cgpt`) ;
   sans lui le script refuse avant d'écrire. Il faut donc le copier depuis
   ChromeOS, ou installer `vboot-utils` — le script vous dit lequel manque.
3. **La copie d'un système en cours d'exécution** : `rsync` exclut ce qui bouge
   (`/proc`, `/sys`, `/dev`, `/run`, `/tmp`), mais des fichiers peuvent changer
   pendant la copie. Un second passage (`rsync` sans `--delete`) est ce que fait
   le script ; pour une copie parfaite, refaites `--copy` depuis la clé en
   démarrant d'abord sur la clé sans lancer de session.

4. **La place manque sur un disque d'origine.** `ROOT-C` fait 0 secteur tant
   que `STATE` n'a pas été réduit (voir « Ce que le script ne fait pas »). Le
   script le dit, donne les chiffres, et s'arrête. C'est le point le plus
   probablement bloquant sur une machine sortie du carton : vérifiez `cgpt show`
   **avant** de compter sur cette étape.

Ces quatre points sont la raison pour laquelle le script demande deux
confirmations et refuse d'écrire sans `--copy`.
