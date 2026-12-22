#!/usr/bin/env bash
#
# Admit the .deb files of one product release only if each carries a provenance
# attestation made for that release.
#
#   verify-attestations.sh <product> <tag> <dir>
#
# The release signature says who holds the release key; it says nothing about
# where the bytes were built. The attestation is tied to this release, not only
# to the product: the repository, the workflow that made it, the ref it ran for
# and the commit the release tag points at, so a valid attestation of another
# release of the same product does not pass for this one. Attestations made on
# a self-hosted runner are refused.
#
# Requires: gh, with a token in GH_TOKEN.
set -euo pipefail

die() { echo "::error::verify-attestations: $*" >&2; exit 1; }

[ "$#" -eq 3 ] || die "usage: verify-attestations.sh <product> <tag> <dir>"
product="$1"; tag="$2"; dir="$3"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(\+r[0-9]+)?$ ]] || die "tag '$tag' of $product is not vX.Y.Z or vX.Y.Z+rN"

# The release workflow of each product and the ref it runs for. `tag`: the
# product releases from its tag. A full ref: it releases from a dispatch of that
# branch and tags afterwards. A product that is not listed is refused.
case "$product" in
	podup | epistle | epistle-panel) workflow=release.yml source_ref=tag ;;
	podman) workflow=release.yml source_ref=refs/heads/main ;;
	*) die "no release workflow is recorded for $product; add it here before it joins PRODUCTS" ;;
esac
[ "$source_ref" != tag ] || source_ref="refs/tags/$tag"

repo="Glyndor/$product"
debs=()
while IFS= read -r -d '' deb; do
	debs+=("$deb")
done < <(find "$dir" -mindepth 1 -maxdepth 1 -name '*.deb' -print0)
[ "${#debs[@]}" -gt 0 ] || die "there is no .deb of $product in $dir"

commit="$(timeout 60 gh api "repos/$repo/commits/refs/tags/$tag" --jq .sha)" \
	|| die "cannot resolve the commit of $tag in $repo"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "the commit of $tag in $repo is not a full SHA"

for deb in "${debs[@]}"; do
	timeout 120 gh attestation verify "$deb" \
		--repo "$repo" \
		--signer-workflow "$repo/.github/workflows/$workflow" \
		--source-ref "$source_ref" \
		--source-digest "$commit" \
		--deny-self-hosted-runners > /dev/null \
		|| die "the provenance attestation of ${deb##*/} does not verify against $repo's $workflow for $tag"
	echo "attestation verified: ${deb##*/} ($repo $tag)"
done
