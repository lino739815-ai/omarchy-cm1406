# Guide d'utilisation : Omarchy sur le CM1406

Ce guide suppose la clé installée et Omarchy démarré (sinon :
[`INSTALLATION.md`](INSTALLATION.md)). Il décrit ce qui est spécifique à cette
machine, pas Omarchy : pour Omarchy lui-même, le menu `Super + Espace` et
l'aide des raccourcis `Super + K` sont la référence.

## Le premier démarrage

À la première connexion, deux choses se passent en parallèle :

- **Omarchy termine le compte** avec son propre premier lancement
  (`omarchy-provision-first-run`, déclenché par son autostart) : thème, unités
  utilisateur, réglages du navigateur, ses migrations.
- **`omarchy-cmed-first-boot`** fait les trois choses qu'Omarchy ne peut pas
  deviner ici : il copie les drapeaux Chromium d'Omarchy si l'utilisateur n'en a
  pas, retire du `~/.bashrc` l'indication « choisissez un bureau avec
  tarkin-desktop » laissée par l'installeur de base, et affiche **une**
  notification expliquant la console de secours. Il pose ensuite son marqueur
  (`/var/lib/omarchy-cmed/first-boot.done`) et se supprime : il ne tourne qu'une
  fois.

Rien de tout cela ne modifie la configuration d'Omarchy : ce sont des fichiers
utilisateur, et seulement ceux qui n'existent pas déjà.

## Le clavier de ce Chromebook

La rangée du haut est celle d'un Chromebook, pas d'un clavier PC : les touches
de fonction sont des évènements `XF86` (volume, luminosité, projection), que les
raccourcis d'Omarchy traitent déjà. Les touches F6–F8/F13–F14 que la
configuration Hyprland de l'installeur de base liait ne sont **pas** reprises
ici : elles appartenaient à son bureau, et les lier une seconde fois aurait créé
des conflits avec celles d'Omarchy.

Deux touches méritent d'être connues :

- **Rechercher** (la loupe, entre Ctrl et Alt à gauche) est la touche Super.
  C'est elle qui ouvre le menu d'Omarchy (`Super + Espace`) et la liste des
  raccourcis (`Super + K`).
- **Actualiser** (⟳, en haut) sert de touche de fonction avec Ctrl+Alt pour
  changer de VT dans ChromeOS ; une fois sur la clé, elle n'a plus ce rôle.

Pour changer la disposition : `localectl set-keymap` depuis un terminal, ou
`~/.config/hypr/` comme sur toute installation Omarchy (le layout par défaut de
la clé de base est `us`, et Hyprland prend le premier de la liste).

## Le GPU, et ce qui est lent

Trois chemins possibles, choisis à chaque démarrage par
`cmed-omarchy-session`, dans cet ordre :

| Ordre | Chemin | Quand |
|---|---|---|
| 1 | `hyprland-mali` (lanceur de tarkin) | la clé a le userspace Mali de l'installeur de base |
| 2 | `libmali` + `egl-mali-shim` (dans `/usr/local/lib/cmed-gpu`) | installé depuis une clé démarrée |
| 3 | llvmpipe (rendu logiciel) | rien d'autre, ou `omarchy-cmed gpu off` |

`omarchy-cmed status` affiche la ligne que la session a écrite dans le journal
au dernier démarrage. `omarchy-cmed gpu off` force le logiciel, `gpu auto`
revient au choix automatique. Les deux demandent une reconnexion ou un
redémarrage, et n'écrivent qu'un marqueur dans `/etc/omarchy-cmed/` : aucun
fichier d'Omarchy n'est modifié.

Le rendu logiciel est utilisable — le bureau, les terminaux et les applications
fonctionnent — mais les animations, les vidéos et les applications Qt/Electron
sont lents. C'est un état de secours assumé, pas une panne.

## La console de secours, en une commande

```sh
sudo omarchy-cmed display console    # prochain démarrage : terminal cage+foot
sudo reboot
```

Depuis le terminal de secours, `omarchy-cmed display desktop` puis `reboot`
ramène le bureau. Le détail (et les autres chemins, dont celui sans clé
démarrée) est dans [`RECUPERATION.md`](RECUPERATION.md).

## Le Wi-Fi

L'installeur de base recopie le réseau enregistré dans ChromeOS dans le
`wpa_supplicant` de la clé. Sur la clé, NetworkManager (installé par Omarchy) et
`wpa_supplicant` peuvent coexister : Omarchy utilise NetworkManager, et c'est
lui qui gère les réseaux au quotidien (`nmcli`, ou le menu réseau du bureau).
Si aucun réseau n'apparaît, la commande de l'installeur de base reste
disponible :

```sh
sudo tarkin-wifi "NomDuRéseau"
```

## L'audio

Le codec est `mt8189_rt5650`. Omarchy configure PipeWire/WirePlumber pour lui ;
si le son ne sort pas, `wpctl status` puis `wpctl set-default <id>` sur la
sortie des haut-parleurs. `tarkin-diag` (de l'installeur de base) sait aussi
vérifier la partie bas niveau si un périphérique manque entièrement.

## L'autonomie, la veille, l'écran

- **Veille** : l'installeur de base désactive la mise en veille dans logind sur
  ce noyau ; le couvercle éteint l'écran mais la machine peut rester éveillée.
  C'est un choix du projet de base, pas de l'overlay. Ne comptez pas sur une
  veille façon laptop.
- **Luminosité** : les touches `XF86` de la rangée du haut, que les raccourcis
  d'Omarchy traitent.
- **Écran externe** : non pris en charge par ce noyau sur cette carte (pas de
  sortie DisplayPort active dans `chromeos-6.6`).

## Vivre depuis le disque interne

Si vous avez cloné la clé sur le disque interne (`docs/INTERNE.md`), tout ce qui
précède reste vrai, avec trois différences :

- **La clé n'est plus nécessaire pour démarrer**, mais elle reste votre système
  de secours : gardez-la à jour (`omarchy-cmed update` sur l'un ne met pas à
  jour l'autre).
- **`omarchy-cmed status`** affiche `internal disk <disque>` : c'est le signe que
  vous êtes sur le clone. Sans cette ligne, vous êtes sur la clé.
- **ChromeOS n'est plus le système qui démarre.** Deux cas, selon la commande
  utilisée : soit il est encore sur le disque (intact, mais derrière Omarchy —
  `sudo omarchy-cmed chromeos` le remet devant), soit il a été effacé avec
  `--erase-chromeos` et seul le disque de récupération officiel le ramène.
  L'écran développeur n'offre pas de choix de noyau dans un cas comme dans
  l'autre.

Mettre à jour l'un ne met pas à jour l'autre : les deux systèmes ont leurs
propres paquets. Pour rafraîchir le clone après une mise à jour de la clé, il
faut le refaire (`--copy`), ou mettre à jour le disque interne directement.

## Ce qui reste à Omarchy

Tout le reste : les thèmes (menu `Super + Espace`), le navigateur
(`omarchy install browser chromium`), les mises à jour
(`omarchy update` ou `omarchy-cmed update`, voir
[`MISES-A-JOUR.md`](MISES-A-JOUR.md)), la configuration Hyprland
(`~/.config/hypr/`). L'overlay n'a pas de couche de configuration au-dessus :
il installe Omarchy et le démarre, il ne le personnalise pas.
