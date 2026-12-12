# Origine de ce code

`install/` et `scripts/` sont copiés tels quels de
**[codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh](https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh)**
version **v1.70**, sous licence MIT (voir `LICENSE`).

Ce projet les embarque pour une raison précise : c'est **le seul code qui a
démarré sur cet appareil**. Sa séquence — noyau ChromeOS repacké avec les
devkeys, `root=PARTUUID=%U/PARTNROFF=1`, `cgpt` avec `-S 1 -T 1 -P 15`,
`wipe_old_signatures` — n'est pas une hypothèse, c'est ce que le firmware de
cette machine accepte.

`omarchy-cmed` les utilise **tels quels** et n'y change que ce qui concerne
Arch : la liste des paquets installés après l'extraction de la rootfs.

`install-hyprland.sh --gpu-only` est appelé tel quel par le payload Omarchy
(étape 6b). C'est la seule source connue du userspace Mali-G57 qui dessine sur
cette carte : `libmali` lu dans la partition ROOT-A de ChromeOS, plus un shim
EGL compilé sur place. Le bureau, sa configuration et son unité restent ceux
d'Omarchy ; ce script ne fournit que le pilote et le lanceur.

Rien de ce code n'est réécrit ici. S'il faut le corriger, c'est en amont.
