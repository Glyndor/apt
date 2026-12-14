#!/usr/bin/env bash
#
# Say whether the newest release of each product of the roster is already in the served
# archive, and what the hourly publication must do about a product that is not.
#
# Usage: unpublished-release.sh <publish.yml> <base-url>
#   env: GH_TOKEN            read access to public releases and to this repository's workflow runs
#        GITHUB_REPOSITORY   owner/name of this repository (whose publish.yml runs are read)
#        ROSTER_ORG          organisation of the products, default Glyndor
#        GITHUB_OUTPUT       when set, the line `verdict=<word>` is appended to it
#        UNPUBLISHED_NOW     the time taken as now, for the tests; default the clock
#                            (a UTC time like 2026-12-13T12:00:00Z)
#
# I read the index without checking its signature, on purpose. The verdict only starts or does
# not start a publication, and the publication verifies everything itself. A forged index can at
# worst start a publication that changes nothing, or delay one until the daily run. It could also
# raise a `stuck` that is not true, or hide one, until the daily run and the signed health check
# say otherwise.
#
# A product is `same` when every architecture it declares serves at least one version and all of
# them equal the tag of its newest release, without one leading `v`. Versions are compared the way
# scripts/verify/verify-debs.sh compares them: an epoch goes, and a Debian revision goes only when
# it starts with a digit, so `7.0.3-rc1` is not `7.0.3`.
#
# The verdict is the last line of stdout:
#   current   no product is behind (exit 0)
#   stuck     a publish run that succeeded after that release did not carry the product, or
#             three runs after it ended without success, or a run has not ended in two hours
#             (exit 1)
#   waiting   a publish run younger than two hours is queued or under way; the next hour looks
#             again (exit 0)
#   dispatch  a product is behind and no publish run created after the newest release among the
#             products that are behind has succeeded; one or two that failed or were cancelled
#             are tried again (exit 0)
# Exit 2 when the answer could not be obtained: never a pass, and never `current`.
set -uo pipefail
export LC_ALL=C

usage="usage: unpublished-release.sh <publish.yml> <base-url>"
if [ "$#" -ne 2 ]; then
	echo "$usage" >&2
	exit 2
fi
workflow="$1"
base_url="$2"
org="${ROSTER_ORG:-Glyndor}"

work="$(mktemp -d)" || {
	echo "::error::unpublished-release: cannot create a working directory" >&2
	exit 2
}
trap 'rm -rf "$work"' EXIT

fail() {
	echo "::error::unpublished-release: $*" >&2
	exit 2
}

# The time taken as now. A run younger than two hours may still be under way; an older one that
# has not ended is taken as one that never will be.
now="${UNPUBLISHED_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
[[ "$now" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail "UNPUBLISHED_NOW is not a UTC time like 2026-12-13T12:00:00Z"
limit="$(date -u -d "@$(( $(date -u -d "$now" +%s) - 7200 ))" +%Y-%m-%dT%H:%M:%SZ)" || fail "cannot compute the time two hours before $now"

# The same reading of the roster as scripts/verify/roster-has-releases.sh.
line() { { grep -oE "^[[:space:]]*$1:[[:space:]]*\"[^\"]*\"" "$workflow" 2>/dev/null || true; } | head -1 | sed 's/.*"\(.*\)"/\1/'; }
specs="$(line PRODUCTS)"
archs_all="$(line ARCHITECTURES)"
if [ -z "$specs" ] || [ -z "$archs_all" ]; then
	fail "no PRODUCTS or ARCHITECTURES list in $workflow"
fi
for arch in $archs_all; do
	[[ "$arch" =~ ^[a-z0-9]+$ ]] || fail "'$arch' in ARCHITECTURES is not an architecture name"
done

# One index per architecture, read once. An index that cannot be read, or reads empty, stops the
# run: an unreadable archive is never taken for "nothing new".
for arch in $archs_all; do
	url="$base_url/dists/stable/main/binary-$arch/Packages"
	curl -fsS --retry 2 --retry-all-errors --retry-delay 2 --max-time 60 "$url" >"$work/index-$arch" \
		|| fail "could not read $url, so what the archive serves is not known"
	[ -s "$work/index-$arch" ] || fail "$url returned no content, so what the archive serves is not known"
done

# The Version of each stanza whose Package is exactly the product name.
versions_of() { # <index file> <product>
	awk -v p="$2" '
		/^$/ { cur = "" }
		$1 == "Package:" { cur = $2 }
		$1 == "Version:" && cur == p { print $2 }
	' "$1"
}

# The upstream part of a served version, compared with the tag.
normalise() { # <version>
	local v="$1"
	if [[ "$v" =~ ^[0-9]+: ]]; then
		v="${v#*:}"
	fi
	if [[ "$v" == *-* ]]; then
		local rev="${v##*-}"
		if [[ "$rev" =~ ^[0-9] ]]; then
			v="${v%-*}"
		fi
	fi
	printf '%s' "$v"
}

behind_rows=()
err="$work/err"
for spec in $specs; do
	p="${spec%%:*}"
	if [ "$spec" = "$p" ] || [ "${spec#*:}" = all ]; then
		archs="$archs_all"
	else
		archs="$(tr ',' ' ' <<<"${spec#*:}")"
	fi
	[[ "$p" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "the roster names '$p', which is not a plain product name"
	for a in $archs; do
		[[ "$a" =~ ^[a-z0-9]+$ ]] || fail "the roster gives $p the architecture '$a', which is not a plain name"
	done

	out="$(gh release view --repo "$org/$p" --json tagName,publishedAt --jq '.tagName, .publishedAt' 2>"$err")" \
		|| fail "could not read the newest release of $org/$p: $(head -c 200 "$err")"
	tag="$(sed -n 1p <<<"$out")"
	published="$(sed -n 2p <<<"$out")"
	if [ -z "$tag" ] || [ -z "$published" ] || [ "$published" = null ]; then
		fail "the newest release of $org/$p has no tag or no publication date"
	fi
	want="${tag#v}"

	all=""
	same=1
	for arch in $archs; do
		[ -s "$work/index-$arch" ] || fail "$p declares $arch, which ARCHITECTURES does not list"
		found=0
		while IFS= read -r v; do
			[ -n "$v" ] || continue
			found=1
			n="$(normalise "$v")"
			all="$all$n"$'\n'
			[ "$n" = "$want" ] || same=0
		done < <(versions_of "$work/index-$arch" "$p")
		[ "$found" -eq 1 ] || same=0
	done

	served="$(printf '%s' "$all" | sed '/^$/d' | sort -u | paste -sd, -)"
	[ -n "$served" ] || served=not-served
	if [ "$same" -eq 1 ]; then
		state=same
	else
		state=behind
		behind_rows+=("$p"$'\t'"$want"$'\t'"$published"$'\t'"$served")
	fi
	echo "$p $want $served $state"
done

emit() { # <verdict>
	echo "verdict=$1"
	if [ -n "${GITHUB_OUTPUT:-}" ]; then
		echo "verdict=$1" >>"$GITHUB_OUTPUT" || fail "could not write the verdict to GITHUB_OUTPUT"
	fi
}

if [ "${#behind_rows[@]}" -eq 0 ]; then
	emit current
	exit 0
fi

[ -n "${GITHUB_REPOSITORY:-}" ] || fail "GITHUB_REPOSITORY is not set, and the publish runs of this repository are needed to decide"
if ! runs="$(gh run list --repo "$GITHUB_REPOSITORY" --workflow publish.yml --branch main --limit 20 --json status,conclusion,createdAt 2>"$err")"; then
	fail "could not list the publish runs of $GITHUB_REPOSITORY: $(head -c 200 "$err")"
fi
if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$runs"; then
	fail "the publish runs of $GITHUB_REPOSITORY are not a list"
fi

# An overdue run decides before a recent one: a newer run queued behind it must not hide it.
if jq -e --arg limit "$limit" 'any(.[]; .status != "completed" and .createdAt < $limit)' >/dev/null 2>&1 <<<"$runs"; then
	IFS=$'\t' read -r created status < <(jq -r '[.[] | select(.status != "completed")] | sort_by(.createdAt) | .[0] | "\(.createdAt)\t\(.status)"' <<<"$runs")
	echo "::error::a publish run created $created has not ended in two hours (status $status); a publication that does not end carries nothing, and I start no other on top of it" >&2
	emit stuck
	exit 1
fi

if jq -e 'any(.[]; .status != "completed")' >/dev/null 2>&1 <<<"$runs"; then
	emit waiting
	exit 0
fi

# The newest release among the products that are behind.
newest=""
for row in "${behind_rows[@]}"; do
	pub="$(cut -f3 <<<"$row")"
	if [ -z "$newest" ] || [[ "$pub" > "$newest" ]]; then
		newest="$pub"
	fi
done

# The runs created after that release that have ended.
after="$(jq -c --arg n "$newest" '[.[] | select(.status == "completed" and .createdAt > $n)]' <<<"$runs")"

if jq -e 'any(.[]; .conclusion == "success")' >/dev/null 2>&1 <<<"$after"; then
	for row in "${behind_rows[@]}"; do
		IFS=$'\t' read -r p want published served <<<"$row"
		echo "::error::$org/$p: release $want (published $published) is still behind, and the archive serves $served; a publish run was created after the newest release that is behind, and the publish did not carry it" >&2
	done
	emit stuck
	exit 1
fi

unsuccessful="$(jq '[.[] | select(.conclusion != "success")] | length' <<<"$after")"
if [ "$unsuccessful" -ge 3 ]; then
	for row in "${behind_rows[@]}"; do
		IFS=$'\t' read -r p want published served <<<"$row"
		echo "::error::$org/$p: release $want (published $published) is still behind, and the archive serves $served; $unsuccessful publish runs created after it ended without success, so I start no other" >&2
	done
	emit stuck
	exit 1
fi

if [ "$unsuccessful" -ge 1 ]; then
	IFS=$'\t' read -r created conclusion < <(jq -r '[.[] | select(.conclusion != "success")] | sort_by(.createdAt) | last | "\(.createdAt)\t\(.conclusion)"' <<<"$after")
	echo "::warning::the publish run created $created ended in $conclusion; starting another" >&2
fi

emit dispatch
exit 0
