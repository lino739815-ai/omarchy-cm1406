# Installer Omarchy sur le disque interne (à la place de ChromeOS)

Deux moitiés, dans cet ordre :

1. **Depuis ChromeOS (VT2)** : `install.sh` met Omarchy complet sur la clé USB.
2. **Depuis la clé** : `sudo cmed-install-emmc --copy` clone la clé sur le
   disque interne. La machine démarre ensuite sur Omarchy, sans clé.

La clé reste un système de secours complet : c'est elle qui vous sauve si le
disque interne ne démarre plus.

## Ce que fait le script, et ce qu'il ne fait pas

Il **ne repartitionne pas** le disque. C'est la différence avec un
« reformatage façon Chromebook », et c'est volontaire : la table de partitions
est ce dont la récupération ChromeOS a besoin, et cette machine n'a pas d'autre
voie de retour. Le disque d'un Chromebook contient déjà deux emplacements
inutilisés quand ChromeOS n'est plus ce qu'on veut démarrer :

| Partition | Taille typique | Ce qu'elle devient |
|---|---|---|
| `KERN-C` | 64 Mio | l'image noyau de la clé, re-signée avec les clefs de développement |
| `ROOT-C` | ~100 Gio | le système de la clé, copié (ext4) |
| `KERN-A/B`, `ROOT-A/B` | — | ChromeOS, intact et toujours sélectionnable au menu du firmware |
| `STATE` | 8–100 Gio | les données ChromeOS, **intactes** sauf `--wipe-state` |

Le script :

1. copie l'image noyau de la clé dans `KERN-C` et la vérifie avec `futility` ;
2. formate `ROOT-C` en ext4 (label `OMARCHY`) et y copie le système en cours
   (`rsync -aHAX`, sans `/proc`, `/sys`, `/dev`, `/run`, ni les montages
   externes) ;
3. écrit un `fstab` propre, installe l'unité `omarchy-cmed-boot-good` et
   enregistre `internal-disk` ;
4. met `KERN-C` en tête de l'ordre de démarrage (`cgpt add -S 1 -T 0 -P …`).

L'unité `omarchy-cmed-boot-good` est ce qui rend ça stable : le firmware
ChromeOS retire des « essais » à un noyau qui ne se déclare pas réussi, puis
retombe sur ChromeOS. Le service marque `KERN-C` réussi une fois le système
réellement démarré.

## Utilisation

```sh
# sur la clé, dans un terminal du bureau Omarchy
cmed-install-emmc                  # le plan, sans rien écrire
sudo cmed-install-emmc --copy      # le faire (deux confirmations)
```

Options utiles : `--device /dev/mmcblk0` si la détection échoue,
`--firstboot <utilisateur>` pour choisir qui se connecte,
`--wipe-state` pour effacer aussi les données ChromeOS, `--force` pour taire
l'avertissement « ce disque démarre encore ChromeOS ».

Durée : 10 à 15 minutes pour ~12 Gio. Tout ce qui précède la copie est
réversible ; à partir du `mkfs` de `ROOT-C`, le contenu de `ROOT-C` est perdu
(rien d'autre).

## La question de l'espace

`ROOT-C` fait ~100 Gio sur un CM1406. Si votre disque n'a pas ces partitions
(disque déjà repartitionné à la main), le script refuse : il ne les crée pas.
Le port Lenovo, sur la même puce, a obtenu cet espace en **réduisant `STATE`** à
8 Gio et en redimensionnant `KERN-C`/`ROOT-C` — une opération sur la table de
partitions qui ne se fait pas à l'aveugle et qui n'est pas automatisée ici. Si
c'est votre cas, dites-le : c'est un travail à part, avec sauvegarde de la table
avant (`cgpt show`, sauvegarde des deux copies du GPT).

## Retour en arrière

- **ChromeOS reste sur le disque** : au menu du firmware (écran « OS
  verification is OFF »), `KERN-A`/`KERN-B` démarrent ChromeOS comme avant. Le
  script n'a touché ni à `ROOT-A/B`, ni à `STATE`.
- **Récupération complète** : l'image de récupération ChromeOS pour ce modèle,
  écrite sur une clé depuis un autre ordinateur, réécrit le disque et rend la
  machine d'origine. C'est la voie officielle, et elle fonctionne encore
  justement parce que la table de partitions n'a pas été touchée.
- **La clé reste bootable** en Ctrl+U, avec le même système : c'est le filet de
  sécurité immédiat.

## Ce qui est incertain, et qu'il faut vérifier sur la machine

1. **Le firmware accepte-t-il `KERN-C` sur l'eMMC ?** C'est le pari du port
   Lenovo sur la même puce, mais sur *sa* carte. Si le CM1406 refuse, le
   symptôme est un retour au menu du firmware, pas une brique : rien n'est perdu
   et le retour se fait au menu.
2. **`cgpt` sur la clé** : le script en a besoin pour l'ordre de démarrage, et
   Arch Linux ARM ne le fournit pas. Il vient de ChromeOS (`/usr/bin/cgpt`) ;
   sans lui le script refuse avant d'écrire. Il faut donc le copier depuis
   ChromeOS, ou installer `vboot-utils` — le script vous dit lequel manque.
3. **La copie d'un système en cours d'exécution** : `rsync` exclut ce qui bouge
   (`/proc`, `/sys`, `/dev`, `/run`, `/tmp`), mais des fichiers peuvent changer
   pendant la copie. Un second passage (`rsync` sans `--delete`) est ce que fait
   le script ; pour une copie parfaite, refaites `--copy` depuis la clé en
   démarrant d'abord sur la clé sans lancer de session.

Ces trois points sont la raison pour laquelle le script demande deux
confirmations et refuse d'écrire sans `--copy`.
