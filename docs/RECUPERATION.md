# Récupération : quand la clé Omarchy CM1406 ne démarre pas

Une copie de ce fichier est sur la clé (`/var/lib/omarchy-cmed/RECOVERY.md`),
donc lisible depuis un PC sans ce dépôt.

Le noyau ChromeOS n'a **ni VT ni console framebuffer** : une session qui échoue
laisse un écran noir, pas une invite de connexion. Chaque étape ci-dessous
fabrique donc un vrai affichage, ou se fait depuis ChromeOS / un PC.

## 1. D'abord : la clé, ou le drapeau de démarrage ?

Clé branchée, allumez, et à l'écran développeur :

| Ce qui se passe | Signification | À faire |
|---|---|---|
| ChromeOS démarre | depthcharge n'a pas pris la clé | à l'écran développeur, appuyez sur **Ctrl+U** (ou « Boot from external disk ») ; si c'est refusé, voir §2 |
| Écran noir, retour à l'écran développeur après quelques secondes | la partition noyau ne se vérifie pas, ou la ligne de commande est fausse | §3 (restaurer le noyau d'origine) |
| Écran noir qui reste, ventilateur/disque actifs | le noyau a démarré, la session non | §4 (console de secours), puis §5 |

## 2. ChromeOS ne propose plus le démarrage USB

Les mises à jour de ChromeOS peuvent réinitialiser les drapeaux du mode
développeur. Dans ChromeOS : VT2 (`Ctrl+Alt+Actualiser`), connexion en
`chronos`, puis :

```sh
sudo crossystem dev_boot_usb=1 dev_boot_signed_only=0
crossystem dev_boot_usb dev_boot_signed_only   # doit afficher 1 puis 0
```

Sur un firmware qui nomme le drapeau `dev_boot_external`, réglez celui-là. Un
Chromebook géré peut refuser les deux ; la clé ne peut alors pas démarrer, et
c'est la politique du firmware, pas l'overlay.

## 3. Restaurer le noyau ChromeOS d'origine sur la clé

L'overlay conserve l'image noyau avec laquelle la clé a démarré dans
`/var/lib/omarchy-cmed/stock-kernel.bin`, sur la partition racine de la clé.
Depuis la VT2 de ChromeOS (clé branchée, remplacez `/dev/sda` par son
périphérique) :

```sh
sudo umount /dev/sda2 2>/dev/null
sudo mkdir -p /mnt/o && sudo mount /dev/sda2 /mnt/o
sudo dd if=/mnt/o/var/lib/omarchy-cmed/stock-kernel.bin of=/dev/sda1 bs=1M conv=fsync
sudo umount /mnt/o
```

La clé revient au noyau de l'installeur de base (elle démarre, et le terminal du
système de base revient). Réappliquez ensuite uniquement les fichiers de
démarrage :

```sh
sudo bash run-overlay.sh --from 05-kernel /dev/sda
```

Si l'image d'origine elle-même est illisible, refabriquez la clé avec
l'installeur de base (`install.sh --base`), puis relancez l'overlay.

## 4. La session ne démarre pas : obtenir une console

Deux moyens d'avoir un terminal sur l'écran, aucun ne demande le réseau.

**a. Console de secours (cage + foot).** Elle est installée sur chaque clé par
l'overlay, simplement désactivée. Depuis la VT2 de ChromeOS :

```sh
sudo mkdir -p /mnt/o && sudo mount /dev/sda2 /mnt/o
# active la console et désactive le bureau pour le prochain démarrage
sudo ln -sfn /etc/systemd/system/omarchy-console@alarm.service \
  /mnt/o/etc/systemd/system/multi-user.target.wants/omarchy-console@alarm.service
sudo rm -f /mnt/o/etc/systemd/system/multi-user.target.wants/omarchy-desktop@alarm.service
sudo umount /mnt/o
```

Démarrez la clé : un terminal foot apparaît. Connectez-vous-y comme
utilisateur de la clé (`alarm` sur une clé fabriquée par l'installeur de base)
et :

```sh
omarchy-cmed why          # la raison, en clair, depuis le journal
omarchy-cmed status
```

**Le retour au terminal est automatique.** Depuis la sixième version, si le
bureau ne tourne pas 45 secondes après le démarrage, une minuterie remet la
console pour le démarrage suivant et écrit la raison dans le journal. Un écran
noir n'est plus un état dans lequel la machine peut rester : il n'y a pas de VT
sur ce noyau, donc un écran noir ne se rattrape pas avec Ctrl+Alt+F2.

Le journal est conservé d'un démarrage à l'autre (`Storage=persistent`), donc
la raison est encore là après un redémarrage :

```sh
journalctl -b -1 -u omarchy-desktop@alarm.service --no-pager | tail -40
```

Quand c'est réglé : `sudo omarchy-cmed display desktop`, puis redémarrez.

**b. Une copie PC de l'installeur de base.** Son `scripts/set-cmdline.sh` sait
lire et réécrire la ligne de commande de la partition noyau, le moyen officiel
d'ajouter de la sortie de débogage (`loglevel=8`) et de voir si depthcharge a
même démarré le noyau. Les messages du noyau se retrouvent dans
`/sys/fs/pstore/console-ramoops-0` après un redémarrage à chaud (maintenir Power
efface : redémarrez avec le bouton, pas en le maintenant).

## 5. La session démarre mais il n'y a pas de GPU

Symptôme : le bureau est là mais lent, ou la ligne de journal
`cmed-omarchy-session: ... GPU llvmpipe` apparaît.

```sh
omarchy-cmed status                 # dit quel chemin GPU la session a pris
omarchy-cmed gpu off; sudo reboot   # si le chemin Mali est cassé : retour au logiciel
```

Le userspace Mali vient de l'installeur de base (`install-hyprland.sh` sur la
clé, `/usr/local/lib/tarkin-gpu`). S'il manque, la session se replie sur
llvmpipe exprès plutôt que d'échouer : le bureau fonctionne, juste plus
lentement. Pour l'installer depuis une clé démarrée :

```sh
bash ~/install-hyprland.sh --gpu-only --no-autostart
```

## 6. Le disque interne ne démarre plus (après cmed-install-emmc)

La clé reste un système complet : branchez-la, **Ctrl+U**, vous êtes dans le
même Omarchy. De là, tout est réparable :

```sh
omarchy-cmed status            # "internal disk" apparaît si un clone a été fait
sudo cmed-install-emmc         # le plan ; --copy refait la copie sur ROOT-C
```

Si le firmware ne propose même plus le disque interne, c'est qu'il est retombé
sur ChromeOS : au menu de l'écran développeur, choisissez le noyau de la clé,
puis relancez `cmed-install-emmc --copy` — c'est l'unité
`omarchy-cmed-boot-good` qui manquait, ou `cgpt` n'a pas pu écrire l'ordre de
démarrage. Pour rendre la machine entièrement d'origine, l'image de récupération
ChromeOS sur une clé réécrit le disque (la table de partitions n'a pas été
touchée, c'est ce qui rend cette voie possible) : voir
[`INTERNE.md`](INTERNE.md).

## 7. Tout annuler, garder ChromeOS

Rien de ce que fait l'overlay ne touche le disque de ChromeOS. Pour revenir à un
Chromebook normal : éteignez, débranchez la clé, allumez.

Pour remettre la clé dans l'état de l'installeur de base, §3 restaure son noyau ;
le premier démarrage de la clé de base réinstalle ensuite son propre Hyprland :

```sh
sudo mount /dev/sda2 /mnt/o
sudo touch /mnt/o/var/lib/tarkin/firstboot.pending
sudo umount /mnt/o
```

Redémarrez la clé : le premier démarrage de l'installeur de base se rejoue.

## 8. Où sont les traces

| Fichier | Contenu |
|---|---|
| `/var/tmp/omarchy-cmed-install.log` (ChromeOS) | tout ce que `install.sh` et `run-overlay.sh` ont affiché |
| `/var/tmp/omarchy-cmed/state-<disque>` (ChromeOS) | l'état de reprise : quelle étape a réussi |
| `/var/lib/omarchy-cmed/` (clé) | version de l'overlay, utilisateur, noyau d'origine, `completed` |
| `/var/log/omarchy-cmed-pacman.log` (clé) | la sortie complète de pacman |
| `journalctl -b -u omarchy-desktop` (clé) | la session, une ligne par démarrage pour le chemin GPU |

Pour un rapport de bogue, ces cinq-là suffisent presque toujours, avec
`omarchy-cmed status` et `omarchy-cmed doctor`.
