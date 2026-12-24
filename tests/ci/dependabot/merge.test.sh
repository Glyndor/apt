#!/usr/bin/env bash
#
# A Dependabot pull request is merged only when it is Dependabot's alone, raises a patch or a
# minor and every check is green. A stand-in for gh answers from files and records the writes.
#
# Requires: bash, jq, python3 with PyYAML.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# The measuring script has a suite of its own; here it answers what the case says.
mkdir -p "$WORK/under"
cp "$HERE/scripts/ci/dependabot/merge.sh" "$WORK/under/merge.sh"
# shellcheck disable=SC2016 # the stand-in expands these, not this file
printf '#!/usr/bin/env bash\necho "$1" >>"$CASE/measured"\ncat "$CASE/age" 2>/dev/null || echo ready\n' >"$WORK/under/first-seen.sh"
SCRIPT="$WORK/under/merge.sh"
pass=0
fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		pass=$((pass + 1))
		echo "ok    $1"
	else
		fail=$((fail + 1))
		echo "FAIL  $1"
		echo "        expected: $2"
		echo "        actual:   $3"
	fi
}

mkdir -p "$WORK/bin"
cat >"$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
filter=.
url=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	case "${args[i]}" in
	--jq) filter="${args[i + 1]}" ;;
	repos/*) url="${args[i]}" ;;
	esac
done
if [ "$*" = "api -i rate_limit" ]; then
	printf 'HTTP/2.0 200 OK\r\nDate: Tue, 01 Jan 2030 12:00:00 GMT\r\n\r\n{}\n'
	exit 0
fi
case "$1 $2" in
"pr list") jq -r "$filter" "$CASE/list.json" ;;
"pr view") cat "$CASE/$3.json" ;;
"api -X")
	echo "$*" | tr '\n' ' ' >>"$CASE/done"
	echo >>"$CASE/done"
	case "$3" in
	PUT) [ ! -e "$CASE/refuse" ] && echo aaaabbbbccccddddeeeeffff0000111122223333 ;;
	POST) echo 77 ;;
	esac
	;;
"api "*)
	[ ! -e "$CASE/hang" ] || sleep 5
	case "$url" in
	*/commits\?sha=main*) jq -r "$filter" "$CASE/main.json" 2>/dev/null || true ;;
	*/commits/*/check-runs*) jq -r "$filter" "$CASE/runs.$(x="${url%/check-runs*}" && echo "${x##*/}").json" 2>/dev/null || echo 0 ;;
	*/commits/*/pulls*) x="${url%/pulls*}" && jq -r "$filter" "$CASE/of.${x##*/}.json" 2>/dev/null || true ;;
	*/comments*) jq -r "$filter" "$CASE/comments.json" 2>/dev/null || true ;;
	*/issues\?*)
		[ ! -e "$CASE/noissues" ] || exit 1
		jq "$filter" "$CASE/issues.json" 2>/dev/null || true
		;;
	*/pulls/9) echo "{\"merged_by\":{\"login\":\"$(cat "$CASE/by")\"}}" | jq -r "$filter" ;;
	*/pulls/*)
		number="${url##*/}"
		merged=false
		[ ! -e "$CASE/lost" ] || merged=true
		sha="$(cat "$CASE/head" 2>/dev/null || echo 0123456789abcdef0123)"
		jq -n --argjson m "$merged" --arg h "$sha" --arg b "$(cat "$CASE/lost" 2>/dev/null)" \
			'{merged:$m,merge_commit_sha:"ffffeeeeddddccccbbbbaaaa0000111122223333",merged_by:{login:$b},head:{sha:$h}}' | jq -r "$filter"
		;;
	*) exit 1 ;;
	esac
	;;
"workflow run")
	echo "$*" | tr '\n' ' ' >>"$CASE/done"
	echo >>"$CASE/done"
	[ ! -e "$CASE/unasked" ]
	;;
"issue create" | "issue comment" | "issue reopen")
	echo "$*" | tr '\n' ' ' >>"$CASE/done"
	echo >>"$CASE/done"
	[ "$2" != create ] || echo https://github.com/o/r/issues/9
	;;
*) exit 1 ;;
esac
GH
chmod +x "$WORK/bin/gh"

listed() { # <case> <number> [author] [draft] [cross] [base]
	mkdir -p "$WORK/$1"
	jq -n --argjson n "$2" --arg a "${3:-app/dependabot}" --argjson d "${4:-false}" --argjson x "${5:-false}" --arg b "${6:-main}" \
		'[{number:$n,author:{login:$a},isDraft:$d,isCrossRepository:$x,baseRefName:$b}]' >"$WORK/$1/list.json"
}
pull() { # <case> <number> <state> <update types> [branch] [title] [author]
	local types t message=""
	read -ra types <<<"$4"
	for t in "${types[@]}"; do
		message+=$'- dependency-name: o/a\n  dependency-version: 2.0.1\n'
		[ "$t" = none ] || message+="  update-type: version-update:semver-$t"$'\n'
	done
	jq -n --argjson n "$2" --arg s "$3" --arg m "$message" --arg h "${5:-dependabot/github_actions/a}" \
		--arg t "${6:-chore: bump a}" --arg b "${BODY:-}" --arg a "${7:-dependabot[bot]}" \
		'{number:$n,title:$t,body:$b,headRefName:$h,headRefOid:"0123456789abcdef0123",mergeStateStatus:$s,changedFiles:1,
		  author:{login:"app/dependabot"},isDraft:false,isCrossRepository:false,baseRefName:"main",
		  commits:[{oid:"0123456789abcdef0123",messageBody:($m + "\nSigned-off-by: dependabot[bot] <support@github.com>"),authors:[{login:$a}]}]}' >"$WORK/$1/$2.json"
}
go() { # <case>
	touch "$WORK/$1/done"
	PATH="$WORK/bin:$PATH" CASE="$WORK/$1" REPO=o/r GITHUB_OUTPUT="$WORK/$1/output" GUARD_JOB="${GUARD:-}" GUARD_WORKFLOW="${GUARD:+judge-merged.yml}" \
		MERGE_BEFORE="${BEFORE:-420}" JOB_STARTED="${STARTED:-}" GH_TIMEOUT="${DEADLINE:-60}" bash "$SCRIPT" >"$WORK/$1/out" 2>&1
}
count() { grep -c -- "$2" "$WORK/$1/done" || true; }
did() { grep -c . "$WORK/$1/done" || true; }

listed ok 4
pull ok 4 CLEAN "patch minor"
go ok
check "a green patch and minor is merged at the head that was read" "1" "$(count ok 'PUT repos/o/r/pulls/4/merge -f sha=0123456789abcdef0123 -f merge_method=squash')"
check "the squash carries Dependabot's own sign-off" "1" "$(count ok 'Signed-off-by: dependabot\[bot\] <support@github.com>')"
check "the number merged is handed on" "merged=4" "$(grep '^merged=' "$WORK/ok/output")"

listed major 4
pull major 4 CLEAN "minor major"
go major
check "a major waits" "0" "$(did major)"

listed blind 4
pull blind 4 CLEAN "patch none"
go blind
check "a dependency with no type waits" "0" "$(count blind 'PUT ')"

listed tag 4
pull tag 4 CLEAN "none" dependabot/docker/x "chore: bump alpine from 2023 to 2022"
go tag
check "an image tag with no type waits" "0" "$(count tag 'PUT ')"

listed digest 4
pull digest 4 CLEAN "none" dependabot/docker/x "chore: bump alpine from \`0123abc\` to \`4567def\`"
go digest
check "an image with no type is written down, not merged, whatever its title" "1 0" "$(count digest 'issue create') $(count digest 'PUT ')"

listed group 4
pull group 4 CLEAN "none none" dependabot/docker/x "chore: bump from \`0123abc\` to \`4567def\`"
go group
check "nor a group with no types" "0" "$(count group 'PUT ')"

listed hand 4
pull hand 4 CLEAN "patch" "" "" someone
go hand
check "a commit by someone else is not merged" "0" "$(count hand 'PUT ')"

listed red 4
pull red 4 UNSTABLE "patch"
go red
check "a check that is not green waits" "0" "$(did red)"

listed behind 4
pull behind 4 BEHIND "patch"
go behind
check "behind main is written down and not merged" "1 0" "$(count behind 'issue create') $(count behind 'PUT ')"

listed refused 4
pull refused 4 CLEAN "patch"
touch "$WORK/refused/refuse"
go refused
check "a refused merge is written down" "1" "$(count refused 'issue create')"

said='- #4 at 0123456789ab: it is behind main; comment @dependabot rebase on it'
already() { # <case> <state> <author of the comment>
	listed "$1" 4
	pull "$1" 4 BEHIND "patch"
	jq -n --arg s "$2" '[{number:9,title:"Dependabot pull requests are waiting for a person",user:{login:"github-actions[bot]"},state:$s,body:"x"}]' >"$WORK/$1/issues.json"
	jq -n --arg a "$3" --arg b "$said" '[{user:{login:$a},body:$b}]' >"$WORK/$1/comments.json"
	go "$1"
}
already again closed 'github-actions[bot]'
check "what the bot wrote is not written again" "0" "$(did again)"
already parrot closed outsider
check "the same line from someone else counts for nothing, and the issue is reopened" "1 1" "$(count parrot 'issue reopen 9') $(count parrot 'issue comment 9')"

listed reworked 4
pull reworked 4 BEHIND "patch"
jq -n '[{number:9,title:"Dependabot pull requests are waiting for a person",user:{login:"github-actions[bot]"},state:"open",body:"x"}]' >"$WORK/reworked/issues.json"
jq -n --arg b "$said" '[{user:{login:"github-actions[bot]"},created_at:"a",updated_at:"b",body:$b}]' >"$WORK/reworked/comments.json"
go reworked
check "a comment of the bot that was edited counts for nothing" "1" "$(count reworked 'issue comment 9')"

listed turned 4
pull turned 4 CLEAN "patch"
jq '.baseRefName = "other"' "$WORK/turned/4.json" >"$WORK/turned/x" && mv "$WORK/turned/x" "$WORK/turned/4.json"
go turned
check "a base changed since the list was read is not merged" "0" "$(did turned)"

for other in "person false false main" "app/dependabot true false main" "app/dependabot false true main" "app/dependabot false false develop"; do
	read -r a d x b <<<"$other"
	rm -rf "$WORK/no"
	listed no 4 "$a" "$d" "$x" "$b"
	pull no 4 CLEAN "patch"
	go no
	check "not a candidate: $other" "0" "$(did no)"
done

listed two 4
jq '. + [.[0] | .number = 5]' "$WORK/two/list.json" >"$WORK/two/l" && mv "$WORK/two/l" "$WORK/two/list.json"
pull two 4 CLEAN "patch"
pull two 5 CLEAN "patch"
go two
check "one merge a pass" "1" "$(count two 'PUT ')"

listed young 4
pull young 4 CLEAN "patch"
echo young >"$WORK/young/age"
go young
check "one seen too recently waits, and is not written down" "0" "$(did young)"

listed secure 4
BODY="You can disable automated security fix PRs for this repo" pull secure 4 CLEAN "patch"
echo young >"$WORK/secure/age"
go secure
check "no text of the pull request hurries it" "0" "$(did secure)"

listed noage 4
pull noage 4 CLEAN "patch"
echo unknown >"$WORK/noage/age"
go noage
check "one that cannot be told is written down and not merged" "1 0" "$(count noage 'issue create') $(count noage 'PUT ')"

listed tally 4
jq '. + [.[0] | .number = 5]' "$WORK/tally/list.json" >"$WORK/tally/l" && mv "$WORK/tally/l" "$WORK/tally/list.json"
pull tally 4 CLEAN "patch"
pull tally 5 BEHIND "patch"
touch "$WORK/tally/noissues"
GUARD="the guard" go tally || true
check "a report that fails after a merge still hands the merge on" "merge_commit=aaaabbbbccccddddeeeeffff0000111122223333 check_id=77" "$(grep -E '^(merge_commit|check_id)=' "$WORK/tally/output" | tr '\n' ' ' | sed 's/ $//')"

listed lost 4
pull lost 4 CLEAN "patch"
touch "$WORK/lost/refuse"
echo 'github-actions[bot]' >"$WORK/lost/lost"
go lost
check "a merge whose answer was lost is still handed on" "merge_commit=ffffeeeeddddccccbbbbaaaa0000111122223333" "$(grep '^merge_commit=' "$WORK/lost/output")"

listed guard 4
pull guard 4 CLEAN "patch"
GUARD="the guard" go guard
check "the guard's check is left running on the merged commit" "1" "$(count guard 'POST repos/o/r/check-runs -f name=the guard -f head_sha=aaaabbbbccccddddeeeeffff0000111122223333 -f status=in_progress -f external_id=unjudged')"
check "and handed on" "check_id=77" "$(grep '^check_id=' "$WORK/guard/output")"

reword() { # <case> <jq program on the pull request 4>
	jq "$2" "$WORK/$1/4.json" >"$WORK/$1/x" && mv "$WORK/$1/x" "$WORK/$1/4.json"
}
listed notes 4
pull notes 4 CLEAN "patch"
reword notes '.commits[0].messageBody |= "Signed-off-by: Up Stream <up@example.com>\n\n" + .'
go notes
check "a trailer quoted from upstream is not carried" "0 1" "$(count notes 'up@example.com') $(count notes 'commit_message=Signed-off-by: dependabot\[bot\] <support@github.com>')"

listed unsigned 4
pull unsigned 4 CLEAN "patch"
reword unsigned '.commits[0].messageBody |= sub("\nSigned-off-by: dependabot[^\n]*"; "")'
go unsigned
check "without Dependabot's sign-off it is written down, not merged" "1 0" "$(count unsigned 'issue create') $(count unsigned 'PUT ')"

listed quoted 4
pull quoted 4 CLEAN "patch"
reword quoted '.commits[0].messageBody |= sub("\nSigned-off-by"; "\nSigned-off-by: dependabot[bot] <support@github.com>\n\nNo trailer here\nnot-a")'
go quoted
check "the sign-off has to be in the last paragraph" "0" "$(count quoted 'PUT ')"

listed last 4
jq '. + [.[0] | .number = 5]' "$WORK/last/list.json" >"$WORK/last/l" && mv "$WORK/last/l" "$WORK/last/list.json"
pull last 4 CLEAN "patch"
pull last 5 BEHIND "patch"
go last
check "the merge is the last write of the pass" "PUT" "$(tail -n 1 "$WORK/last/done" | grep -o PUT)"

listed once 4
jq '. + [.[0] | .number = 5]' "$WORK/once/list.json" >"$WORK/once/l" && mv "$WORK/once/l" "$WORK/once/list.json"
pull once 4 CLEAN "patch"
pull once 5 BEHIND "major"
go once
check "every proposal is marked, whatever holds it" "4 5" "$(tr '\n' ' ' <"$WORK/once/measured" | sed 's/ $//')"

listed first 4
jq '. + [.[0] | .number = 5]' "$WORK/first/list.json" >"$WORK/first/l" && mv "$WORK/first/l" "$WORK/first/list.json"
pull first 4 CLEAN "patch"
pull first 5 CLEAN "patch"
go first
check "of two that may go, the first listed is merged" "1" "$(count first 'PUT repos/o/r/pulls/4/merge')"

listed fresh 4
pull fresh 4 BEHIND "patch"
echo new >"$WORK/fresh/age"
go fresh
check "one seen for the first time is only marked" "0" "$(did fresh)"

listed verifier 4
pull verifier 4 CLEAN "patch"
echo held >"$WORK/verifier/age"
go verifier
check "what the measuring holds is written down and not merged" "1 0" "$(count verifier 'issue create') $(count verifier 'PUT ')"
check "and said for what it is" "1" "$(count verifier 'issue create .*changes what verifies release signatures')"

listed aged 4
pull aged 4 CLEAN "patch"
STARTED=$(($(date +%s) - 500)) go aged
check "the time before the script counts against the merge" "0" "$(did aged)"

listed late 4
pull late 4 CLEAN "patch"
BEFORE=0 go late
check "a pass that ran too long does not merge" "0" "$(did late)"

listed slow 4
pull slow 4 CLEAN "patch"
touch "$WORK/slow/hang"
DEADLINE=1 go slow || true
check "a call that hangs is cut and nothing is merged" "0" "$(count slow 'PUT ')"

left() { # <case> <who merged> <finished guard runs on the commit>
	listed "$1" 4
	pull "$1" 4 CLEAN "patch"
	echo '[{"sha":"bbbb"},{"sha":"aaaa"}]' >"$WORK/$1/main.json"
	echo '{"check_runs":[{"app":{"id":15368},"status":"completed","external_id":"judged"}]}' >"$WORK/$1/runs.aaaa.json"
	jq -n --argjson n "$3" --arg d "${STARTED_AT:-2030-01-01T11:59:00Z}" --arg e "${EXPIRED:-}" \
		'{check_runs:([range($n)|{app:{id:15368},status:"completed",external_id:"judged",id:1,started_at:$d}]
		  + [{app:{id:15368},id:78,started_at:$d,external_id:"unjudged"} + (if $e == "" then {status:"in_progress"} else {status:"completed",conclusion:"failure"} end)])}' >"$WORK/$1/runs.bbbb.json"
	echo '[{"number":9,"merge_commit_sha":"bbbb","base":{"ref":"main"},"user":{"login":"dependabot[bot]"}}]' >"$WORK/$1/of.bbbb.json"
	echo "$2" >"$WORK/$1/by"
	GUARD="the guard" go "$1"
}
left orphan 'github-actions[bot]' 0
check "a merge never judged is handed on again" "merge_commit=bbbb check_id=" "$(grep -E '^(merge_commit|check_id)=' "$WORK/orphan/output" | tr '\n' ' ' | sed 's/ $//')"
check "and nothing is merged on top of it" "0" "$(count orphan 'PUT ')"
left judged 'github-actions[bot]' 1
check "a judged one is not asked about again" "1" "$(count judged 'PUT ')"
left marked 'github-actions[bot]' 0
# A completed run with no mark, as the guard of a push would leave.
echo '{"check_runs":[{"app":{"id":15368},"status":"completed","external_id":null}]}' >"$WORK/marked/runs.bbbb.json"
: >"$WORK/marked/done"
GUARD="the guard" go marked
check "a run of the guard of main is not a verdict" "merge_commit=bbbb 0" "$(grep '^merge_commit=' "$WORK/marked/output" | tail -n 1) $(count marked 'PUT ')"
left byperson a-person 0
check "a merge a person made is not the job's" "1" "$(count byperson 'PUT ')"

check "one running for a minute is not closed" "0" "$(count orphan 'PATCH')"
STARTED_AT=2030-01-01T10:00:00Z left stale 'github-actions[bot]' 0
check "one running for two hours is closed as failed" "1" "$(count stale 'PATCH repos/o/r/check-runs/78 -f status=completed -f conclusion=failure')"
check "and the guard is asked again" "merge_commit=bbbb" "$(grep '^merge_commit=' "$WORK/stale/output")"
EXPIRED=1 left closed 'github-actions[bot]' 0
check "a commit closed that way still has no verdict" "merge_commit=bbbb 0" "$(grep '^merge_commit=' "$WORK/closed/output") $(count closed 'PUT ')"

listed wandered 4
pull wandered 4 CLEAN "patch"
echo 9999999999999999999999999999999999999999 >"$WORK/wandered/head"
go wandered
check "a head that moved while it was judged is not merged" "0" "$(did wandered)"

listed older 4
pull older 4 CLEAN "patch"
reword older '.commits[0].oid = "9999999999999999999999999999999999999999"'
go older
check "commits that are not those of the judged head are not merged" "0" "$(count older 'PUT ')"

listed theirs 4
pull theirs 4 CLEAN "patch"
touch "$WORK/theirs/refuse"
echo a-person >"$WORK/theirs/lost"
GUARD="the guard" go theirs
check "a merge somebody else made gets no check" "0" "$(count theirs 'POST ')"
check "and is not handed on" "merged=0 merge_commit= check_id=" "$(grep -E '^(merged|merge_commit|check_id)=' "$WORK/theirs/output" | tr '\n' ' ' | sed 's/ $//')"

listed another 4
pull another 4 CLEAN "patch"
touch "$WORK/another/refuse"
echo 'github-actions[bot]' >"$WORK/another/lost"
echo 0123456789abcdef0123 >"$WORK/another/head"
GUARD="the guard" go another
check "its own merge, with the answer lost, gets the check" "1" "$(count another 'POST repos/o/r/check-runs')"

listed lines 4
pull lines 4 CLEAN "patch" "" "$(printf 'chore: bump a\n\nSigned-off-by: Up Stream <up@example.com>')"
go lines
check "only the first line of the title reaches the commit" "1 0" "$(count lines 'commit_title=chore: bump a (#4)') $(count lines 'up@example.com')"

listed odd 4
pull odd 4 CLEAN "patch" "" "$(printf 'chore:\tbump\033 %0300d' 0)"
go odd
subject() { sed -n 's/.*commit_title=\(.*\) -f commit_message=.*/\1/p' "$WORK/$1/done" | tr -d '\n'; }
check "without control characters" "1" "$(count odd 'commit_title=chore:bump 000')"
check "200 characters with the number, which stays whole" "200 1" "$(subject odd | wc -c) $(subject odd | grep -c '0 (#4)$')"
listed wide 4
pull wide 4 CLEAN "patch" "" "$(printf 'é%.0s' {1..300})"
go wide
check "cut by character, not by byte" "200" "$(subject wide | LC_ALL=C.UTF-8 wc -m)"

ask='workflow run judge-merged.yml -R o/r --ref main -f commit='
check "the guard is asked about the merge, last" "1" "$(tail -n 1 "$WORK/guard/done" | grep -c -- "${ask}aaaabbbbccccddddeeeeffff0000111122223333")"
check "and about a merge never judged" "1" "$(count orphan "${ask}bbbb")"
check "with no guard nothing is asked" "0" "$(count ok 'workflow run')"
check "nor when nothing was merged" "0" "$(count theirs 'workflow run')"
check "a merge whose report failed still asks" "1" "$(count tally "$ask")"

listed unasked 4
pull unasked 4 CLEAN "patch"
touch "$WORK/unasked/unasked"
rc=0
GUARD="the guard" go unasked || rc=$?
check "a guard that cannot be asked fails the pass" "1" "$rc"
check "and the check it left is closed" "1" "$(count unasked 'PATCH repos/o/r/check-runs/77 -f status=completed -f conclusion=failure')"
check "one that was asked leaves the check running" "0" "$(count guard 'PATCH')"

check "a merge still without a verdict is written down" "1" "$(count orphan 'issue create .*has no verdict of the guard of main')"

# The REST API and `gh pr` name the bot differently: both are it, and nothing else is.
left named 'github-actions[bot]' 0
echo '[{"number":9,"merge_commit_sha":"bbbb","base":{"ref":"main"},"user":{"login":"app/dependabot"}}]' >"$WORK/named/of.bbbb.json"
: >"$WORK/named/done"
GUARD="the guard" go named
check "a merge is known by either name of the bot" "merge_commit=bbbb" "$(grep '^merge_commit=' "$WORK/named/output" | tail -n 1)"

listed mute 4
pull mute 4 BEHIND "patch"
touch "$WORK/mute/noissues"
rc=0
go mute || rc=$?
check "a pass whose issue cannot be written fails" "1" "$rc"

# The workflow's first step, run as it is written: it stops a run of another branch before the
# checkout. No `if:` says it, so no lint holds it.
python3 -I - "$HERE/.github/workflows/dependabot-merge.yml" "$WORK/first.sh" <<'PY'
import sys
import yaml
steps = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["jobs"]["merge"]["steps"]
assert "uses" not in steps[0], "the first step checks out"
open(sys.argv[2], "w", encoding="utf-8").write(steps[0]["run"])
PY
first() { # <ref> : the status of the first step
	local rc=0
	GITHUB_REF="$1" GITHUB_ENV="$WORK/env" bash -e "$WORK/first.sh" >/dev/null 2>&1 || rc=$?
	echo "$rc"
}
check "the first step refuses a branch that is not main" "1" "$(first refs/heads/feature)"
check "and lets main go on" "0" "$(first refs/heads/main)"

# A verdict whose mark never changes: nothing is merged, and the issue says it once, not every pass.
left stuck 'github-actions[bot]' 0
line="$(sed -n 's/.*issue comment .*--body - \(.*\)/\1/p' "$WORK/stuck/done" | sed -n '1{s/ *$//;p;}')"
echo '[{"number":9,"title":"Dependabot pull requests are waiting for a person","state":"open","user":{"login":"github-actions[bot]"}}]' >"$WORK/stuck/issues.json"
jq -n --arg b "- $line" '[{user:{login:"github-actions[bot]"},created_at:"a",updated_at:"a",body:$b}]' >"$WORK/stuck/comments.json"
: >"$WORK/stuck/done"
GUARD="the guard" go stuck
check "said again by no later pass" "0 0" "$(count stuck 'issue ') $(count stuck 'PUT ')"
check "which still asks for the judge" "1" "$(count stuck 'workflow run')"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
