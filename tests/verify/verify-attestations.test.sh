#!/usr/bin/env bash
#
# scripts/verify/verify-attestations.sh admits a .deb only when
# `gh attestation verify` passes for its release, and the step of publish.yml
# that calls it has to stop the publish when it does not.
#
# gh is a stub that records its arguments and fails when told to, so what is
# pinned here is what gh is asked and what is done with its answer.
#
# Requires: python3 (standard library only).
set -u

HERE="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$HERE/scripts/verify/verify-attestations.sh"
WF="$HERE/.github/workflows/publish.yml"
STEP="Verify product .deb provenance attestations"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
SHA=0123456789abcdef0123456789abcdef01234567

check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		echo "ok    $1"; pass=$((pass + 1))
	else
		echo "FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"
		fail=$((fail + 1))
	fi
}

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$1" in
	api) [ -z "${GH_API_FAIL:-}" ] || exit 1; echo "$GH_SHA" ;;
	attestation) case "$3" in *"${GH_REJECT:-none-rejected}"*) exit 1 ;; esac ;;
	*) exit 2 ;;
esac
STUB
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" GH_LOG="$WORK/gh.log" GH_SHA="$SHA"

release() { # <name> <product> -> prints a directory with two .deb files
	local d="$WORK/$1"
	mkdir -p "$d"
	: > "$d/$2_1.0.0_amd64.deb"
	: > "$d/$2_1.0.0_arm64.deb"
	echo "$d"
}

run() { # <product> <tag> <dir> -> sets rc; output in $WORK/out
	: > "$GH_LOG"
	rc=0
	bash "$SCRIPT" "$@" > "$WORK/out" 2>&1 || rc=$?
}

asked() { # <product> <file> <source ref> -> number of exact verify calls
	grep -cxF "attestation verify $2 --repo Glyndor/$1 --signer-workflow Glyndor/$1/.github/workflows/release.yml --source-ref $3 --source-digest $SHA --deny-self-hosted-runners" "$GH_LOG"
}

D="$(release ok podup)"; run podup v1.0.0 "$D"
check "verified packages are admitted" "0" "$rc"
check "the amd64 package is bound to repo, workflow, tag and commit" "1" "$(asked podup "$D/podup_1.0.0_amd64.deb" refs/tags/v1.0.0)"
check "so is the arm64 package" "1" "$(asked podup "$D/podup_1.0.0_arm64.deb" refs/tags/v1.0.0)"
check "the commit is the one the release tag points at" "1" "$(grep -cxF "api repos/Glyndor/podup/commits/refs/tags/v1.0.0 --jq .sha" "$GH_LOG")"

D="$(release dispatch podman)"; run podman v6.2.1+r6 "$D"
check "podman is admitted" "0" "$rc"
check "podman is bound to main, where its release is dispatched" "1" "$(asked podman "$D/podman_1.0.0_amd64.deb" refs/heads/main)"

for arch in amd64 arm64; do
	D="$(release "bad-$arch" epistle)"; GH_REJECT="_$arch.deb" run epistle v1.0.0 "$D"
	check "a $arch package whose verification fails is refused" "1" "$rc"
	check "and the refusal names it" "1" "$(grep -c "attestation of epistle_1.0.0_$arch.deb does not verify" "$WORK/out")"
done

D="$(release noapi podup)"; GH_API_FAIL=1 run podup v1.0.0 "$D"
check "a tag whose commit cannot be resolved is refused" "1" "$rc"
D="$(release short podup)"; GH_SHA=abc123 run podup v1.0.0 "$D"
check "a commit that is not a full SHA is refused" "1" "$rc"
check "and nothing is verified against it" "0" "$(grep -c '^attestation' "$GH_LOG")"
D="$(release unknown newproduct)"; run newproduct v1.0.0 "$D"
check "a product with no recorded workflow is refused" "1" "$rc"
D="$(release notag podup)"; run podup "" "$D"
check "an empty tag is refused" "1" "$rc"
mkdir -p "$WORK/empty"; run podup v1.0.0 "$WORK/empty"
check "a directory with no .deb is refused" "1" "$rc"

# Every product the workflow publishes has to be known to the script.
products="$(sed -n 's/^  PRODUCTS: "\(.*\)"$/\1/p' "$WF")"
check "PRODUCTS was read from the workflow" "1" "$([ -n "$products" ] && echo 1 || echo 0)"
for spec in $products; do
	p="${spec%%:*}"
	D="$(release "roster-$p" "$p")"; run "$p" v1.0.0 "$D"
	check "$p, in PRODUCTS, has a recorded release workflow" "0" "$rc"
done

extract() { # <workflow file> -> the run: body of the step, dedented
	python3 -I - "$1" "$STEP" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
start = next(i for i, l in enumerate(lines) if l.strip() == "- name: " + sys.argv[2])
run = next(i for i, l in enumerate(lines) if i > start and l.strip() == "run: |")
for line in lines[run + 1:]:
	if line.strip() and not line.startswith(" " * 10):
		break
	print(line[10:])
PY
}

run_step() { # <step file> -> sets rc, in a sandbox holding one product release
	local d="$WORK/sandbox"
	rm -rf "$d"; mkdir -p "$d/scripts/verify" "$d/scripts/publish" "$d/debs/podup" "$d/debs/podup-extra" "$d/tags"
	cp "$SCRIPT" "$d/scripts/verify/"
	cp "$HERE/scripts/publish/extra-packages.sh" "$d/scripts/publish/"
	echo "${EXTRA:-}" > "$d/scripts/publish/extra-packages.txt"
	: > "$d/debs/podup/podup_1.0.0_amd64.deb"
	: > "$d/debs/podup-extra/podup-extra_1.0.0_all.deb"
	echo v1.0.0 > "$d/tags/podup"
	: > "$GH_LOG"
	rc=0
	(cd "$d" && PRODUCTS="podup:amd64" ARCHITECTURES="amd64" bash "$1" > "$WORK/out" 2>&1) || rc=$?
}

extract "$WF" > "$WORK/step.sh"
run_step "$WORK/step.sh"
check "the publish step admits a verified package" "0" "$rc"
GH_REJECT=_amd64.deb run_step "$WORK/step.sh"
check "the publish step stops when verification fails" "1" "$rc"

check "with no extra declared, only the product is verified" "0" "$(grep -c 'podup-extra' "$GH_LOG")"
EXTRA=podup=podup-extra:all run_step "$WORK/step.sh"
check "the publish step admits a verified extra" "0" "$rc"
check "bound to the product's repo, workflow and tag" "1" "$(asked podup debs/podup-extra/podup-extra_1.0.0_all.deb refs/tags/v1.0.0)"
EXTRA=podup=podup-extra:all GH_REJECT=_all.deb run_step "$WORK/step.sh"
check "the publish step stops when an extra's attestation fails" "1" "$rc"

# The control: with the call replaced by true, the failing one passes.
sed 's|^\( *\)\./scripts/verify/verify-attestations\.sh .*|\1true|' "$WF" > "$WORK/publish-cut.yml"
check "the sabotage changed the workflow" "1" "$(cmp -s "$WF" "$WORK/publish-cut.yml" && echo 0 || echo 1)"
extract "$WORK/publish-cut.yml" > "$WORK/step-cut.sh"
GH_REJECT=_amd64.deb run_step "$WORK/step-cut.sh"
check "without the call, the failing package is admitted (the refusal is the call's)" "0" "$rc"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${0##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
