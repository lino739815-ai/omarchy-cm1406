# Releasing omarchy-cm1406

This is the maintainer's checklist. Everything here is done in a checkout, not
on a Chromebook, except the last section (a real install).

## What a release pins

`versions.env` is the whole contract of a release:

| Variable | What it is | Where it comes from |
|---|---|---|
| `CMED_BASE_VERSION` | the `boot-arch-linux-on-CM1406` release whose layout and kernel command line the overlay is written against | that project's tags |
| `CMED_OMARCHY_VERSION` | the Omarchy release whose package set is installed | `omacom/omarchy` tags; must be ≥ 4.5.0 (first aarch64 release) |
| `CMED_OMARCHY_BASE_SHA256`, `CMED_OMARCHY_AARCH64_SHA256` | sha256 of the shipped package lists | `scripts/sync-omarchy-lists.sh` |
| `CMED_OMARCHY_SOURCE` | the exact tag and commit the lists and pacman templates came from | same |
| `CMED_OMARCHY_PKG_*` | optional: a prebuilt `omarchy` / `omarchy-settings` pair to install instead of the repository | omitted (empty) by default |

The three checksums fail closed: an empty or malformed value stops the install
with an error. That is deliberate — it is the only thing that keeps a release
from silently installing a different package set than it was tested with.

## Refreshing the Omarchy pins

```sh
git clone --depth 1 --branch v<version> https://github.com/omacom/omarchy.git /tmp/omarchy
bash scripts/sync-omarchy-lists.sh /tmp/omarchy
```

The script refuses a checkout that is not the tag named by
`CMED_OMARCHY_VERSION` (a HEAD clone once produced lists that differed from the
tag by four packages), copies the package lists **and** all three pacman
templates, and prints the values to paste into `versions.env`. Commit the lists,
the templates and `versions.env` together, never one alone.

Then check the aarch64 default set still matches upstream's own computation:

```sh
OMARCHY_PATH=/tmp/omarchy /tmp/omarchy/bin/omarchy-pkg-defaults aarch64 > /tmp/upstream.txt
bash -c '. lib/common.sh; . lib/packages.sh; cmed_omarchy_aarch64_list install/lists' > /tmp/ours.txt
diff /tmp/upstream.txt /tmp/ours.txt && echo same
```

## Before tagging

```sh
python3 -m unittest discover -s tests -v      # no hardware needed
for f in $(find . -name '*.sh' -not -path './.git/*' -not -path './dist/*'); do bash -n "$f"; done
bash scripts/build-overlay.sh                 # the release tarball
```

Then read the tarball as a user would:

```sh
mkdir -p /tmp/rel && tar xzf dist/omarchy-cm1406-v<version>.tar.gz -C /tmp/rel
cd /tmp/rel/omarchy-cm1406-v<version>
bash install.sh --help
bash run-overlay.sh --help
bash install.sh --list
```

Check that nothing in the tree promises what the code does not do:

```sh
grep -rn 'docs/[A-Z]' README.md CHANGELOG.md docs/*.md | grep -v '](.*\.md'
grep -rn 'make-stick\|lib/chroot\|pacman.conf.d' --include=*.sh --include=*.md .
```

## The release itself

1. Bump `VERSION` (its own version, not Omarchy's) and write the CHANGELOG
   section: what changed, what was verified and on what, what is still
   unverified.
2. Tag `v<VERSION>` and let the release carry `dist/omarchy-cm1406-v<VERSION>.tar.gz`
   and its `.sha256`.
3. The README's "Status" table and the CHANGELOG's "Known, unresolved" list are
   part of the release: if this release was tested on hardware, say so there,
   with the base installer version and the stick model.

## What a release must not claim

Until someone runs it on a CM1406 and writes it down, the README says the
install is unverified. That sentence is not a formality: everything in this
repository is tested without hardware (syntax, libraries, layout, list
integrity, unit/step consistency), and none of that proves a kernel boots.
