#!/usr/bin/env bash
#
# Behaviour tests for scripts/monitoring/unpublished-release.sh. The script decides whether the
# hourly publication has to start for a release the archive does not serve yet, and a wrong
# answer either way costs something: a missed release stays unpublished until someone notices,
# and a publish that is started for nothing spends a run. So the cases plant each condition and
# require the exact verdict, exit status and text, and the green cases mean something only because
# the red ones show the script can tell the difference.
#
# Both outside calls are stubs on PATH. `gh` answers the release and the run list from fixture
# files; `curl` answers the index of each architecture from a fixture, or fails for the one a
# case names. Every curl call is logged, so a case can show that each carries --max-time. No case
# touches the network.
#
# Requires: bash, awk, jq, sed.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$HERE/scripts/monitoring/unpublished-release.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BASE="https://apt.test.invalid"

pass=0
fail=0

check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		echo "ok    $1"
		pass=$((pass + 1))
	else
		echo "FAIL  $1"
		echo "        expected: $2"
		echo "        actual:   $3"
		fail=$((fail + 1))
	fi
}

contains() { # <text> <file> -> yes or no
	if grep -qF -- "$1" "$2"; then echo yes; else echo no; fi
}

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$LOG"
case "$1 $2" in
	"release view")
		repo=""
		while [ "$#" -gt 0 ]; do
			if [ "$1" = --repo ]; then repo="$2"; fi
			shift
		done
		p="${repo#*/}"
		if [ "${STUB_GH_FAIL_PRODUCT:-}" = "$p" ]; then
			echo "HTTP 502: Bad Gateway" >&2
			exit 1
		fi
		if [ ! -f "$FIX/release-$p" ]; then
			echo "release not found" >&2
			exit 1
		fi
		cat "$FIX/release-$p" ;;
	"run list")
		if [ -n "${STUB_RUNS_FAIL:-}" ]; then
			echo "HTTP 502: Bad Gateway" >&2
			exit 1
		fi
		cat "$FIX/runs.json" ;;
	*)
		echo "stub gh: unexpected call: $*" >&2
		exit 99 ;;
esac
STUB
cat > "$WORK/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$LOG"
for url; do :; done
arch="${url%/Packages}"
arch="${arch##*/binary-}"
if [ -n "${STUB_CURL_FAIL:-}" ] && [ "$arch" = "$STUB_CURL_FAIL" ]; then
	exit 22
fi
[ -f "$FIX/index-$arch" ] || exit 22
cat "$FIX/index-$arch"
STUB
chmod +x "$WORK/bin/gh" "$WORK/bin/curl"

RUN_OK='[{"status":"completed","conclusion":"success","createdAt":"2026-12-13T06:00:00Z"}]'

# reset <PRODUCTS>: a fresh roster, the default fixtures (every product served at its tag, one
# completed run at 06:00 on 13 December) and no stub toggles.
reset() {
	rm -rf "$WORK/fix"
	mkdir -p "$WORK/fix"
	: >"$WORK/calls.log"
	rm -f "$WORK/out" "$WORK/err" "$WORK/gho"
	unset STUB_CURL_FAIL STUB_GH_FAIL_PRODUCT STUB_RUNS_FAIL GITHUB_OUTPUT
	export GITHUB_REPOSITORY=Glyndor/apt
	export ROSTER_ORG=Glyndor
	export GH_TOKEN=test-token
	export UNPUBLISHED_NOW=2026-12-13T12:00:00Z
	export PATH="$WORK/bin:$PATH"
	export LOG="$WORK/calls.log"
	export FIX="$WORK/fix"
	printf 'env:\n  ARCHITECTURES: "amd64 arm64"\n  PRODUCTS: "%s"\n' "$1" >"$WORK/publish.yml"
	release podup v7.0.3 2026-12-13T09:00:00Z
	release epistle v0.18.1 2026-12-13T09:00:00Z
	release podman v6.2.1+r6 2026-12-13T09:00:00Z
	index amd64 podup:7.0.3 epistle:0.18.1 podman:6.2.1+r6
	index arm64 podup:7.0.3 epistle:0.18.1 podman:6.2.1+r6
	runs "$RUN_OK"
}

# release <product> <tag> <publishedAt>: what `gh release view` answers, tag then date.
release() {
	printf '%s\n%s\n' "$2" "$3" >"$WORK/fix/release-$1"
}

# index <arch> <name:version>...: the Packages index an architecture serves. A version may
# carry an epoch and a revision, which the first colon of the pair does not split.
index() {
	local arch="$1" spec
	shift
	: >"$WORK/fix/index-$arch"
	for spec in "$@"; do
		printf 'Package: %s\nVersion: %s\nArchitecture: %s\nDescription: fixture\n\n' \
			"${spec%%:*}" "${spec#*:}" "$arch" >>"$WORK/fix/index-$arch"
	done
}

# runs <json>: what `gh run list` answers.
runs() {
	printf '%s\n' "$1" >"$WORK/fix/runs.json"
}

# run: the script on the fixture roster, with the stubs on PATH.
run() {
	bash "$SCRIPT" "$WORK/publish.yml" "$BASE" >"$WORK/out" 2>"$WORK/err"
	RC=$?
}

# behind_podup: podup's newest release is 7.0.4, published at 10:00, and the archive serves 7.0.3.
behind_podup() {
	release podup v7.0.4 2026-12-13T10:00:00Z
}

last_line() { tail -n 1 "$WORK/out"; }

echo "--- the archive serves every newest release"
reset "podup epistle podman"
run
check "1. every release served: exit 0" 0 "$RC"
check "1. verdict is current" "verdict=current" "$(last_line)"
check "1. the publish runs are not read when nothing is behind" 0 \
	"$(grep -c '^gh run list' "$WORK/calls.log" || true)"
check "1. product lines report same" 3 "$(grep -c ' same$' "$WORK/out")"

echo "--- one product behind"
reset "podup epistle podman"
behind_podup
run
check "2. behind, no publish since its release: exit 0" 0 "$RC"
check "2. verdict is dispatch" "verdict=dispatch" "$(last_line)"
check "2. the product line names the served version" yes "$(contains 'podup 7.0.4 7.0.3 behind' "$WORK/out")"

reset "podup epistle podman"
behind_podup
runs '[{"status":"in_progress","conclusion":null,"createdAt":"2026-12-13T11:30:00Z"},{"status":"completed","conclusion":"success","createdAt":"2026-12-13T06:00:00Z"}]'
run
check "3. behind and a run in progress: exit 0" 0 "$RC"
check "3. verdict is waiting" "verdict=waiting" "$(last_line)"

reset "podup epistle podman"
behind_podup
runs '[{"status":"queued","conclusion":null,"createdAt":"2026-12-13T11:30:00Z"}]'
run
check "4. behind and a queued run: exit 0" 0 "$RC"
check "4. verdict is waiting" "verdict=waiting" "$(last_line)"

reset "podup epistle podman"
behind_podup
runs '[{"status":"completed","conclusion":"success","createdAt":"2026-12-13T11:00:00Z"}]'
run
check "5. behind and a publish created after the release: exit 1" 1 "$RC"
check "5. verdict is stuck" "verdict=stuck" "$(last_line)"
check "5. the error is an annotation" yes "$(contains '::error::' "$WORK/err")"
check "5. the error names podup" yes "$(contains 'podup' "$WORK/err")"
check "5. the error names the release 7.0.4" yes "$(contains '7.0.4' "$WORK/err")"
check "5. the error names the served 7.0.3" yes "$(contains '7.0.3' "$WORK/err")"

reset "podup epistle podman"
behind_podup
runs '[{"status":"completed","conclusion":"failure","createdAt":"2026-12-13T11:00:00Z"}]'
run
check "6. one failed publish after the release: exit 0, it is tried again" 0 "$RC"
check "6. verdict is dispatch" "verdict=dispatch" "$(last_line)"
check "6. the warning names the failed run" yes "$(contains '::warning::' "$WORK/err")"
check "6. the warning says the run ended in failure" yes "$(contains 'ended in failure' "$WORK/err")"

reset "podup epistle podman"
behind_podup
release epistle v0.18.2 2026-12-13T12:00:00Z
index amd64 podup:7.0.3 epistle:0.18.1 podman:6.2.1+r6
index arm64 podup:7.0.3 epistle:0.18.1 podman:6.2.1+r6
runs '[{"status":"completed","conclusion":"success","createdAt":"2026-12-13T11:00:00Z"}]'
run
check "7. two behind, the run is older than the newest release: exit 0" 0 "$RC"
check "7. verdict is dispatch (the newest release has had no publish)" "verdict=dispatch" "$(last_line)"

reset "podup epistle podman"
behind_podup
index amd64 podup:7.0.4 epistle:0.18.1 podman:6.2.1+r6
run
check "8. behind in one architecture only: exit 0" 0 "$RC"
check "8. verdict is dispatch" "verdict=dispatch" "$(last_line)"
check "8. the served versions of both architectures are listed" yes "$(contains 'podup 7.0.4 7.0.3,7.0.4 behind' "$WORK/out")"

reset "podup epistle podman"
index amd64 podup:7.0.3 epistle:0.18.1
index arm64 podup:7.0.3 epistle:0.18.1
run
check "9. not served at all: exit 0" 0 "$RC"
check "9. the product line says not-served" yes "$(contains 'podman 6.2.1+r6 not-served behind' "$WORK/out")"
check "9. verdict is dispatch" "verdict=dispatch" "$(last_line)"

echo "--- epochs, revisions and suffixes"
reset "podup"
release podup v7.0.3 2026-12-13T09:00:00Z
index amd64 podup:1:7.0.3-1
index arm64 podup:1:7.0.3-1
run
check "10. epoch and Debian revision: same, exit 0" 0 "$RC"
check "10. verdict is current" "verdict=current" "$(last_line)"

reset "podup"
index amd64 podup:7.0.3-rc1
index arm64 podup:7.0.3-rc1
run
check "10. a pre-release suffix is not a revision: behind" yes "$(contains 'podup 7.0.3 7.0.3-rc1 behind' "$WORK/out")"
check "10. verdict is dispatch" "verdict=dispatch" "$(last_line)"

reset "podman"
release podman v6.2.1+r6 2026-12-13T09:00:00Z
index amd64 podman:6.2.1+r5
index arm64 podman:6.2.1+r5
run
check "11. +rN of an older revision: behind" yes "$(contains 'podman 6.2.1+r6 6.2.1+r5 behind' "$WORK/out")"

reset "podman"
index amd64 podman:6.2.1+r6
index arm64 podman:6.2.1+r6
run
check "11. the same +rN: current" "verdict=current" "$(last_line)"

reset "podup"
index amd64 podup:7.0.3 podup-extras:9.9.9
index arm64 podup:7.0.3 podup-extras:9.9.9
run
check "12. a package whose name only starts with the product is ignored: exit 0" 0 "$RC"
check "12. the product line shows only podup's version" yes "$(contains 'podup 7.0.3 7.0.3 same' "$WORK/out")"
check "12. verdict is current" "verdict=current" "$(last_line)"

echo "--- the architecture forms of the roster"
reset "epistle-panel:all klyradb:amd64"
release epistle-panel v1.0.0 2026-12-13T09:00:00Z
release klyradb v2.0.0 2026-12-13T09:00:00Z
index amd64 epistle-panel:1.0.0 klyradb:2.0.0
index arm64 epistle-panel:1.0.0
run
check "13. name:all and name:amd64 with no arm64 stanza for the amd64 product: exit 0" 0 "$RC"
check "13. epistle-panel is same in both" yes "$(contains 'epistle-panel 1.0.0 1.0.0 same' "$WORK/out")"
check "13. klyradb without an arm64 stanza is still same" yes "$(contains 'klyradb 2.0.0 2.0.0 same' "$WORK/out")"
check "13. verdict is current" "verdict=current" "$(last_line)"

reset "epistle-panel:all"
release epistle-panel v1.0.0 2026-12-13T09:00:00Z
index amd64 epistle-panel:1.0.0
index arm64 epistle-panel:0.9.0
run
check "13. name:all looks in the arm64 index too: behind" yes "$(contains 'epistle-panel 1.0.0 0.9.0,1.0.0 behind' "$WORK/out")"

echo "--- the reads that must not be taken for a pass"
reset "podup epistle podman"
export STUB_CURL_FAIL=arm64
run
check "14. an index that cannot be fetched: exit 2" 2 "$RC"
check "14. no verdict on stdout" no "$(contains 'verdict=' "$WORK/out")"
check "14. the error names the arm64 URL" yes "$(contains "$BASE/dists/stable/main/binary-arm64/Packages" "$WORK/err")"
check "14. the failure says the index could not be read" yes "$(contains 'could not read' "$WORK/err")"
unset STUB_CURL_FAIL

reset "podup epistle podman"
: >"$WORK/fix/index-amd64"
run
check "14. an index that reads empty: exit 2" 2 "$RC"
check "14. the failure says the index has no content" yes "$(contains 'returned no content' "$WORK/err")"
check "14. no verdict on stdout" no "$(contains 'verdict=' "$WORK/out")"

reset "podup epistle podman"
export STUB_GH_FAIL_PRODUCT=epistle
run
check "15. gh release view fails for one product: exit 2" 2 "$RC"
check "15. the failure says the release could not be read" yes "$(contains 'could not read the newest release' "$WORK/err")"
check "15. the error names the product" yes "$(contains 'epistle' "$WORK/err")"
unset STUB_GH_FAIL_PRODUCT

reset "podup epistle podman"
release podup "" 2026-12-13T09:00:00Z
run
check "15. an empty tag: exit 2" 2 "$RC"
check "15. the error names podup" yes "$(contains 'podup' "$WORK/err")"

reset "podup epistle podman"
behind_podup
export STUB_RUNS_FAIL=1
run
check "16. gh run list fails while a product is behind: exit 2" 2 "$RC"
check "16. the failure says the publish runs could not be listed" yes "$(contains 'could not list the publish runs' "$WORK/err")"
check "16. no verdict on stdout" no "$(contains 'verdict=' "$WORK/out")"
unset STUB_RUNS_FAIL

reset "podup epistle podman"
behind_podup
runs '{}'
run
check "16. run list output that is not a JSON list: exit 2" 2 "$RC"
check "16. no verdict on stdout" no "$(contains 'verdict=' "$WORK/out")"

reset "podup epistle podman"
behind_podup
GITHUB_REPOSITORY=
run
check "16. GITHUB_REPOSITORY unset while a product is behind: exit 2" 2 "$RC"
export GITHUB_REPOSITORY=Glyndor/apt

reset "podup epistle podman"
printf 'env:\n  ARCHITECTURES: "amd64 arm64"\n' >"$WORK/publish.yml"
run
check "17. publish.yml without PRODUCTS: exit 2" 2 "$RC"

reset "podup epistle podman"
bash "$SCRIPT" >"$WORK/out" 2>"$WORK/err"
check "17. no arguments: exit 2" 2 "$?"
check "17. no arguments: a usage line on stderr" yes "$(contains 'usage: unpublished-release.sh' "$WORK/err")"

reset "podup epistle podman"
export TMPDIR=/nonexistent/unpublished-release
run
unset TMPDIR
check "17. no working directory: exit 2" 2 "$RC"
check "17. no working directory: the failure says so" yes "$(contains 'cannot create a working directory' "$WORK/err")"

reset "podup epistle podman"
printf 'env:\n  ARCHITECTURES: "amd64 bad;arch"\n  PRODUCTS: "podup"\n' >"$WORK/publish.yml"
run
check "17. an architecture name that is not plain: exit 2" 2 "$RC"
check "17. the failure names the architecture rule" yes "$(contains 'is not an architecture name' "$WORK/err")"

reset "Bad_Name"
run
check "17. a product name that is not plain: exit 2" 2 "$RC"
check "17. the failure names the product rule" yes "$(contains 'not a plain product name' "$WORK/err")"

reset "podup:riscv64"
run
check "17. a declared architecture that ARCHITECTURES does not list: exit 2" 2 "$RC"
check "17. the failure names it" yes "$(contains 'ARCHITECTURES does not list' "$WORK/err")"

echo "--- GITHUB_OUTPUT"
reset "podup epistle podman"
behind_podup
export GITHUB_OUTPUT="$WORK/gho"
: >"$WORK/gho"
run
check "18. behind case: the output file ends with verdict=dispatch" "verdict=dispatch" "$(tail -n 1 "$WORK/gho")"
unset GITHUB_OUTPUT

reset "podup epistle podman"
export STUB_CURL_FAIL=arm64
export GITHUB_OUTPUT="$WORK/gho"
: >"$WORK/gho"
run
check "18. failed read: the output file has no verdict line" 0 "$(grep -c 'verdict=' "$WORK/gho" || true)"
unset GITHUB_OUTPUT STUB_CURL_FAIL

echo "--- every curl call"
reset "podup epistle podman"
run
calls="$(grep -c '^curl ' "$WORK/calls.log" || true)"
with="$(grep '^curl ' "$WORK/calls.log" | grep -c -- '--max-time' || true)"
check "19. the index is read once per architecture" 2 "$calls"
check "19. every curl call carries --max-time" "$calls" "$with"

echo "--- runs that have not ended"
reset "podup epistle podman"
behind_podup
runs '[{"status":"waiting","conclusion":null,"createdAt":"2026-12-13T11:30:00Z"}]'
run
check "20. a waiting run 30 minutes old: exit 0" 0 "$RC"
check "20. verdict is waiting" "verdict=waiting" "$(last_line)"

reset "podup epistle podman"
behind_podup
runs '[{"status":"requested","conclusion":null,"createdAt":"2026-12-13T11:30:00Z"}]'
run
check "20. a requested run 30 minutes old: exit 0" 0 "$RC"
check "20. verdict is waiting" "verdict=waiting" "$(last_line)"

reset "podup epistle podman"
behind_podup
runs '[{"status":"waiting","conclusion":null,"createdAt":"2026-12-13T09:00:00Z"}]'
run
check "20. a waiting run 3 hours old: exit 1" 1 "$RC"
check "20. verdict is stuck" "verdict=stuck" "$(last_line)"
check "20. the error says the run has not ended in two hours" yes "$(contains 'has not ended in two hours' "$WORK/err")"

reset "podup epistle podman"
behind_podup
runs '[{"status":"in_progress","conclusion":null,"createdAt":"2026-12-13T10:00:00Z"}]'
run
check "20. a run exactly two hours old is still waiting: exit 0" 0 "$RC"
check "20. verdict is waiting" "verdict=waiting" "$(last_line)"

reset "podup epistle podman"
behind_podup
runs '[{"status":"in_progress","conclusion":null,"createdAt":"2026-12-13T09:00:00Z"},{"status":"queued","conclusion":null,"createdAt":"2026-12-13T11:30:00Z"}]'
run
check "20. an overdue run beside a recent queued one: exit 1" 1 "$RC"
check "20. the overdue run decides" "verdict=stuck" "$(last_line)"
check "20. the error names the run that has not ended" yes "$(contains 'created 2026-12-13T09:00:00Z has not ended in two hours' "$WORK/err")"

echo "--- the publish runs created after a release"
reset "podup epistle podman"
behind_podup
runs '[{"status":"completed","conclusion":"cancelled","createdAt":"2026-12-13T11:00:00Z"}]'
run
check "20. one cancelled run after the release: exit 0" 0 "$RC"
check "20. verdict is dispatch" "verdict=dispatch" "$(last_line)"
check "20. the warning says the run ended in cancelled" yes "$(contains 'ended in cancelled' "$WORK/err")"

reset "podup epistle podman"
behind_podup
runs '[{"status":"completed","conclusion":"failure","createdAt":"2026-12-13T11:00:00Z"},{"status":"completed","conclusion":"failure","createdAt":"2026-12-13T11:30:00Z"}]'
run
check "20. two failed runs after the release: exit 0" 0 "$RC"
check "20. verdict is dispatch" "verdict=dispatch" "$(last_line)"

reset "podup epistle podman"
behind_podup
runs '[{"status":"completed","conclusion":"failure","createdAt":"2026-12-13T11:00:00Z"},{"status":"completed","conclusion":"failure","createdAt":"2026-12-13T11:20:00Z"},{"status":"completed","conclusion":"failure","createdAt":"2026-12-13T11:30:00Z"}]'
run
check "20. three failed runs after the release: exit 1" 1 "$RC"
check "20. verdict is stuck" "verdict=stuck" "$(last_line)"
check "20. the error counts the three runs" yes "$(contains '3 publish runs' "$WORK/err")"
check "20. the error says they ended without success" yes "$(contains 'ended without success' "$WORK/err")"

reset "podup epistle podman"
behind_podup
runs '[{"status":"completed","conclusion":"failure","createdAt":"2026-12-13T11:00:00Z"},{"status":"completed","conclusion":"success","createdAt":"2026-12-13T11:30:00Z"}]'
run
check "20. one failed and one successful run after the release: exit 1" 1 "$RC"
check "20. verdict is stuck, the success decides" "verdict=stuck" "$(last_line)"

reset "podup epistle podman"
behind_podup
runs '[{"status":"completed","conclusion":"success","createdAt":"2026-12-13T10:00:00Z"}]'
run
check "20. a success created at the publishedAt of the release is not after it: exit 0" 0 "$RC"
check "20. verdict is dispatch" "verdict=dispatch" "$(last_line)"

reset "podup epistle podman"
behind_podup
release epistle v0.18.2 2026-12-13T11:00:00Z
runs '[{"status":"completed","conclusion":"success","createdAt":"2026-12-13T11:30:00Z"}]'
run
check "20. two behind and a success after the newer release: exit 1" 1 "$RC"
check "20. verdict is stuck" "verdict=stuck" "$(last_line)"
check "20. one error line per product behind" 2 "$(grep -c '^::error::' "$WORK/err" || true)"

echo "--- the index of one architecture lists two versions"
reset "podup epistle podman"
behind_podup
index amd64 podup:7.0.4 podup:7.0.3 epistle:0.18.1 podman:6.2.1+r6
run
check "20. the product line says behind" yes "$(contains 'podup 7.0.4 7.0.3,7.0.4 behind' "$WORK/out")"
check "20. verdict is dispatch" "verdict=dispatch" "$(last_line)"

echo "--- GITHUB_OUTPUT, the roster and the clock"
reset "podup epistle podman"
behind_podup
export GITHUB_OUTPUT="$WORK"
run
unset GITHUB_OUTPUT
check "20. a verdict that cannot be written: exit 2" 2 "$RC"
check "20. the failure says the verdict could not be written" yes "$(contains 'could not write the verdict' "$WORK/err")"

reset "podup epistle podman"
behind_podup
runs '[{"status":"in_progress","conclusion":null,"createdAt":"2026-12-13T11:30:00Z"}]'
export GITHUB_OUTPUT="$WORK/gho"
: >"$WORK/gho"
run
unset GITHUB_OUTPUT
check "20. a verdict written to a file: its last line is the verdict" "verdict=waiting" "$(tail -n 1 "$WORK/gho")"

reset "podup:../x"
run
check "20. an architecture list with a path in it: exit 2" 2 "$RC"
check "20. the failure says it is not a plain name" yes "$(contains 'not a plain name' "$WORK/err")"

reset "podup epistle podman"
export UNPUBLISHED_NOW=soon
run
export UNPUBLISHED_NOW=2026-12-13T12:00:00Z
check "20. a clock that is not a UTC time: exit 2" 2 "$RC"
check "20. the failure names UNPUBLISHED_NOW" yes "$(contains 'UNPUBLISHED_NOW' "$WORK/err")"

echo
echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
