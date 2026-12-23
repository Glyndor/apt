#!/usr/bin/env bash
#
# Build the glyndor-archive-keyring .deb.
#
# Installs the apt repository signing key and source list so that, once it is
# installed, `apt install <product>` works for any Glyndor package and key
# renewals arrive through the normal `apt upgrade` flow (apt owns the key file).
#
# Usage:
#   build-keyring.sh <output-dir>
#
# Produces: <output-dir>/glyndor-archive-keyring.deb (version comes from
# keyring/version plus the date the build inputs last changed, not the
# filename, so the published asset URL moves only when the package itself
# does).
#
# The version suffix tracks EVERY file this package installs, the key and the
# sources list, not just the key. Tracking only the key meant that editing
# keyring/glyndor.sources changed what clients would install while the version
# stood still, so apt saw the version it already had and never delivered it: a
# configuration change lost in silence, which is the one failure this package
# exists to prevent. Nothing catches that either, because the published archive
# stays perfectly self-consistent while being wrong (#56). keyring/version needs
# no tracking, being the base version itself.
#
# It tracks this script as well. The generator decides the bytes as much as
# the files do: it writes the control file and the conffiles, and it fixes the
# modes and the paths of everything the package installs. Tracking only what
# lives under keyring/ meant that editing the generator produced a different
# package under the version apt already had, so apt never delivered it and the
# change reached the archive and no client, silently. A file the build reads
# and the list below does not name would have the same fate, so the list is
# every file the build reads, and a test holds it to that.
#
# Key rotation (two-phase, automatic to clients): put both the old and the new
# armored key blocks in keyring/glyndor-apt-key.asc during the overlap window
# (`gpg --dearmor` concatenates them so apt trusts both), then drop the old one.
#
# PUBLISH THE INCOMING FINGERPRINT FIRST. scripts/installer/install-template.sh accepts a
# keyring only if EVERY key in it is one the installer was told to expect, so a
# keyring carrying a fingerprint that is not yet in GLYNDOR_APT_FPR and in the
# README is refused by every fresh install until it is. The check used to be
# presence rather than membership, which meant this order did not matter; it
# also meant a keyring carrying the published key alongside an attacker's was
# admitted, and the sources.list this same package installs decides where apt
# fetches from. Ordering the rotation is what that closure costs.
# Any change to a build input yields a strictly higher version that
# `apt upgrade` delivers, while an unchanged input set keeps the same version
# (no churn). Requires the script to run inside a git checkout with history
# (CI uses fetch-depth: 0).

set -euo pipefail

OUT_DIR="${1:?usage: build-keyring.sh <output-dir>}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PUBKEY_ASC="$HERE/keyring/glyndor-apt-key.asc"
SOURCES="$HERE/keyring/glyndor.sources"
UNATTENDED="$HERE/keyring/glyndor-unattended-upgrades"

# This script's own path, relative to the repository root. Derived from the
# running script rather than written down, so the version can never end up
# tracking a path that is no longer the file that builds the package: a
# hardcoded name would keep naming whatever took its place, or nothing at all,
# and the coverage would go missing without a word.
GENERATOR_REL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
GENERATOR_REL="${GENERATOR_REL#"$HERE"/}"

# Every file the build reads out of the repository. The version suffix is the
# date the newest of them last changed, so any edit to what clients receive
# bumps the version that reaches them.
#
# One item per line, the closing parenthesis on a line of its own:
# tests/build/keyring/build-keyring-generator.test.sh reads this list to check that
# nothing the build reads is missing from it.
VERSION_INPUTS=(
	"$GENERATOR_REL"
	keyring/glyndor-apt-key.asc
	keyring/glyndor.sources
	keyring/glyndor-unattended-upgrades
	keyring/upgrade/glyndor-upgrade
	keyring/upgrade/glyndor-upgrade.service
	keyring/upgrade/glyndor-upgrade.timer
	keyring/upgrade/maintainer-postinst
	keyring/upgrade/maintainer-prerm
	keyring/upgrade/maintainer-postrm
)

# Every input has to be there before the version is derived from it. A path
# that does not resolve drops out of the history the version is read from, and
# the version then goes on as if that input had never changed, which is the
# failure this package exists to prevent.
for f in "${VERSION_INPUTS[@]}"; do
	[ -f "$HERE/$f" ] || { echo "::error::missing build input: $f" >&2; exit 1; }
done

# Base version from keyring/version, suffixed with that date.
BASE_VERSION="$(cat "$HERE/keyring/version")"
# The file goes into the control file as it is, so a second line would add a
# field. A Debian upstream version starts with a digit and holds only these.
[[ "$BASE_VERSION" =~ ^[0-9][0-9A-Za-z.+~]*$ ]] \
	|| { echo "::error::keyring/version is not a single Debian upstream version" >&2; exit 1; }
# UTC, not the committer's zone: the version has to grow with the commits, and
# the same instant written from +0200 and from +0000 sorts the other way round.
PKG_DATE="$(TZ=UTC git -C "$HERE" log -1 --format=%cd --date=format-local:%Y%m%d%H%M%S \
	-- "${VERSION_INPUTS[@]}" 2>/dev/null || true)"
# The same commit as a Unix timestamp, used below to make the build
# reproducible. Derived from repository state rather than the clock, so two
# builds of the same checkout are byte-identical.
PKG_EPOCH="$(git -C "$HERE" log -1 --format=%ct \
	-- "${VERSION_INPUTS[@]}" 2>/dev/null || true)"
# Fail closed if that date can't be derived. A bare version would not bump when
# the key or the sources list changed, so apt upgrade would silently fail to
# deliver it, the opposite of the guarantee this package exists to provide. The
# build must run inside a full checkout (CI uses fetch-depth: 0).
if [ -z "$PKG_DATE" ] || [ -z "$PKG_EPOCH" ]; then
	echo "::error::no git history for the build inputs (${VERSION_INPUTS[*]}); cannot derive an upgrade-safe version (run inside a full git checkout)" >&2
	exit 1
fi
# The suffix is +pkg, not +key: it tracks the build inputs, and a name that
# says "key" would be a claim the code stopped honouring. Checked with
# `dpkg --compare-versions` before the rename: 1.0.0+pkg<date> sorts strictly
# above the 1.0.0+key<date> already published, so no installed client is
# stranded on a version apt would refuse to upgrade.
VERSION="${BASE_VERSION}+pkg${PKG_DATE}"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

# The parents that `install -d` creates on the way (etc/, usr/, usr/lib/, ...)
# take their mode from the umask, so a builder with umask 0002 shipped them
# group-writable in the package and a builder with 0022 did not: the same
# commit gave two different packages. A fixed umask makes the tree, and the
# bytes, independent of whoever builds it.
umask 022

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
chmod 0755 "$ROOT"

install -d -m 0755 "$ROOT/DEBIAN"
install -d -m 0755 "$ROOT/usr/share/keyrings"
install -d -m 0755 "$ROOT/etc/apt/sources.list.d"
install -d -m 0755 "$ROOT/etc/apt/apt.conf.d"
install -d -m 0755 "$ROOT/usr/lib/glyndor-archive-keyring"
install -d -m 0755 "$ROOT/usr/lib/systemd/system"

gpg --dearmor < "$PUBKEY_ASC" > "$ROOT/usr/share/keyrings/glyndor.gpg"
chmod 0644 "$ROOT/usr/share/keyrings/glyndor.gpg"

# Fail closed if dearmor produced no key, and report how many it carries so a
# two-phase rotation (both keys present during the overlap) is visible in logs.
pub_lines="$(gpg --show-keys --with-colons "$ROOT/usr/share/keyrings/glyndor.gpg" 2>/dev/null \
	| grep '^pub:' || true)"
key_count="$(printf '%s' "$pub_lines" | grep -c . || true)"
[ "$key_count" -ge 1 ] || { echo "::error::keyring contains no usable key" >&2; exit 1; }

# The file is a public keyring. `gpg --dearmor` copies every packet it is given,
# secret ones included, and the count above only looks at `pub:` records, so a
# private key pasted next to the public one would be published in the package.
if grep -q '^sec:' < <(gpg --show-keys --with-colons "$ROOT/usr/share/keyrings/glyndor.gpg" 2>/dev/null); then
	echo "::error::the keyring input carries a SECRET key; refusing to package it" >&2
	exit 1
fi

# Counting keys is not the same as having a usable one. An expired or revoked
# key dearmors and counts exactly like a live one, so the build would package it
# and every client that installed it would then reject every Release signature
# this archive produces -- and the breakage reads as "the archive is broken"
# rather than "the key is expired", because nothing in the publish log mentions
# expiry.
#
# Field 2 of a `pub:` record is the validity: `e` expired, `r` revoked, `d`
# disabled. It is `-` for a key with no ownertrust assigned, which is what the
# archive key looks like in a fresh keyring, so the test is that the value is
# not one of the three -- not that it is `u`.
bad=""
while IFS= read -r line; do
	[ -n "$line" ] || continue
	validity="$(printf '%s' "$line" | cut -d: -f2)"
	fpr="$(printf '%s' "$line" | cut -d: -f5)"
	case "$validity" in
		e) bad="$bad expired:$fpr" ;;
		r) bad="$bad revoked:$fpr" ;;
		d) bad="$bad disabled:$fpr" ;;
	esac
done <<EOF_PUB
$pub_lines
EOF_PUB
if [ -n "$bad" ]; then
	echo "::error::keyring carries a key that clients cannot use:$bad" >&2
	echo "Rotate the key in keyring/glyndor-apt-key.asc before publishing." >&2
	exit 1
fi

# A key that is live today and expires next week is not an error, but shipping
# it without saying so is how the expiry arrives as a surprise. The archive
# publishes daily, so a warning in the log is seen long before it matters.
now="$(date -u +%s)"
while IFS= read -r line; do
	[ -n "$line" ] || continue
	expiry="$(printf '%s' "$line" | cut -d: -f7)"
	[ -n "$expiry" ] || continue
	days=$(( (expiry - now) / 86400 ))
	if [ "$days" -lt 30 ]; then
		echo "::warning::archive key $(printf '%s' "$line" | cut -d: -f5) expires in ${days}d" >&2
	fi
done <<EOF_EXP
$pub_lines
EOF_EXP

echo "keyring carries $key_count key(s)"

install -m 0644 "$SOURCES" "$ROOT/etc/apt/sources.list.d/glyndor.sources"
# 51 so it loads after Debian's own 50unattended-upgrades. apt appends repeated
# Allowed-Origins blocks rather than replacing them, so the operator's existing
# allowlist survives.
install -m 0644 "$UNATTENDED" "$ROOT/etc/apt/apt.conf.d/51glyndor-unattended-upgrades"

# The daily upgrade of Glyndor packages, separate from the machine's own
# unattended-upgrades schedule so that one does not decide the other.
install -m 0755 "$HERE/keyring/upgrade/glyndor-upgrade" "$ROOT/usr/lib/glyndor-archive-keyring/glyndor-upgrade"
install -m 0644 "$HERE/keyring/upgrade/glyndor-upgrade.service" "$ROOT/usr/lib/systemd/system/glyndor-upgrade.service"
install -m 0644 "$HERE/keyring/upgrade/glyndor-upgrade.timer" "$ROOT/usr/lib/systemd/system/glyndor-upgrade.timer"
install -m 0755 "$HERE/keyring/upgrade/maintainer-postinst" "$ROOT/DEBIAN/postinst"
install -m 0755 "$HERE/keyring/upgrade/maintainer-prerm" "$ROOT/DEBIAN/prerm"
install -m 0755 "$HERE/keyring/upgrade/maintainer-postrm" "$ROOT/DEBIAN/postrm"

cat > "$ROOT/DEBIAN/control" <<EOF
Package: glyndor-archive-keyring
Version: $VERSION
Architecture: all
Maintainer: Glyndor <packages@glyndor.net>
Section: utils
Priority: optional
Homepage: https://github.com/Glyndor/apt
Description: GPG key and apt source for the Glyndor repository
 Installs the signing key and source list for the Glyndor apt repository at
 https://apt.glyndor.net so Glyndor packages can be installed and kept up to
 date with apt. Key renewals are delivered through apt upgrade.
 .
 It also installs a daily timer, glyndor-upgrade.timer, that upgrades the
 packages from this archive and nothing else, so fixes for Glyndor packages
 arrive without anyone running apt by hand. Run
 systemctl disable --now glyndor-upgrade.timer to opt out; that choice survives
 upgrades of this package. The archive is also put on the unattended-upgrades
 allowlist, in /etc/apt/apt.conf.d/51glyndor-unattended-upgrades.
EOF

cat > "$ROOT/DEBIAN/conffiles" <<'EOF'
/etc/apt/sources.list.d/glyndor.sources
/etc/apt/apt.conf.d/51glyndor-unattended-upgrades
EOF

# Build reproducibly. Without this the tree's mtimes are the build time, they go
# into the .deb's tar members, and two builds of the same checkout differ in
# both content AND size (measured: 1296 vs 1298 bytes, two seconds apart).
#
# That is not cosmetic here. The version encodes when the build inputs last
# changed, so the pool filename stays the same across rebuilds while the bytes
# do not, and the publish syncs pool/ with --size-only. When a rebuild happened
# to land on the same size, the upload was skipped while reprepro had already
# put the NEW hash in the signed index, so the archive served a package its own
# index rejected. Making the build a pure function of the inputs is what earns
# the version's claim.
#
# The epoch comes from the build inputs' newest commit, so it is repository
# state and not the clock; dpkg-deb reads SOURCE_DATE_EPOCH, and the touch
# covers the tree, which install(1) stamped with the current time.
export SOURCE_DATE_EPOCH="$PKG_EPOCH"
find "$ROOT" -print0 | xargs -0 touch --no-dereference --date="@$PKG_EPOCH"

dpkg-deb --root-owner-group --build "$ROOT" \
	"$OUT_DIR/glyndor-archive-keyring.deb" >/dev/null

echo "$OUT_DIR/glyndor-archive-keyring.deb"
