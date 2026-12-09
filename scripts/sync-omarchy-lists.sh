#!/bin/bash
# Refresh install/lists/ from an Omarchy checkout, then print the sha256 values
# for versions.env. Maintainer tool: run it when bumping CMED_OMARCHY_VERSION.
#
#   git clone --depth 1 --branch v4.6.0 https://github.com/omacom/omarchy.git /tmp/omarchy
#   bash scripts/sync-omarchy-lists.sh /tmp/omarchy
#
# The lists are snapshots on purpose: the overlay must install the package set
# of the Omarchy release it claims to install, even if upstream edits the lists
# between releases.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
SRC="${1:?usage: sync-omarchy-lists.sh <omarchy-checkout>}"

[[ -f "$SRC/install/omarchy-base.packages" ]] || { echo "[-] $SRC does not look like an omarchy checkout" >&2; exit 1; }

# Refuse to snapshot a working tree that is not the release being pinned: a
# HEAD clone made the 4.6 lists disagree with the v4.6.0 tag by four packages,
# and the overlay then installed packages the tag does not ship.
. "$ROOT/versions.env"
want="v${CMED_OMARCHY_VERSION:-}"
if [[ -n "$want" && -d "$SRC/.git" ]]; then
  tag_commit="$(git -C "$SRC" rev-parse --verify --quiet "refs/tags/$want^{commit}" || true)"
  head_commit="$(git -C "$SRC" rev-parse HEAD)"
  if [[ -n "$tag_commit" && "$tag_commit" != "$head_commit" ]]; then
    echo "[-] $SRC is at $head_commit, but the tag $want is $tag_commit." >&2
    echo "    Check out the tag first: git -C $SRC checkout --detach $want" >&2
    exit 1
  fi
fi

mkdir -p "$ROOT/install/lists"
cp -f "$SRC/install/omarchy-base.packages" "$ROOT/install/lists/omarchy-base.packages"
cp -f "$SRC/install/omarchy-aarch64.packages" "$ROOT/install/lists/omarchy-aarch64.packages"
[[ -f "$SRC/install/omarchy-x86_64-only.packages" ]] &&
  cp -f "$SRC/install/omarchy-x86_64-only.packages" "$ROOT/install/lists/omarchy-x86_64-only.packages"
[[ -f "$SRC/install/omarchy-other-aarch64.packages" ]] &&
  cp -f "$SRC/install/omarchy-other-aarch64.packages" "$ROOT/install/lists/omarchy-other-aarch64.packages"
printf '%s\n' "$(git -C "$SRC" describe --tags --always 2>/dev/null || echo unknown)" >"$ROOT/install/lists/OMARCHY_COMMIT"
printf '%s\n' "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || echo unknown)" >>"$ROOT/install/lists/OMARCHY_COMMIT"

# The pacman templates are Omarchy's aarch64 ones, copied verbatim (see the
# README beside them: the repository order and SigLevel are load-bearing).
mkdir -p "$ROOT/install/templates/pacman/aarch64"
missing=0
if [[ -d "$SRC/default/pacman/aarch64" ]]; then
  for f in pacman-stable.conf pacman-rc.conf pacman-edge.conf \
           mirrorlist-stable mirrorlist-rc mirrorlist-edge; do
    if [[ -f "$SRC/default/pacman/aarch64/$f" ]]; then
      cp -f "$SRC/default/pacman/aarch64/$f" "$ROOT/install/templates/pacman/aarch64/$f"
    else
      echo "[!] $SRC/default/pacman/aarch64/$f is missing" >&2
      missing=1
    fi
  done
else
  echo "[!] $SRC/default/pacman/aarch64 is missing: too old an Omarchy for aarch64" >&2
  missing=1
fi
if ((missing)); then
  echo "[-] One or more pacman templates are missing; nothing was removed." >&2
  exit 1
fi

echo "Copied:"
for f in "$ROOT"/install/lists/*; do
  echo "  $(basename "$f")  $(sha256sum "$f" | awk '{print tolower($1)}')"
done
echo
echo "Put these in versions.env:"
echo "CMED_OMARCHY_BASE_SHA256=$(sha256sum "$ROOT/install/lists/omarchy-base.packages" | awk '{print tolower($1)}')"
echo "CMED_OMARCHY_AARCH64_SHA256=$(sha256sum "$ROOT/install/lists/omarchy-aarch64.packages" | awk '{print tolower($1)}')"
echo "CMED_OMARCHY_SOURCE=omacom/omarchy@$(cat "$ROOT/install/lists/OMARCHY_COMMIT")"
