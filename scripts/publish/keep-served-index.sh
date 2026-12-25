#!/usr/bin/env bash
# Keeps the index the archive serves now, before a publication replaces it, so a
# recovery can publish the exact same package set again under a signed index
# (recover.yml, through republish-previous.sh). That index is dated after the one
# it replaces, unless the one the archive serves is dated ahead of the clock,
# which the recovery says in a notice, or the Date of the one the archive serves
# cannot be read, which it says in a notice too: the recovery then publishes the
# index it built at the clock and does not say which of the two is the newer.
#
# It only reads the bucket. It downloads the InRelease and verifies its signature with the archive key; Release and
# Release.gpg are not read by anything, so they are not downloaded. Then it downloads every index file the signed
# InRelease declares, and each one is checked against the size and sha256 that signature gives it before anything is
# read out of it.
#
# usage: keep-served-index.sh <out-dir> [<pubkey-file>]
#
# Only the bucket's listing and the signature stop the publication: a listing that fails, an InRelease that does not
# verify with the archive key, and the configuration. Anything else about what the bucket serves is judged as not kept:
# an InRelease that is missing or cannot be downloaded while other index files are there, a declared file that is
# missing or not what is declared, a path the signature declares that is not a plain path, and a stanza that cannot be
# read. The publication then goes ahead, as it did before this step existed, with served-index.tsv "none", and a
# recovery refuses it.
#
# <out-dir>/dists/stable/ holds the downloaded files. <out-dir>/served-index.tsv
# has one line per package, "<product> <version> <arch> <pool path> <sha256>
# <size>", or the single word "none" on a first publication. <out-dir>/served-
# inrelease.sha256 holds the sha256 of the InRelease that was kept.
#
# Fails closed: a missing credential, a signature that does not verify, or a
# file whose bytes disagree with the signed index is an error and exit 1.
set -euo pipefail
# A command substitution that fails fails the script, inside a function too (sha_of below).
shopt -s inherit_errexit

BUCKET=glyndor-apt
DIST=stable
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the shared parsers, sourced from this repository
. "$ROOT/scripts/publish/served-index-lib.sh"

fail() { echo "::error::$*"; exit 1; }
# served_unkept <reason>: the served index is not kept, and the publication goes on with "none" in its place.
served_unkept() {
	echo "::warning::the served index cannot be kept: $*; this publication keeps none, and a recovery cannot read it"
	printf 'none\n' > "$OUT/served-index.tsv"
	rm -f "$OUT/served-inrelease.sha256"
	echo "kept no served index"
	exit 0
}

sha256_of() {
	local sum
	sum="$(sha256sum "$1")"
	echo "${sum%% *}"
}


# packages_of <Packages-file>
# Emits "<product> <version> <arch> <pool path> <sha256> <size>" for every stanza.
# Copied from declared_packages in scripts/verify/verify-published.sh, extended
# with the Package, Version and Architecture fields this file keeps.

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "usage: keep-served-index.sh <out-dir> [<pubkey-file>]" >&2; exit 2; }
OUT="$1"
PUBKEY="${2:-$ROOT/keyring/glyndor-apt-key.asc}"
[ -f "$PUBKEY" ] || fail "archive public key $PUBKEY not found"

# The same credential and CLI checks as sync-archive.sh: the endpoint must come
# from the environment, and a CLI too old to read it is refused.
for v in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL; do
	[ -n "${!v:-}" ] || fail "$v is not configured."
done
cli_version="$(aws --version 2>&1 || true)"
cli="$(sed -n 's|^aws-cli/\([0-9]*\)\.\([0-9]*\)\..*|\1 \2|p' <<< "$cli_version")"
read -r cli_major cli_minor <<< "$cli" || true
reads_endpoint_url() {
	case "${cli_major:-}" in
		2) [ "${cli_minor:-0}" -ge 13 ] ;;
		1) [ "${cli_minor:-0}" -ge 29 ] ;;
		*) false ;;
	esac
}
reads_endpoint_url || fail "this AWS CLI (${cli_version%%$'\n'*}) does not read AWS_ENDPOINT_URL; refusing to read from an endpoint it would ignore."
for v in AWS_ENDPOINT_URL_S3 AWS_IGNORE_CONFIGURED_ENDPOINT_URLS; do
	[ -z "${!v+set}" ] || fail "$v is set, and it would decide the S3 endpoint instead of AWS_ENDPOINT_URL; refusing to read."
done

WORK="$(mktemp -d)"
GNUPGHOME="$(mktemp -d)"
export GNUPGHOME
chmod 700 "$GNUPGHOME"
cleanup() {
	timeout 10 gpgconf --homedir "$GNUPGHOME" --kill all > /dev/null 2>&1 || true
	rm -rf "$WORK" "$GNUPGHOME"
}
trap cleanup EXIT


# A first publication has no index yet: the bucket lists no InRelease under the prefix.
listing="$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "dists/$DIST/" --output json)" \
	|| fail "could not list the bucket for the served index"
mkdir -p "$OUT/dists/$DIST"
if ! index_listed "$listing" "$DIST"; then
	case "$listing" in
		*'"Key": "dists/'"$DIST"'/'*)
			served_unkept "dists/$DIST/InRelease is not in the bucket, but other files of the index are" ;;
		*)
			# A first publication: the bucket holds no index at all.
			printf 'none\n' > "$OUT/served-index.tsv"
			echo "no index is served yet"
			exit 0 ;;
	esac
fi
# Only the InRelease is read: it is the file whose signature is verified. Release and Release.gpg are not read by
# anything, so the bucket is not asked for them.
aws s3 cp "s3://$BUCKET/dists/$DIST/InRelease" "$OUT/dists/$DIST/InRelease" > /dev/null \
	|| served_unkept "dists/$DIST/InRelease cannot be downloaded"

gpg --batch --quiet --import "$PUBKEY" || fail "could not import the archive public key from $PUBKEY"
gpgv --keyring "$GNUPGHOME/pubring.kbx" --quiet --output "$WORK/Release" "$OUT/dists/$DIST/InRelease" \
	|| fail "the served InRelease does not verify against the archive key"
declared_files "$WORK/Release" > "$WORK/declared"

: > "$WORK/packages"
while read -r sum size path <&3; do
	case "$path" in
		/* | . | .. | ./* | ../* | */. | */.. | */./* | */../* | *//*)
			served_unkept "the signed index declares a path that is not a plain relative path: $path" ;;
	esac
	case "$path" in
		*[!A-Za-z0-9._/+~-]*) served_unkept "the signed index declares a path with unexpected characters: $path" ;;
	esac
	case "/$path" in
		*/.* | */-*) served_unkept "the signed index declares a path with a component that starts with a dot or a dash: $path" ;;
	esac
	mkdir -p "$(dirname "$OUT/dists/$DIST/$path")"
	aws s3 cp "s3://$BUCKET/dists/$DIST/$path" "$OUT/dists/$DIST/$path" > /dev/null \
		|| served_unkept "$path is declared by the signed index but cannot be downloaded"
	got_size="$(stat -c%s "$OUT/dists/$DIST/$path")"
	[ "$got_size" = "$size" ] || served_unkept "size mismatch: $path (signed $size)"
	got_hash="$(sha256_of "$OUT/dists/$DIST/$path")"
	[ "$got_hash" = "$sum" ] || served_unkept "hash mismatch: $path (signed $sum)"
	case "${path##*/}" in
		Packages) packages_of "$OUT/dists/$DIST/$path" >> "$WORK/packages" || served_unkept "could not read $path" ;;
	esac
done 3< "$WORK/declared"

LC_ALL=C sort -u "$WORK/packages" > "$OUT/served-index.tsv"
sha256_of "$OUT/dists/$DIST/InRelease" > "$OUT/served-inrelease.sha256"

packages="$(wc -l < "$OUT/served-index.tsv")"
index_files="$(wc -l < "$WORK/declared")"
echo "kept the served index: $packages package(s), $index_files index file(s)"
