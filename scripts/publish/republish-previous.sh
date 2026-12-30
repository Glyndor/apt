#!/usr/bin/env bash
#
# Publishes the package set of the previous index again, under a new index that
# is signed now, so that every client accepts it and the archive's guard against
# older indexes stays as strict as it is, unless the index the archive serves is
# dated ahead of the clock, which the run says in a notice (the roll-forward of
# recover.yml).
#
# Every .deb of that set comes from the release of its product and is proved
# before anything is built: the sha256 the archived index declares, the release
# signature with the tag it came from, and the provenance attestation, the same
# checks the publication applies to a package it admits. The keyring package is
# built here as publish.yml builds it, and is not downloaded: its row in the
# archived index is reported, not compared.
#
#   republish-previous.sh --prepare <dir> --previous <dir> --products "<spec>..." --pubkey <file> \
#       --run <id> --self <id> [--base-url <url>] [--out <dir>]
#   republish-previous.sh --publish <dir> --previous <dir> --base-url <url> --pubkey <file> [--out <dir>]
#   republish-previous.sh --verify <dir> --base-url <url> --pubkey <file> [--out <dir>]
#
# The three modes are three steps of one run: --publish stops at the record with --stop-after record, the record is
# uploaded, and --verify purges the edge and reads the archive back. --prepare does everything up to and including the
# signature, attestation and control-field checks, and holds no archive key: it downloads and parses the release
# assets. It leaves in <dir>:
#   names         the packages, one per line: the products in --products order, then the extras of EXTRA_PACKAGES
#   extras        only with extras: their names, which get no page under /install/
#   rows.tsv      the package set it proved: product, version, arch, pool path, sha256 (tab-separated)
#   debs/<product>/<product>_<version>_<arch>.deb   the .deb files the rows name
# --prepare reads the release assets. It holds no bucket credential and reads the bucket nowhere. A release is tried
# candidate by candidate, newest first, and the first whose bytes are the ones the signed index names is taken; every
# transfer is bounded by the caps of asset-caps.sh. A candidate whose bytes do not match is removed before the next one is
# downloaded, so one candidate at a time is on disk.
# --publish holds the archive key and the bucket credentials. It takes the package set from the signed kept index in
# --previous, not from <dir>: the kept index is verified with the archive key of this tree (verify_kept_index, the
# function --prepare uses), the bucket is read and the index this run would replace is named (R3), the rows are derived
# from the Packages files, and <dir> must hold exactly those rows, names and .deb files, each .deb with the sha256 and
# the size the index gives. The index built is then compared with the one served (check-index-baseline.sh): it must be
# newer, or nothing is uploaded, unless the index the archive serves is dated ahead of the clock, which the run then says
# in a notice. Every check before the upload is made before the key is used. If the served index does
# not verify with the key of this tree, that comparison is skipped with a notice: an archive whose index does not verify
# is what a recovery repairs, and the order is still held by the chain of recorded publications. A served Date that has
# not come, or cannot be read, is not a baseline either: a notice says so, and the clock is the runner's, or INDEX_NOW
# when a test sets it (the same variable check-index-baseline.sh reads). When the served Date has not come, the index
# this run publishes is dated before the one it replaces, which the notice says: an index dated in the future is one no
# client accepts. When it cannot be read, the index this run publishes is dated at the clock, and nothing says whether
# that is before the one it replaces.
#
# <id> is the id of the run of publish.yml to recover FROM: the publication whose kept index this run publishes again.
# It is not this recovery's own id, and it is not a run of recover.yml. The kept index must be the one the archive served just before
# that run, and nothing newer may have been published or recovered since: the checks, in order, before any download
# and before the archive key is used:
#   1. the kept index is the one the record of the last publication before run <id> names (R1);
#   2. the newest record is run <id>'s own, or that same publication's (R2);
#   3. the bucket does not already serve the kept index: then there is nothing to recover (R3).
# Only an absent InRelease counts as torn: whatever else the bucket serves (the bad publication's index, or one that does
# not verify with the archive key) is replaced by this run. A listing or a read of the bucket that fails for any other
# reason (access denied, a server error, a timeout, the CLI missing) refuses before the signing key is used, with the
# first line of the CLI's message: cannot read the index the archive serves: <message>.
#
# <dir> is the artifact previous-index-<attempt> that publish.yml keeps for 14 days: it holds the signed index
# (dists/stable/InRelease and the Packages it declares), served-inrelease.sha256 and served-index.tsv. Nothing in the
# artifact is taken on its word. The InRelease is verified here with the archive public key of this tree (--pubkey,
# never a key from the artifact), every file it declares is checked against the hash it gives, and the rows of the
# package set are derived from those Packages files by the parser the keep step uses (served-index-lib.sh).
# served-index.tsv is only a convenience: when it is there it must say what the signed index says, or the run refuses.
#
# This publishes the previous state again. It does not prune the installers of products that left the roster: that is
# the publication's job (publish.yml runs prune-installers.sh), and the recovery changes nothing about it.
#
# Requires gh (GH_TOKEN), aws (the bucket credentials), dpkg-deb, gpg, and in the
# environment GLYNDOR_APT_GPG_PRIVATE_KEY (the archive key) and, for the purge,
# CF_TOKEN and CF_ZONE. Every refusal before the upload is an ::error:: and exit
# 1, and nothing has been published when it comes. The read-back after the
# upload refuses the run the same way publish.yml's does.
set -euo pipefail
# A command substitution that fails fails the script, inside a function too (sha_of below).
shopt -s inherit_errexit

BUCKET=glyndor-apt
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the shared parsers, sourced from this repository
. "$ROOT/scripts/publish/served-index-lib.sh"
# shellcheck disable=SC1091 # the caps of the release assets, sourced from this repository
. "$ROOT/scripts/publish/asset-caps.sh"
# shellcheck disable=SC1091 # sourced from this repository
. "$ROOT/scripts/publish/extra-packages.sh"
RELEASE_KEY="$ROOT/keyring/glyndor-release-ed25519.b64"
export LC_ALL=C

fail() { echo "::error::$*" >&2; exit 1; }
# shellcheck disable=SC2016 # the hint names the flag in backticks, as the message reads; nothing is expanded
NOT_NEWER_HINT='this run did not publish an index that is not newer than the one being served: `accept_old_index` is not an input of this workflow; publish forward instead'
usage() {
	echo "usage: republish-previous.sh --prepare <dir> --previous <dir> --products \"<spec>...\" --pubkey <file> --run <id> --self <id> [--base-url <url>] [--out <dir>]" >&2
	echo "       republish-previous.sh --publish <dir> --previous <dir> --base-url <url> --pubkey <file> [--out <dir>] [--stop-after record]" >&2
	echo "       republish-previous.sh --verify <dir> --base-url <url> --pubkey <file> [--out <dir>]" >&2
	echo "the previous index it reads is kept for 14 days by publish.yml" >&2
	exit 2
}
sha_of() {
	local sum
	sum="$(sha256sum "$1")"
	echo "${sum%% *}"
}
# first_line <file>: the first line of what a command wrote to <file>, for a refusal that quotes it.
first_line() {
	local line=""
	IFS= read -r line < "$1" || true
	printf '%s\n' "$line"
}
# read_failed: the bucket could not be read, and nothing is signed over an index that cannot be seen.
read_failed() {
	fail "cannot read the index the archive serves: $(first_line "$WORK/aws-error")"
}
# carries <listing> <name>: the name is one line of the listing.
carries() {
	case $'\n'"$1"$'\n' in
		*$'\n'"$2"$'\n'*) return 0 ;;
		*) return 1 ;;
	esac
}

previous=""; products=""; base=""; pubkey=""; out=""; run=""; self=""; mode=""; state=""; stop_after=""
while [ "$#" -gt 0 ]; do
	[ "$#" -ge 2 ] || usage
	case "$1" in
		--previous) previous="$2" ;;
		--products) products="$2" ;;
		--base-url) base="$2" ;;
		--pubkey) pubkey="$2" ;;
		--out) out="$2" ;;
		--run) run="$2" ;;
		--self) self="$2" ;;
		--stop-after) [ "$2" = record ] || usage; stop_after="$2" ;;
		--prepare | --publish | --verify)
			[ -z "$mode" ] || usage
			mode="${1#--}"; state="$2" ;;
		*) usage ;;
	esac
	shift 2
done
[ -n "$mode" ] && [ -n "$state" ] && [ -n "$pubkey" ] || usage
if [ "$mode" = verify ]; then
	[ -n "$base" ] && [ -n "$out" ] || usage
elif [ "$mode" = prepare ]; then
	[ -n "$previous" ] && [ -n "$products" ] && [ -n "$run" ] && [ -n "$self" ] || usage
	[[ "$run" =~ ^[0-9]+$ ]] || usage
	[[ "$self" =~ ^[0-9]+$ ]] || usage
else
	[ -n "$previous" ] && [ -n "$base" ] || usage
	case "$run" in
		''|*[!0-9]*) usage ;;
	esac
fi
[ -f "$pubkey" ] || fail "archive public key $pubkey not found"
base="${base%/}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
out="${out:-$WORK/out}"


# The keyring package is the one build-keyring.sh names, read from that script.
keyring_pkg="$(sed -n 's/^Package: //p' "$ROOT/scripts/build/build-keyring.sh")"
case "$keyring_pkg" in
	"" | *$'\n'*) fail "build-keyring.sh does not name exactly one package" ;;
esac

prepare_state() {
	# --- the kept index is verified again by this run, with the archive key of this tree (served-index-lib.sh)
	# The artifact travels through GitHub's storage, so nothing the keep step checked is taken on its word.
	verify_kept_index "$previous" "$pubkey" "$WORK"
	# shellcheck disable=SC2154 # set by verify_kept_index, in served-index-lib.sh
	got_kept_sha="$kept_inrelease_sha"

	# --- the kept index is the one the archive served before run $run, and nothing newer was undone -------------------
	# The reader answers with the newest record of any run ('newest <run> <time> <sha256>') and with the newest one of a run
	# created before this one ('before <run> <time> <sha256>'); either may be 'none'.
	chain="$WORK/chain"
	"$ROOT/scripts/verify/read-publication-record.sh" --chain "$run" --self "$self" "$chain" \
		|| fail "the records of the publications cannot be read; nothing is published"
	newest_line="$(sed -n 's/^newest //p' "$chain")"
	before_line="$(sed -n 's/^before //p' "$chain")"
	[ -n "$newest_line" ] && [ -n "$before_line" ] \
		|| fail "the records of the publications answer without the newest and the one before run $run"
	case "$before_line" in
		none) fail "no publication record older than run $run: the kept index cannot be tied to what the archive served" ;;
	esac
	[ "${before_line##* }" = "$got_kept_sha" ] \
		|| fail "the kept index is not the one the archive served before run $run"
	[ "$newest_line" != none ] \
		|| fail "the records of the publications answer no newest record, but one before run $run"
	newest_run="${newest_line%% *}"
	before_run="${before_line%% *}"
	[ "$newest_run" = "$run" ] || [ "$newest_run" = "$before_run" ] \
		|| fail "run $newest_run published after run $run; recovering $run would undo it"


	# served-index.tsv is a convenience, not a source: when it is there it must say what the signed index says.
	tsv="$previous/served-index.tsv"
	if [ -f "$tsv" ]; then
		tsv_text="$(cat "$tsv")"
		[ "$tsv_text" != none ] \
			|| fail "the previous index is none: this is a first publication, so there is no package set to publish again"
		LC_ALL=C sort -u "$tsv" > "$WORK/tsv-sorted"
		cmp -s "$WORK/rows-sorted" "$WORK/tsv-sorted" \
			|| fail "served-index.tsv does not match the signed index it was kept from"
	fi

	# --- the products asked for, and the rows that name them ----------------------
	# The architectures are the ones publish.yml declares, the list its own scripts read from the same line.
	archs="$(sed -n 's/^  ARCHITECTURES: "\(.*\)"$/\1/p' "$ROOT/.github/workflows/publish.yml")"
	[ -n "$archs" ] || fail "publish.yml declares no ARCHITECTURES"

	names=()
	# A product declared as name:arch,arch is republished only for those architectures. The form is read as
	# roster-has-releases.sh reads PRODUCTS: a bare name takes every architecture of the archive.
	declare -A only_arch
	for spec in $products; do
		name="${spec%%:*}"
		case " ${names[*]} " in
			*" $name "*) fail "$name is named twice in --products" ;;
		esac
		names+=("$name")
		if [ "$spec" != "$name" ]; then
			only_arch[$name]="$(tr ',' ' ' <<<"${spec#*:}")"
		fi
	done

	# The extras of EXTRA_PACKAGES follow the products in names, so a product's release is chosen before its extras are
	# looked for in it. repo_of is the product whose repository and release a package comes from.
	declare -A repo_of
	for name in "${names[@]}"; do
		repo_of[$name]="$name"
	done
	parse_extra_packages "${EXTRA_PACKAGES:-}" "$products" "$archs" || exit 1
	local -a extras=()
	local entry owner package extra_arch repo listed_in
	for entry in "${EXTRA_ENTRIES[@]}"; do
		read -r owner package extra_arch <<< "$entry"
		if [ -z "${repo_of[$package]:-}" ]; then
			names+=("$package")
			extras+=("$package")
			repo_of[$package]="$owner"
		fi
		only_arch[$package]="${only_arch[$package]:+${only_arch[$package]} }$extra_arch"
	done

	declare -A version_of arch_seen
	rows="$WORK/rows"
	keyring_served="none"
	: > "$rows"
	while IFS=$'\t' read -r product version arch path sha size <&3; do
		case " $archs all " in
			*" $arch "*) ;;
			*) fail "the kept index names $product with an architecture that is not served: $arch" ;;
		esac
		[[ "$product" =~ ^[a-z0-9][a-z0-9+.-]*$ ]] \
			|| fail "the kept index names a package that is not a Debian name: $product"
		[[ "$version" =~ ^[0-9][A-Za-z0-9.+:~-]*$ ]] \
			|| fail "the kept index gives $product a version that is not a Debian version: $version"
		[[ "$path" =~ ^pool/[A-Za-z0-9._/+~-]+$ ]] && [[ "$path" != *..* ]] \
			|| fail "the kept index gives $product a pool path that climbs out of pool/ or has odd characters: $path"
		case "/$path" in
			*/.* | */-*) fail "the kept index gives $product a pool path with a component that starts with a dot or a dash: $path" ;;
		esac
		[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || fail "the kept index gives $product a sha256 that is not one: $sha"
		[[ "$size" =~ ^[0-9]+$ ]] || fail "the kept index gives $product a size that is not a number: $size"
		if [ "$product" = "$keyring_pkg" ]; then
			keyring_served="$version"
			continue
		fi
		case " ${names[*]} " in
			*" $product "*) ;;
			*) fail "the roster changed since that publication: the previous index holds $product, which is not in --products; the recovery has to wait until the roster is the one that index held, or the bad publication is corrected by publishing forward" ;;
		esac
		if [ -n "${only_arch[$product]:-}" ]; then
			case " ${only_arch[$product]} " in
				*" $arch "*) ;;
				*) fail "the kept index names $product with an architecture the roster does not declare: $arch" ;;
			esac
		fi
		if [ -n "${version_of[$product]:-}" ] && [ "${version_of[$product]}" != "$version" ]; then
			fail "the previous index names $product twice with different versions (${version_of[$product]} and $version)"
		fi
		[ -z "${arch_seen[$product $arch]:-}" ] || fail "the previous index names $product $arch twice"
		arch_seen[$product $arch]=1
		version_of[$product]="$version"
		printf '%s\t%s\t%s\t%s\t%s\n' "$product" "$version" "$arch" "$path" "$sha" >> "$rows"
	done 3< "$WORK/rows-sorted"
	for name in "${names[@]}"; do
		listed_in=--products
		[ "${repo_of[$name]}" = "$name" ] || listed_in=EXTRA_PACKAGES
		[ -n "${version_of[$name]:-}" ] || fail "the roster changed since that publication: $listed_in names $name, which the previous index does not hold; the recovery has to wait until the roster is the one that index held, or the bad publication is corrected by publishing forward"
	done

	# --- every product .deb is fetched and proved before anything is built --------
	declare -A tag_of
	# First pass: every release is resolved, every package fetched and every byte
	# count checked. A missing package or a different one refuses the whole run here.
	for name in "${names[@]}"; do
		version="${version_of[$name]}"
		mine="$WORK/debs/$name"
		mkdir -p "$mine"
		awk -F'\t' -v p="$name" '$1 == p' "$rows" > "$WORK/rows-$name"

		repo="${repo_of[$name]}"
		# An extra has one candidate: the release its product's bytes came from.
		if [ "$repo" = "$name" ]; then
			tags="$(gh release list --repo "Glyndor/$repo" --limit 100 --json tagName --jq '.[].tagName')" \
				|| fail "could not list the releases of Glyndor/$repo"
		else
			tags="${tag_of[$repo]}"
		fi
		printf '%s\n' "$tags" > "$WORK/tags-$name"
		# The releases are read newest first. A candidate is a release that carries the expected asset names; the first
		# candidate whose bytes are the ones the signed index names is taken, so a release rebuilt under the same names (see
		# sync-archive.sh) does not block a recovery whose bytes are under an older tag. At most ten candidates are downloaded
		# for a product, and every transfer is bounded by the caps of asset-caps.sh, before it and after it.
		tag=""; tried=0; seen_complete=0
		while IFS= read -r candidate; do
			[ -n "$candidate" ] || continue
			assets="$(gh release view "$candidate" --repo "Glyndor/$repo" --json assets --jq '.assets[] | "\(.size) \(.name)"')" \
				|| fail "could not list the assets of Glyndor/$repo $candidate"
			# The listing is read as publish.yml reads it: the size first, the name last, so a name with spaces is one name.
			listed=""
			while IFS= read -r asset_line; do
				[ -n "$asset_line" ] || continue
				asset_name="${asset_line#* }"
				if [ "$asset_name" = "$asset_line" ]; then continue; fi
				listed="$listed$asset_name"$'\n'
			done <<< "$assets"
			complete=1
			while IFS=$'\t' read -r _ _ arch _ _; do
				deb_name="${name}_${version}_${arch}.deb"
				carries "$listed" "$deb_name" && carries "$listed" "$deb_name.sig" || complete=0
			done < "$WORK/rows-$name"
			[ "$complete" = 1 ] || continue
			seen_complete=1
			[ "$tried" -lt 10 ] || break
			tried=$((tried + 1))
			# The advertised sizes are checked before anything is transferred.
			while IFS=$'\t' read -r _ _ arch _ _; do
				for asset in "${name}_${version}_${arch}.deb" "${name}_${version}_${arch}.deb.sig"; do
					size=""
					while IFS= read -r asset_line; do
						[ -n "$asset_line" ] || continue
						asset_name="${asset_line#* }"
						if [ "$asset_name" = "$asset_line" ]; then continue; fi
						if [ "$asset_name" = "$asset" ]; then size="${asset_line%% *}"; fi
					done <<< "$assets"
					case "$size" in
						''|*[!0-9]*) fail "Glyndor/$repo's release asset $asset has a non-numeric size ($size)" ;;
					esac
					cap="$(cap_for "$asset")"
					[ "$size" -le "$cap" ] \
						|| fail "Glyndor/$repo's release asset $asset advertises $size bytes, over the cap of $cap bytes for a .${asset##*.}"
				done
			done < "$WORK/rows-$name"
			# One candidate at a time is on disk: the bytes of a candidate that does not match are not kept.
			cand="$WORK/candidates/$name"
			rm -rf "$cand"
			mkdir -p "$cand"
			patterns=()
			while IFS=$'\t' read -r _ _ arch _ _; do
				deb_name="${name}_${version}_${arch}.deb"
				patterns+=(--pattern "$deb_name" --pattern "$deb_name.sig")
			done < "$WORK/rows-$name"
			gh release download "$candidate" --repo "Glyndor/$repo" --dir "$cand" "${patterns[@]}" \
				|| fail "could not download the packages of Glyndor/$repo $candidate"
			# The bytes are proved against the signed index, after the transfer and before any package is parsed.
			matched=1
			while IFS=$'\t' read -r _ _ arch _ sha; do
				deb="$cand/${name}_${version}_${arch}.deb"
				if [ ! -f "$deb" ]; then
					matched=0
					continue
				fi
				got_size="$(stat -c%s "$deb")"
				[ "$got_size" -le "$MAX_DEB_BYTES" ] \
					|| fail "Glyndor/$repo's release asset ${deb##*/} is $got_size bytes after the download, over the cap of $MAX_DEB_BYTES bytes for a .deb"
				if [ -f "$deb.sig" ]; then
					got_size="$(stat -c%s "$deb.sig")"
					[ "$got_size" -le "$MAX_SIG_BYTES" ] \
						|| fail "Glyndor/$repo's release asset ${deb##*/}.sig is $got_size bytes after the download, over the cap of $MAX_SIG_BYTES bytes for a .sig"
				fi
				[ "$(sha_of "$deb")" = "$sha" ] || matched=0
			done < "$WORK/rows-$name"
			if [ "$matched" != 1 ]; then
				rm -rf "$cand"
				continue
			fi
			mv "$cand"/* "$mine"/
			tag="$candidate"
			break
		done < "$WORK/tags-$name"
		if [ -z "$tag" ]; then
			[ "$seen_complete" = 1 ] \
				|| fail "no release of Glyndor/$repo carries $name $version for every architecture the index declares"
			fail "no release of Glyndor/$repo carries the bytes the signed index names for $name $version (tried $tried candidates)"
		fi
		tag_of[$name]="$tag"
	done

	# Second pass: the same admission the publication applies, then the control fields.
	debs=()
	for name in "${names[@]}"; do
		version="${version_of[$name]}"
		tag="${tag_of[$name]}"
		mine="$WORK/debs/$name"
		"$ROOT/scripts/verify/verify-debs.sh" --require-tag --required-like "${repo_of[$name]}" "$mine" "$RELEASE_KEY" "$name" "$tag" \
			|| fail "the .deb files of $name ($tag) do not verify against the release key"
		"$ROOT/scripts/verify/verify-attestations.sh" "${repo_of[$name]}" "$tag" "$mine" \
			|| fail "the .deb files of $name ($tag) have no provenance attestation for this release"

		# Only now is a package read: its control fields have to be the ones the index declares.
		while IFS=$'\t' read -r _ _ arch _ _; do
			deb="$mine/${name}_${version}_${arch}.deb"
			# shellcheck disable=SC2016 # dpkg-deb expands its own format fields, not the shell
			fields="$(dpkg-deb -W --showformat='${Package} ${Version} ${Architecture}' "$deb")" \
				|| fail "dpkg-deb cannot read $deb"
			[ "$fields" = "$name $version $arch" ] \
				|| fail "$deb declares '$fields', not $name $version $arch"
			debs+=("$deb")
		done < "$WORK/rows-$name"
	done

	# --- the state --prepare leaves for --publish: the rows it proved, the names and the .deb files they name -----------
	mkdir -p "$state/debs"
	printf '%s\n' "${names[@]}" > "$state/names"
	[ "${#extras[@]}" -eq 0 ] || printf '%s\n' "${extras[@]}" > "$state/extras"
	cp "$rows" "$state/rows.tsv"
	for name in "${names[@]}"; do
		mkdir -p "$state/debs/$name"
		cp "$WORK/debs/$name/"*.deb "$state/debs/$name/"
	done
	echo "prepared: the previous package set is proved for ${names[*]}; publish it with --publish $state"

}

# The packages this recovery removes: the objects the bucket holds under pool/ that the tree this run builds does not hold.
# The sync's last step deletes exactly that set (pool/ with --delete, after the new metadata is up), so the list is read from
# the bucket now, before the sync, and it covers what no index names: the package a bad publication added, a file under pool/
# that nothing names, and what a torn or unverifiable index left behind. The listing is one page of the CLI's answer, and a
# page that says it is truncated, or does not say, is refused: the packages to remove cannot be known from a part of the
# listing. Every key must have the shape the purge accepts, and the check of the removed packages covers at most
# 600 addresses, every spelling of every path counted (path_spellings): a list that cannot be purged and checked in full refuses
# before anything is replaced. The list is written to the state folder.
list_removed() {
	local f spellings
	# One page, as prune-installers.sh reads its listing. The CLI's automatic pagination merges the pages and prints no IsTruncated,
	# so it cannot say whether the listing is complete. One page holds 1,000 keys, more than the pool of this archive: a larger pool
	# is refused below and not read in part.
	if ! aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "pool/" --output json --no-paginate > "$WORK/pool-listing" 2> "$WORK/aws-error"; then
		fail "cannot list pool/ in the bucket, so the packages to remove cannot be known: $(first_line "$WORK/aws-error")"
	fi
	# The listing is one object that says it is complete: a truncated page, or two objects, would hide keys from the list.
	jq -se 'length == 1 and (.[0] | type == "object" and .IsTruncated == false)' "$WORK/pool-listing" > /dev/null \
		|| fail "the listing of pool/ in the bucket is not complete; the packages to remove cannot be known: nothing is replaced"
	# Contents, when present, is a list of objects, each with a key that is a string with no control character.
	jq -e '(if has("Contents") then .Contents else [] end) | type == "array" and all(.[]; type == "object" and (.Key | type == "string") and
		(.Key | length > 0) and (.Key | explode | all(.[]; . >= 32 and . != 127)))' "$WORK/pool-listing" > /dev/null \
		|| fail "the listing of pool/ in the bucket is not a list of keys; the packages to remove cannot be known: nothing is replaced"
	jq -r '.Contents[]?.Key' "$WORK/pool-listing" > "$WORK/bucket-keys"
	LC_ALL=C sort -u "$WORK/bucket-keys" > "$WORK/bucket-pool"
	mkdir -p "$out/public/pool"
	(cd "$out/public" && find pool -type f) | LC_ALL=C sort -u > "$WORK/built-pool"
	LC_ALL=C comm -23 "$WORK/bucket-pool" "$WORK/built-pool" > "$WORK/removed-pool"
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		pruned_path_ok "$f" || fail "the bucket holds $f under pool/, which is not a package path this recovery can remove; nothing is replaced"
	done < "$WORK/removed-pool"
	# The check requests every spelling of every path, so the bound counts spellings, not paths.
	spellings=0
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		spellings=$((spellings + $(path_spellings "$f" | wc -l)))
	done < "$WORK/removed-pool"
	[ "$spellings" -le 600 ] \
		|| fail "this recovery would check $spellings addresses, over the 600 its check covers; nothing is replaced"
	cp "$WORK/removed-pool" "$state/removed-pool.txt"
	echo "removed: $(wc -l < "$WORK/removed-pool") package(s) the bucket holds under pool/ and this run does not build"
}

# The removed packages, read through the public address after the purge: each path must answer 404 or 403 under each of its
# spellings (served-index-lib.sh: every '+' and every '~' written as it is or escaped in upper or in lower case), never 200.
# The request is the plain URL the purge names, with no query string, so the edge is asked for the object it holds. A 200 is
# retried six times, ten seconds apart as the read-back is, and then fails the step. The whole check is bounded by 600 seconds:
# at most 600 requests, one for each spelling, so the bound allows a second per request on average.
check_removed_gone() { # $1=base-url $2=the list of removed paths
	local base="$1" list="$2" path spelling url code tries started now
	started="$(date -u +%s)"
	while IFS= read -r path; do
		[ -n "$path" ] || continue
		while IFS= read -r spelling; do
			url="$base/$spelling"
			tries=0
			while :; do
				now="$(date -u +%s)"
				[ $((now - started)) -lt 600 ] \
					|| fail "the removed packages could not all be checked within 600 seconds; $url was not checked: run this workflow again"
				code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 20 "$url" 2> /dev/null || true)"
				case "$code" in
					404 | 403) break ;;
				esac
				tries=$((tries + 1))
				if [ "$tries" -ge 6 ]; then
					if [ "$code" = 200 ]; then
						fail "$url still answers 200 from the edge after six attempts: the bucket is already correct; run this workflow again and check the URL answers 404 or 403"
					fi
					fail "$url answers ${code:-no status} after six attempts, not 404 or 403; the removed package could not be checked"
				fi
				sleep 10
			done
		done < <(path_spellings "$path")
	done < "$list"
	echo "the removed packages answer 404 or 403 through $base, under every spelling the edge can hold"
}

# The purge of the edge and the read-back of the archive, after the record is written. The publish mode runs it at the end;
# the verify mode runs it alone, as the later step of a workflow that keeps the record in between. One function for both.
# installer_names: the names of the state that get a page under /install/, which is every one but the extras.
installer_names() {
	if [ -f "$state/extras" ]; then
		grep -vxF -f "$state/extras" "$state/names"
	else
		cat "$state/names"
	fi
}

verify_state() {
	[ -f "$state/names" ] || fail "--verify: $state holds no state of --prepare"
	local -a installers=()
	mapfile -t installers < <(installer_names)
	[ -f "$state/removed-pool.txt" ] \
		|| fail "--verify: $state holds no list of the packages this recovery removed (removed-pool.txt); the edge cannot be purged of them"
	if [ -s "$state/removed-pool.txt" ]; then
		echo "purging the $(wc -l < "$state/removed-pool.txt") package(s) this recovery removed"
	else
		echo "this recovery removed no package; everything under pool/ is purged all the same"
	fi
	PRUNED_PATHS="$state/removed-pool.txt" PURGE_PREFIX=pool/ "$ROOT/scripts/publish/purge-cache.sh" "$base" "$out/public" 300
	check_removed_gone "$base" "$state/removed-pool.txt"
	(cd "$out" && "$ROOT/scripts/verify/verify-installers.sh" "$base" public/install "${installers[@]}")
	"$ROOT/scripts/verify/verify-published.sh" "$base" "$pubkey" 6 10 600 "$(sha_of "$out/public/dists/stable/InRelease")"
}

publish_state() {
	# A record left by an earlier step or attempt is not this run's: it is removed, and only a record written after the
	# bucket is replaced is kept, which the output below says to the workflow.
	rm -f "$out/record/published-index"
	# --- the package set is the one the signed kept index names, read from that index and not from the state -------
	# Everything here is checked before the archive key is used: the kept index is verified with the archive key of this
	# tree, the rows are derived from its signed Packages files, and the state must be exactly those rows.
	[ -n "${GLYNDOR_APT_GPG_PRIVATE_KEY:-}" ] \
		|| fail "GLYNDOR_APT_GPG_PRIVATE_KEY is not set; nothing can be signed, so nothing is published"
	[ -f "$state/rows.tsv" ] && [ -f "$state/names" ] || fail "$state holds no state of --prepare"
	verify_kept_index "$previous" "$pubkey" "$WORK"
	# shellcheck disable=SC2154 # set by verify_kept_index, in served-index-lib.sh
	got_kept_sha="$kept_inrelease_sha"

	# --- the bucket does not already serve the kept index ----------------------------------------------------------
	# It may serve the bad publication's index, or one that does not verify: either is replaced by this run. Only the kept
	# index itself means there is nothing to recover.
	# Only an absent InRelease is torn: a listing without it, or with it that does not verify, goes on. A listing or a read
	# that fails for any other reason is refused here, before the signing key is used.
	if ! listing="$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "dists/stable/" --output json 2> "$WORK/aws-error")"; then
		read_failed
	fi
	if index_listed "$listing" stable; then
		if ! aws s3 cp "s3://$BUCKET/dists/stable/InRelease" "$WORK/bucket-InRelease" > /dev/null 2> "$WORK/aws-error"; then
			read_failed
		fi
		got_index_sha="$(sha_of "$WORK/bucket-InRelease")"
		[ "$got_index_sha" != "$got_kept_sha" ] \
			|| fail "the archive already serves the index kept by run $run; there is nothing to recover"
	fi

	keyring_served="$(awk -F'\t' -v k="$keyring_pkg" '$1 == k { print $2; exit }' "$WORK/rows-sorted")"
	[ -n "$keyring_served" ] || keyring_served=none
	awk -F'\t' -v k="$keyring_pkg" '$1 != k' "$WORK/rows-sorted" > "$WORK/derived-rows"
	cut -f1-5 "$WORK/derived-rows" | LC_ALL=C sort > "$WORK/derived-5"
	LC_ALL=C sort "$state/rows.tsv" > "$WORK/state-5"
	cmp -s "$WORK/derived-5" "$WORK/state-5" \
		|| fail "the prepared package set is not the one the kept index names"
	cut -f1 "$WORK/derived-rows" | LC_ALL=C sort -u > "$WORK/derived-names"
	LC_ALL=C sort "$state/names" | uniq -d > "$WORK/state-dups"
	if [ -s "$WORK/state-dups" ]; then
		read -r dup < "$WORK/state-dups"
		fail "the prepared product list names $dup twice"
	fi
	LC_ALL=C sort "$state/names" > "$WORK/state-names"
	cmp -s "$WORK/derived-names" "$WORK/state-names" \
		|| fail "the prepared product list is not the one the kept index names"
	mapfile -t names < "$state/names"
	# Every .deb is the one the signed index gives: its sha256 and its size, and no file the index does not name.
	debs=()
	: > "$WORK/expected-debs"
	while IFS=$'\t' read -r product version arch _ sha size; do
		deb="$state/debs/$product/${product}_${version}_${arch}.deb"
		[ -f "$deb" ] || fail "$product $version $arch is not in the state of --prepare"
		[ "$(sha_of "$deb")" = "$sha" ] \
			|| fail "the .deb of $product $version $arch differs from the row it was proved against; nothing is published"
		[ "$(stat -c%s "$deb")" = "$size" ] \
			|| fail "the .deb of $product $version $arch is not the size the kept index gives; nothing is published"
		echo "$deb" >> "$WORK/expected-debs"
		debs+=("$deb")
	done < "$WORK/derived-rows"
	find "$state/debs" -type f | LC_ALL=C sort > "$WORK/state-debs"
	LC_ALL=C sort "$WORK/expected-debs" > "$WORK/row-debs"
	cmp -s "$WORK/state-debs" "$WORK/row-debs" || fail "the state holds a .deb that its rows do not name"

	# --- the keyring is built as publish.yml builds it, and reported against the index
	# build-keyring.sh writes <dir>/<package>.deb; its stdout carries an informational line too, so the path is not read from it.
	"$ROOT/scripts/build/build-keyring.sh" "$WORK/keyring" > /dev/null \
		|| fail "build-keyring.sh did not build the keyring package"
	keyring_deb="$WORK/keyring/$keyring_pkg.deb"
	[ -f "$keyring_deb" ] || fail "build-keyring.sh did not write $keyring_pkg.deb"
	# shellcheck disable=SC2016 # dpkg-deb expands its own format field, not the shell
	built="$(dpkg-deb -W --showformat='${Version}' "$keyring_deb")"
	if [ "$built" = "$keyring_served" ]; then
		echo "keyring: $built same as served"
	else
		echo "keyring: $built replaces $keyring_served"
	fi
	debs+=("$keyring_deb")

	# --- build, upload, purge, record and read back, as publish.yml does ----------
	mkdir -p "$out"
	"$ROOT/scripts/build/build-repo.sh" --bootstrap "$keyring_deb" "$out/public" "${debs[@]}"
	# --- the index built is newer than the one the archive serves, or nothing is uploaded, unless the one the archive
	# --- serves is dated ahead of the clock (check-index-baseline.sh) ----------------------------------------------
	built="$out/public/dists/stable/InRelease"
	if [ -f "$WORK/bucket-InRelease" ] && GNUPGHOME="$WORK/gnupg" gpgv --keyring "$WORK/gnupg/pubring.kbx" --quiet \
		--output "$WORK/served-body" "$WORK/bucket-InRelease" 2> /dev/null; then
		served_date="$(sed -n 's/^Date: //p' "$WORK/served-body" | awk 'NR == 1')"
		# The clock is read once. INDEX_NOW, when a test sets it, is also the clock of check-index-baseline.sh.
		now_epoch="${INDEX_NOW:-$(date -u +%s)}"
		served_epoch=""
		[ -z "$served_date" ] || served_epoch="$(date -u -d "$served_date" +%s 2>/dev/null)" || served_epoch=""
		if [ -z "$served_epoch" ]; then
			echo "::notice::the index the archive serves has a Date that cannot be read ('$served_date'); it is not used as the baseline" >&2
			echo none > "$WORK/served-record"
		elif [ "$served_epoch" -gt "$now_epoch" ]; then
			echo "::notice::the index the archive serves is dated $((served_epoch - now_epoch)) seconds ahead of this clock; it is not used as the baseline, and the index this recovery publishes will be dated before the one it replaces" >&2
			echo none > "$WORK/served-record"
		else
			printf '%s %s\n' "$(date -u -d "@$served_epoch" +%Y-%m-%dT%H:%M:%SZ)" "$(sha_of "$WORK/bucket-InRelease")" > "$WORK/served-record"
		fi
		GNUPGHOME="$WORK/gnupg" gpgv --keyring "$WORK/gnupg/pubring.kbx" --quiet --output "$WORK/built-body" "$built" \
			|| fail "the index this recovery built does not verify against the archive key"
		INDEX_RECORD="$WORK/served-record" INDEX_NOW="$now_epoch" "$ROOT/scripts/verify/check-index-baseline.sh" "$WORK/built-body" "$built" \
			> "$WORK/baseline" 2>&1 \
			|| { read -r reason < "$WORK/baseline" || true; echo "$NOT_NEWER_HINT" >&2; fail "the index this recovery built is not newer than the index the archive serves; nothing is uploaded: $reason"; }
		[ "$(sha_of "$built")" != "$(sha_of "$WORK/bucket-InRelease")" ] \
			|| { echo "$NOT_NEWER_HINT" >&2; fail "the index this recovery built is the index the archive serves; nothing is uploaded"; }
	else
		echo "::notice::the archive serves no index that verifies, so the index this recovery built has nothing to be newer than"
	fi
	list_removed
	local -a installers=()
	mapfile -t installers < <(installer_names)
	(cd "$out" && "$ROOT/scripts/build/build-installers.sh" public/install "${installers[@]}")
	(cd "$out" && "$ROOT/scripts/publish/sync-archive.sh")
	# From here the bucket holds the index this run built. The record of it is written at once, and the output that tells
	# the workflow comes last: the workflow keeps the record only when that output says it was written.
	record_out="$("$ROOT/scripts/verify/write-publication-record.sh" "$out/public/dists/stable/InRelease" "$out/record" 2>&1)" \
		|| fail "the bucket was replaced by this run and no record was written: run the recovery again; its second attempt publishes the same package set under a newer index and writes the record. The reason: ${record_out//::error::/}"
	printf '%s\n' "$record_out"
	[ -z "${GITHUB_OUTPUT:-}" ] || echo "record=written" >> "$GITHUB_OUTPUT" \
		|| fail "the bucket was replaced by this run and its record was written, but the workflow was not told: run the recovery again"
	if [ "$stop_after" = record ]; then
		echo "the bucket is replaced and the record is written; the purge and the read-back are left to the verify step"
		return 0
	fi
	verify_state

	signed_at="$(awk '/^Date: / { sub(/^Date: /, ""); print; exit }' "$out/public/dists/stable/InRelease")"
	echo "republished: the previous package set, signed again at $signed_at"

}

case "$mode" in
	prepare) prepare_state ;;
	publish) publish_state ;;
	verify) verify_state ;;
esac
