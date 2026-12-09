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
| `KERN-C` | **0 sur un disque d'origine**, 64 Mio après | l'image noyau de la clé, re-signée avec les clefs de développement |
| `ROOT-C` | **0 sur un disque d'origine**, ~100 Gio après | le système de la clé, copié (ext4) |
| `KERN-A/B`, `ROOT-A/B` | — | ChromeOS, **intact** (ni lu ni écrit) |
| `STATE` | 8–100 Gio | les données ChromeOS, **intactes** sauf `--wipe-state` |

> **Important, et c'est la limite de ce script.** Sur un disque ChromeOS
> d'origine, `KERN-C` et `ROOT-C` sont des **emplacements de longueur nulle** :
> ChromeOS réserve les numéros, pas l'espace. Le port Lenovo, sur la même puce,
> a dû **réduire `STATE` de 110,8 à 8 Gio** pour que `KERN-C` (64 Mio) et
> `ROOT-C` (102,7 Gio) existent. `cmed-install-emmc` ne fait pas cette découpe :
> c'est une modification de la table de partitions sur une machine dont le seul
> retour dépend de cette table. Il s'arrête, dit combien d'espace il faut, et
> ne touche à rien. Vérifiez d'abord :
>
> ```sh
> sudo cgpt show /dev/mmcblk0        # la colonne Size de KERN-C et ROOT-C
> ```

Le script :

1. copie l'image noyau de la clé dans `KERN-C` et la vérifie avec `futility` ;
2. formate `ROOT-C` en ext4 (label `OMARCHY`) et y copie le système en cours
   (`rsync -aHAX`, sans `/proc`, `/sys`, `/dev`, `/run`, ni les montages
   externes) ;
3. écrit un `fstab` qui adresse `/` par **PARTUUID** (pas par label : un label
   n'est unique que s'il n'existe qu'une copie du système sur la machine),
   installe l'unité `omarchy-cmed-boot-good` et enregistre `internal-disk` ;
4. met `KERN-C` en tête de l'ordre de démarrage, **avec un seul essai et non
   marqué réussi** (`cgpt add -S 0 -T 1 -P …`).

Le point 4 est le cœur du filet de sécurité. Un noyau ChromeOS a trois
attributs : priorité, essais, « successful ». Le firmware démarre la priorité la
plus haute ; si le noyau ne se marque pas réussi avant la fin de ses essais, le
firmware passe au suivant. `KERN-C` est donc écrit avec **un seul essai** : si
le clone ne démarre pas, la machine revient à ChromeOS toute seule, et il suffit
de redémarrer. C'est `omarchy-cmed-boot-good` qui marque `KERN-C` réussi — mais
seulement une fois Omarchy réellement démarré (il vérifie que `/` est bien sur
`ROOT-C`).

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

Sur un disque d'origine, `ROOT-C` fait **0 secteur** : il n'y a pas de place
tant que `STATE` n'a pas été réduit. Le port Lenovo a fait exactement cette
découpe, et elle est décrite ici pour que vous puissiez la reproduire — mais
`cmed-install-emmc` refuse de la faire lui-même et s'arrête en donnant les
chiffres. Ordre des opérations, sur la même puce :

1. Sauvegarder les deux copies du GPT (`sgdisk --backup` ou `dd` des 34 premiers
   et derniers secteurs) et `cgpt show` avant tout.
2. Réduire `STATE` à 8 Gio (il faut d'abord réduire le système de fichiers
   `STATE`, puis la partition).
3. Créer `KERN-C` (64 Mio, type noyau ChromeOS) et `ROOT-C` (le reste, type
   données Linux) juste après, alignés sur 1 Mio.
4. Remettre les drapeaux de noyau en état, puis relancer `cmed-install-emmc`.

C'est une opération de table de partitions : si elle est fausse, l'image de
récupération ChromeOS reste la seule voie. Ne la lancez pas sans sauvegarde, et
demandez-moi de l'écrire si vous voulez un script pour cette étape : je ne l'ai
pas fait parce qu'elle peut rendre la machine inutilisable sans la clé.

## Retour en arrière

- **Depuis Omarchy** : `sudo omarchy-cmed chromeos`, puis redémarrer. La
  commande abaisse `KERN-C` (priorité 0, sans essai) ; le firmware démarre
  alors `KERN-A`/`KERN-B`, c'est-à-dire ChromeOS. Omarchy reste sur le disque :
  relancer `cmed-install-emmc --copy` depuis la clé le remet en tête.
  > **Attention** : l'écran développeur de ChromeOS **n'offre pas** de choix de
  > noyau. Il n'y a pas de « menu du firmware » où l'on sélectionnerait
  > ChromeOS ; le firmware démarre la priorité la plus haute et c'est tout.
  > C'est pour ça que la commande existe.
- **Le script n'a touché ni à `ROOT-A/B`, ni à `STATE`** (sauf `--wipe-state`,
  qui n'efface que les 64 premiers Mio de `STATE`).
- **Récupération complète** : l'image de récupération ChromeOS pour ce modèle,
  écrite sur une clé depuis un autre ordinateur, réécrit le disque et rend la
  machine d'origine. C'est la voie officielle, et elle fonctionne encore
  justement parce que la table de partitions n'a pas été touchée.
- **La clé reste bootable** en Ctrl+U, avec le même système : c'est le filet de
  sécurité immédiat.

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
