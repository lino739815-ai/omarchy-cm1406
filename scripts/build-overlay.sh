#!/bin/bash
# Build the release tarball: what a user downloads and runs on the Chromebook.
# Reproducible by hand: this is what the repository's release workflow runs.
#
# Layout inside the tarball (extracted anywhere on ChromeOS, e.g. /var/tmp):
#   omarchy-cm1406-v<ver>/
#     install.sh          entry point
#     run-overlay.sh      the overlay alone (sticks made before this release)
#     VERSION, versions.env
#     lib/                shell libraries
#     install/            overlay steps, package lists, pacman templates
#     overlay/root/       files copied onto the stick's root filesystem
#     vendor/boot-arch-linux-on-CM1406/
#                         the reference installer, WITH its licence: this is
#                         the code that makes the stick, so it has to be in the
#                         archive. omarchy/ inside it is the Omarchy payload.
#     docs/, README.md, LICENSE, CHANGELOG.md
#
# Everything the installer reads at run time is in here; tests/ is not (it needs
# a checkout, not a stick).
#
# Usage: bash scripts/build-overlay.sh [--output DIR]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
OUT="$ROOT/dist"
if [[ "${1:-}" == "--output" ]]; then OUT="${2:?--output needs a directory}"; fi

VER="$(cat "$ROOT/VERSION")"
NAME="omarchy-cm1406-v$VER.tar.gz"
BASE="omarchy-cm1406-v$VER"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
P="$TMP/$BASE"
mkdir -p "$P"

# The installer and everything it sources.
install -Dm755 "$ROOT/install.sh" "$P/install.sh"
install -Dm755 "$ROOT/run-overlay.sh" "$P/run-overlay.sh"
install -Dm644 "$ROOT/VERSION" "$P/VERSION"
install -Dm644 "$ROOT/versions.env" "$P/versions.env"
cp -a "$ROOT/lib" "$P/lib"
cp -a "$ROOT/install" "$P/install"
cp -a "$ROOT/overlay" "$P/overlay"
# The vendored installer is not a dependency to fetch later: it IS the install.
# Leaving it out produced an archive that refused to run ("the vendored base
# installer is missing"), which is why this copy is not optional.
cp -a "$ROOT/vendor" "$P/vendor"

# Documentation: the recovery one is copied onto the stick by step 07, the rest
# is what makes an offline copy usable on the Chromebook itself.
install -Dm644 "$ROOT/README.md" "$P/README.md"
install -Dm644 "$ROOT/LICENSE" "$P/LICENSE"
install -Dm644 "$ROOT/CHANGELOG.md" "$P/CHANGELOG.md"
mkdir -p "$P/docs"
cp -a "$ROOT/docs/." "$P/docs/"

# Nothing here should ever carry secrets or local files.
find "$P" \( -name '*.log' -o -name '.DS_Store' -o -name '__pycache__' -o -name '*.pyc' \) -exec rm -rf {} + 2>/dev/null || true
chmod 644 "$P/VERSION" "$P/versions.env" 2>/dev/null || true

# The two files the archive cannot work without. Failing here is better than
# failing on the Chromebook, where the user has no way to tell what is missing.
for need in install.sh vendor/boot-arch-linux-on-CM1406/install.sh \
            vendor/boot-arch-linux-on-CM1406/install/go.sh \
            vendor/boot-arch-linux-on-CM1406/install/install-usb.sh \
            vendor/boot-arch-linux-on-CM1406/omarchy/install-omarchy.sh \
            vendor/boot-arch-linux-on-CM1406/omarchy/OMARCHY_VERSION \
            vendor/boot-arch-linux-on-CM1406/rootfs/etc/systemd/system/tarkin-console.service \
            vendor/boot-arch-linux-on-CM1406/choose-desktop.sh \
            vendor/boot-arch-linux-on-CM1406/LICENSE; do
  [[ -f "$P/$need" ]] || { echo "[-] $need is missing from the archive" >&2; exit 1; }
done
[[ -x "$P/vendor/boot-arch-linux-on-CM1406/omarchy/install-omarchy.sh" ]] \
  || { echo "[-] install-omarchy.sh lost its executable bit" >&2; exit 1; }

mkdir -p "$OUT"
tar -C "$TMP" --owner=0 --group=0 --numeric-owner -czf "$OUT/$NAME" "$BASE"
(cd "$OUT" && sha256sum "$NAME" | awk '{print toupper($1)}' >"$NAME.sha256")

echo "Built $OUT/$NAME"
echo "sha256 $(cat "$OUT/$NAME.sha256")"
