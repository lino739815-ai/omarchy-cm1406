# Pacman templates for the aarch64 side

`pacman-{stable,rc,edge}.conf` and `mirrorlist-{stable,rc,edge}` are verbatim
copies of Omarchy's `default/pacman/aarch64/` files at the tag pinned in
`versions.env` (`CMED_OMARCHY_SOURCE`, currently Omarchy v4.6.0).

All three channels are here because the channel is a setting, not a constant:
the overlay takes `stable` unless `CMED_OMARCHY_CHANNEL=rc|edge` is set, which
is what Omarchy's own aarch64 installer does (`omarchy_pacman_default_channel`
in `install/helpers/pacman.sh`). Shipping only one would make the overlay
disagree with Omarchy, and the first `omarchy apply system` would silently
move the stick to the channel Omarchy picked.

They are copied, not generated, on purpose:

- the `[omarchy]` repository order (Omarchy first, then Arch Linux ARM) is
  what makes `pacman -S omarchy` install Omarchy's build of Hyprland and
  Quickshell rather than Arch Linux ARM's;
- `mirrorlist-*` points at Omarchy's HTTPS mirror of Arch Linux ARM for that
  channel, which serves the same `$arch/$repo` layout;
- `SigLevel = Required DatabaseOptional` is Omarchy's own setting; nothing
  here weakens it;
- the `IgnorePkg` line the overlay needs for the ChromeOS kernel is **not**
  here. These files are copied verbatim and Omarchy rewrites them; the hold is
  applied to the target's `pacman.conf` after Omarchy's setup runs
  (`cmed_write_pacman_hold` in `lib/packages.sh`, and `omarchy-cmed hold set`
  on the stick).

Refresh with `bash scripts/sync-omarchy-lists.sh <omarchy-checkout>` when
bumping `CMED_OMARCHY_VERSION`; it copies all six files from the same checkout
as the package lists, and refuses a checkout that is not the pinned tag.
