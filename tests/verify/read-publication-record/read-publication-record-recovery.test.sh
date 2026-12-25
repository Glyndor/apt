#!/usr/bin/env bash
#
# read-publication-record.sh with the runs of recover.yml: a recovery writes the record the way a publication does, so
# the record returned is the newest of the runs of publish.yml and recover.yml on main, and a run of recover.yml is read
# only when it is started by hand and belongs to this repository. gh is a stand-in that answers from files of a folder,
# as the suite of the publication's own record does; the jq filters the script gives are applied to the JSON.
#
# Requires: bash, python3, jq.
set -u
export LC_ALL=C

HERE="$(cd "$(dirname "$0")/../../.." && pwd)"
SCRIPT="$HERE/scripts/verify/read-publication-record.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		echo "ok    $1"; pass=$((pass + 1))
	else
		echo "FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"
		fail=$((fail + 1))
	fi
}

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'SH'
#!/usr/bin/env bash
# The stand-in for gh: it answers the three calls the script makes, from the folder named by STUB.
verb="$1"; shift
case "$verb" in
api)
	path=""; filter=""
	while [ "$#" -gt 0 ]; do
		case "$1" in
			--paginate) ;;
			--jq) filter="${2:-}"; shift ;;
			-*) ;;
			*) [ -n "$path" ] || path="$1" ;;
		esac
		shift
	done
	case "$path" in
	*/actions/workflows)
		[ -z "${WORKFLOWS_FAIL:-}" ] || { echo "gh: ${WORKFLOWS_FAIL} (HTTP 500)" >&2; exit 1; }
		jq -r "$filter" "$STUB/workflows.json" ;;
	*/actions/workflows/publish.yml/runs*)
		[ -z "${PUBLISH_FAIL:-}" ] || { echo "gh: ${PUBLISH_FAIL} (HTTP ${PUBLISH_FAIL_CODE:-500})" >&2; exit 1; }
		jq -r "$filter" "$STUB/publish.json" ;;
	*/actions/workflows/recover.yml/runs*)
		[ -z "${RECOVER_FAIL:-}" ] || { echo "gh: ${RECOVER_FAIL} (HTTP ${RECOVER_FAIL_CODE:-500})" >&2; exit 1; }
		jq -r "$filter" "$STUB/recover.json" ;;
	*/actions/runs/*/artifacts*)
		id="${path#repos/Glyndor/apt/actions/runs/}"; id="${id%%/*}"
		jq -r "$filter" "$STUB/artifacts-$id.json" ;;
	*/actions/runs/*)
		id="${path#repos/Glyndor/apt/actions/runs/}"
		jq -r "$filter" "$STUB/run-$id.json" ;;
	*) echo "unexpected gh $*" >&2; exit 64 ;;
	esac
	;;
run)
	id="$2"; dir="${*: -1}"
	mkdir -p "$dir"; cp "$STUB/content-$id" "$dir/published-index"
	;;
*) echo "unexpected gh $*" >&2; exit 64 ;;
esac
SH
chmod 755 "$WORK/bin/gh"

fresh() {
	STUB="$WORK/stub"; export STUB
	rm -rf "$STUB"; mkdir -p "$STUB"
	printf '{"workflow_runs":[]}\n' > "$STUB/publish.json"
	printf '{"workflow_runs":[]}\n' > "$STUB/recover.json"
	printf '{"workflows":[{"path":".github/workflows/publish.yml"}]}\n' > "$STUB/workflows.json"
	: > "$STUB/publish.jsonl"; : > "$STUB/recover.jsonl"
}
# list <publish|recover> <id> <created> <path> <branch> <event> <repository> [conclusion] [started]: one more run of that
# workflow; started is its run_started_at, the time its latest attempt ran (default: the created time; 'absent' omits it)
list() {
	jq -cn --argjson id "$2" --arg created "$3" --arg path "$4" --arg branch "$5" --arg event "$6" --arg repo "$7" \
		--arg conclusion "${8:-}" --arg started "${9:-$3}" \
		'{id: $id, created_at: $created, path: $path, head_branch: $branch, event: $event, head_repository: {full_name: $repo},
		  conclusion: (if $conclusion == "" then null else $conclusion end)}
		  | if $started == "absent" then . else . + {run_started_at: $started} end' \
		>> "$STUB/$1.jsonl"
	jq -s '{workflow_runs: .}' "$STUB/$1.jsonl" > "$STUB/$1.json"
}
# run_at <id> <created_at> [started]: the run the chain reads the time of (started: its run_started_at, default the created time)
run_at() { jq -n --arg created "$2" --arg started "${3:-$2}" --argjson id "$1" \
	'{id: $id, created_at: $created} | if $started == "absent" then . else . + {run_started_at: $started} end' > "$STUB/run-$1.json"; }
# keeps <id> <time> <digit>: that run holds an artifact with that record
keeps() {
	jq -n '{artifacts: [{name: "apt-published-index", expired: false}]}' > "$STUB/artifacts-$1.json"
	printf '%s %064d\n' "$2" "$3" > "$STUB/content-$1"
}
read_record() {
	local rc=0
	rm -f "$WORK/record"
	PATH="$WORK/bin:$PATH" REPO=Glyndor/apt bash "$SCRIPT" "$WORK/record" > "$WORK/out" 2>&1 || rc=$?
	echo "$rc"
}
got() { cat "$WORK/record" 2> /dev/null || echo absent; }

PUB_OLD="2026-11-26T16:00:00Z $(printf '%064d' 1)"
REC_NEW="2026-11-27T09:00:00Z $(printf '%064d' 2)"
PUB_NEW="2026-11-27T10:00:00Z $(printf '%064d' 3)"

# 1. A recovery newer than the last publication: its record is the one returned.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
list recover 50 2026-11-27T09:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt; keeps 50 2026-11-27T09:00:00Z 2
check "a recovery newer than the last publication gives its record" "0 $REC_NEW" "$(read_record) $(got)"

# 2. A recovery older than the last publication: the publication's record is the one returned.
fresh
list publish 40 2026-11-27T10:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 40 2026-11-27T10:00:00Z 3
list recover 50 2026-11-26T09:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt; keeps 50 2026-11-26T09:00:00Z 4
check "a recovery older than the last publication gives the publication's record" "0 $PUB_NEW" "$(read_record) $(got)"

# 3. A recovery on another branch is ignored, however new.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
list recover 60 2026-11-27T12:00:00Z .github/workflows/recover.yml ci/other workflow_dispatch Glyndor/apt; keeps 60 2026-11-27T12:00:00Z 5
check "a recovery on another branch is ignored" "0 $PUB_OLD" "$(read_record) $(got)"

# 4. A recovery of a fork of this repository is ignored, however new.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
list recover 61 2026-11-27T12:00:00Z .github/workflows/recover.yml main workflow_dispatch someone/apt; keeps 61 2026-11-27T12:00:00Z 6
check "a recovery from another repository is ignored" "0 $PUB_OLD" "$(read_record) $(got)"

# 5. A run of recover.yml that is not started by hand is ignored, however new.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
list recover 62 2026-11-27T12:00:00Z .github/workflows/recover.yml main schedule Glyndor/apt; keeps 62 2026-11-27T12:00:00Z 7
check "a run of recover.yml not started by hand is ignored" "0 $PUB_OLD" "$(read_record) $(got)"

# 6. A recovery workflow that does not exist in the repository answers 404 for its runs: there are no recovery runs,
#    and the publication's own record decides.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
result="$(RECOVER_FAIL='Not Found' RECOVER_FAIL_CODE=404 read_record)"
check "a 404 from the listing of recover.yml is no recovery runs: the publication's record is read" "0 $PUB_OLD" "$result $(got)"

# 7. Any other failure of the listing of recover.yml stays fatal.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
result="$(RECOVER_FAIL='Server Error' RECOVER_FAIL_CODE=500 read_record)"
check "another failure of the listing of recover.yml is fatal" "1" "$result"
check "and it says the runs of the recovery cannot be listed" "1" "$(grep -c 'cannot list the runs of the recovery' "$WORK/out")"

# 8. A 404 from the listing of publish.yml stays fatal: the publication's own runs must be readable.
fresh
result="$(PUBLISH_FAIL='Not Found' PUBLISH_FAIL_CODE=404 read_record)"
check "a 404 from the listing of publish.yml is fatal" "1" "$result"

# --chain <run> <out>: the newest record of any run (newest) and the newest record of a run created before <run>, by
# its time and, when the times are equal, by its id (before). Each is a run id, a time and a sha256, or none.
chain() { rm -f "$WORK/chain"; PATH="$WORK/bin:$PATH" REPO=Glyndor/apt bash "$SCRIPT" --chain "$1" --self "${SELF:-99}" "$WORK/chain" > "$WORK/out" 2>&1; echo $?; }
chain_got() { cat "$WORK/chain" 2> /dev/null || echo absent; }
R1="$(printf '%064d' 1)"; R2="$(printf '%064d' 2)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
list recover 50 2026-11-27T09:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt; keeps 50 2026-11-27T09:00:00Z 2
run_at 50 2026-11-27T09:00:00Z
check "a run that wrote its own record is its own newest, and the one before it is the publication's" "0 newest 50 2026-11-27T09:00:00Z $R2 before 30 2026-11-26T16:00:00Z $R1" "$(chain 50) $(chain_got | tr '\n' ' ' | sed 's/ $//')"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
list recover 50 2026-11-27T09:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt
printf '{"artifacts":[]}\n' > "$STUB/artifacts-50.json"
run_at 50 2026-11-27T09:00:00Z
check "a run that wrote no record leaves the publication's as the newest and as the one before it" "0 newest 30 2026-11-26T16:00:00Z $R1 before 30 2026-11-26T16:00:00Z $R1" "$(chain 50) $(chain_got | tr '\n' ' ' | sed 's/ $//')"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
list publish 60 2026-11-27T12:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 60 2026-11-27T12:00:00Z 3
run_at 50 2026-11-27T09:00:00Z
check "a publication newer than the run refuses the chain, and no answer is written" "1 absent" "$(chain 50) $(chain_got | tr '\n' ' ' | sed 's/ $//')"
fresh
list publish 40 2026-11-27T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 40 2026-11-27T09:00:00Z 2
run_at 50 2026-11-27T09:00:00Z
check "runs created at the same time are ordered by id: 40 is before 50" "0 newest 40 2026-11-27T09:00:00Z $R2 before 40 2026-11-27T09:00:00Z $R2" "$(chain 50) $(chain_got | tr '\n' ' ' | sed 's/ $//')"
fresh
list recover 50 2026-11-27T09:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt
printf '{"artifacts":[]}\n' > "$STUB/artifacts-50.json"
run_at 50 2026-11-27T09:00:00Z
check "without any record before the run, before is none" "0 newest none before none" "$(chain 50) $(chain_got | tr '\n' ' ' | sed 's/ $//')"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt
printf 'not a record\n' > "$STUB/content-30"; keeps 30 2026-11-26T16:00:00Z 1; printf 'not a record\n' > "$STUB/content-30"
run_at 50 2026-11-27T09:00:00Z
check "a record that is not a record is fatal, not skipped" "1" "$(chain 50)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
run_at 50 2026-11-27T09:00:00Z
check "a listing that fails is fatal" "1" "$(PUBLISH_FAIL=Server PUBLISH_FAIL_CODE=500 chain 50)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
check "a run whose time cannot be read is fatal" "1 1" "$(chain 50) $(grep -c 'cannot read the time of run 50' "$WORK/out")"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt
run_at 50 not-a-time
check "a run whose time is not a time is fatal" "1 1" "$(chain 50) $(grep -c 'has no usable time' "$WORK/out")"
check "a run id that is not a number is refused with the usage" "2" "$(PATH="$WORK/bin:$PATH" REPO=Glyndor/apt bash "$SCRIPT" --chain x --self 99 "$WORK/chain" > /dev/null 2>&1; echo $?)"
check "a recovery's own run id that is not a number is refused with the usage" "2" "$(PATH="$WORK/bin:$PATH" REPO=Glyndor/apt bash "$SCRIPT" --chain 50 --self x "$WORK/chain" > /dev/null 2>&1; echo $?)"
check "--chain with an argument too many is refused with the usage" "2" "$(PATH="$WORK/bin:$PATH" REPO=Glyndor/apt bash "$SCRIPT" --chain 50 --self 99 "$WORK/chain" extra > /dev/null 2>&1; echo $?)"
check "--chain without --self is refused with the usage" "2" "$(PATH="$WORK/bin:$PATH" REPO=Glyndor/apt bash "$SCRIPT" --chain 50 "$WORK/chain" > /dev/null 2>&1; echo $?)"
check "--chain without its output file is refused with the usage" "2" "$(PATH="$WORK/bin:$PATH" REPO=Glyndor/apt bash "$SCRIPT" --chain 50 > /dev/null 2>&1; echo $?)"

# F4. A 404 from the listing of recover.yml means no recovery runs only while the repository has no such workflow.
fresh
printf '{"workflows":[{"path":".github/workflows/publish.yml"},{"path":".github/workflows/recover.yml"}]}\n' > "$STUB/workflows.json"
result="$(RECOVER_FAIL='Not Found' RECOVER_FAIL_CODE=404 read_record)"
check "a 404 from the listing of recover.yml is fatal when recover.yml is in the repository" "1" "$result"
fresh
result="$(RECOVER_FAIL='Not Found' RECOVER_FAIL_CODE=404 WORKFLOWS_FAIL='Server Error' read_record)"
check "a listing of the workflows that fails after a 404 of recover.yml is fatal" "1" "$result"

# F1. A run of either workflow created after the run recovered from refuses the recovery, with or without a record: it
# may have replaced the archive. The recovery's own run is not such a run, and a skipped run never reached the upload.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
run_at 30 2026-11-26T16:00:00Z
list publish 60 2026-11-27T12:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt
printf '{"artifacts":[]}\n' > "$STUB/artifacts-60.json"
check "a publication newer than the run, with no record, refuses the recovery and names it" \
	"1 run 60 published after run 30; recovering 30 would undo it" \
	"$(chain 30) $(grep -o 'run 60 published after run 30; recovering 30 would undo it' "$WORK/out" || true)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
run_at 30 2026-11-26T16:00:00Z
list publish 60 2026-11-27T12:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt failure
printf '{"artifacts":[]}\n' > "$STUB/artifacts-60.json"
check "a publication newer than the run that failed refuses the recovery, and says to recover from it instead" \
	"1 run 60 published after run 30; recovering 30 would undo it; to undo run 60, recover from it instead" \
	"$(chain 30) $(grep -o 'run 60 published after run 30; recovering 30 would undo it; to undo run 60, recover from it instead' "$WORK/out" || true)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
run_at 30 2026-11-26T16:00:00Z
list publish 60 2026-11-27T12:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt skipped
printf '{"artifacts":[]}\n' > "$STUB/artifacts-60.json"
check "a newer run that was skipped never reached the upload and does not refuse the recovery" "0" "$(chain 30)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
run_at 30 2026-11-26T16:00:00Z
list recover 99 2026-11-27T12:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt
printf '{"artifacts":[]}\n' > "$STUB/artifacts-99.json"
check "the recovery's own run, newer than the run recovered from, does not refuse it" "0" "$(SELF=99 chain 30)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
run_at 30 2026-11-26T16:00:00Z
list recover 70 2026-11-27T12:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt
printf '{"artifacts":[]}\n' > "$STUB/artifacts-70.json"
check "a recovery newer than the run recovered from, that is not this one, refuses it" \
	"1 run 70 published after run 30; recovering 30 would undo it; a recovery cannot be undone by another recovery; the way forward is an ordinary publication" \
	"$(SELF=99 chain 30) $(grep -o 'run 70 published after run 30; recovering 30 would undo it; a recovery cannot be undone by another recovery; the way forward is an ordinary publication' "$WORK/out" || true)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt; keeps 30 2026-11-26T16:00:00Z 1
run_at 30 2026-11-26T16:00:00Z
list publish 60 2026-11-27T12:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt cancelled
printf '{"artifacts":[]}\n' > "$STUB/artifacts-60.json"
check "a newer publication that was cancelled is named as one that cannot be recovered from, and not as one to recover from" \
	"1 run 60 published after run 30; recovering 30 would undo it; run 60 ended with cancelled and cannot be recovered from; the way forward is an ordinary publication" \
	"$(chain 30) $(grep -o 'run 60 published after run 30; recovering 30 would undo it; run 60 ended with cancelled and cannot be recovered from; the way forward is an ordinary publication' "$WORK/out" || true)"

# R1. A run started again after the one recovered from is later, though it was created before it: the way the record of
# a publication is kept, a re-run replaces the artifact of its first attempt and ran last. The recovery is refused.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success 2026-11-28T08:00:00Z
run_at 40 2026-11-27T09:00:00Z
printf '{"artifacts":[]}\n' > "$STUB/artifacts-30.json"
check "a run created before the one recovered from, and started again after it, refuses the recovery" \
	"1 run 30 published after run 40; recovering 40 would undo it; to undo run 30, recover from it instead" \
	"$(chain 40) $(grep -o 'run 30 published after run 40; recovering 40 would undo it; to undo run 30, recover from it instead' "$WORK/out" || true)"
# R2. The guard: the same older run, not started again, is not later than the one recovered from.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
run_at 40 2026-11-27T09:00:00Z
keeps 30 2026-11-26T16:00:00Z 1
check "an older run that was not started again is not later, and the recovery goes on" "0 0 1" \
	"$(chain 40) $(grep -c 'published after run 40' "$WORK/out") $(grep -c '^before 30 2026-11-26T16:00:00Z' "$WORK/chain")"
# R3. A wanted run without a start time is refused with one error line: there is no fallback to its created time.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success absent
run_at 40 2026-11-27T09:00:00Z
check "a run with no run_started_at is passed over, and not judged by its created time: the recovery goes on" "0 0" \
	"$(chain 40) $(grep -c '^::error::' "$WORK/out")"
# R4. The recovered run without a start time is refused the same way.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt
run_at 40 2026-11-27T09:00:00Z absent
printf '{"artifacts":[]}\n' > "$STUB/artifacts-30.json"
check "a recovered run without run_started_at is refused, and the error names it" "1 1 yes" \
	"$(chain 40) $(grep -c '^::error::' "$WORK/out") $(grep -q 'run 40 has no usable time' "$WORK/out" && echo yes || echo no)"

# F1. A run that has not started (queued, or cancelled before it started) has no start time and published nothing: it is
# passed over. A run that has finished with a start time missing is anomalous and refuses the read.
fresh
list publish 40 2026-11-27T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
keeps 40 2026-11-27T09:00:00Z 2
list publish 99 2026-11-28T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt "" absent
check "a queued run without a start time is passed over, and the record of the newest started run is read" "0 $REC_NEW" "$(read_record) $(got)"
fresh
list publish 40 2026-11-27T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
keeps 40 2026-11-27T09:00:00Z 2
list publish 99 2026-11-28T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt cancelled absent
check "a run cancelled before it started is passed over" "0 $REC_NEW" "$(read_record) $(got)"
fresh
list publish 40 2026-11-27T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
keeps 40 2026-11-27T09:00:00Z 2
list publish 99 2026-11-28T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt failure absent
check "a run with no start time that concluded failure is passed over, and the record of the started run is read" "0 $REC_NEW" "$(read_record) $(got)"
for conclusion in failure neutral stale action_required timed_out success; do
	fresh
	list publish 40 2026-11-27T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
	keeps 40 2026-11-27T09:00:00Z 2
	list publish 99 2026-11-28T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt "$conclusion" absent
	check "a run with no start time that concluded $conclusion is passed over" "0 $REC_NEW" "$(read_record) $(got)"
done
fresh
list publish 40 2026-11-27T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
keeps 40 2026-11-27T09:00:00Z 2
list publish 99 2026-11-28T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success not-a-time
check "a start time that is not a timestamp is refused with one error line, and the error names it" "1 1 yes" \
	"$(read_record) $(grep -c '^::error::' "$WORK/out") $(grep -q "run 99 has no usable time: 'not-a-time'" "$WORK/out" && echo yes || echo no)"
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
keeps 30 2026-11-26T16:00:00Z 1
list publish 99 2026-11-28T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt "" absent
run_at 50 2026-11-27T09:00:00Z
check "a queued run is not a later publication, and the chain reads the record before the run recovered from" "0 1" \
	"$(chain 50) $(grep -c '^before 30 2026-11-26T16:00:00Z' "$WORK/chain")"
# F4. The recovery's own run is not a record of the archive's history: a re-run of a recovery, whose first attempt wrote a
# record, is not refused by it.
fresh
list publish 30 2026-11-26T16:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
keeps 30 2026-11-26T16:00:00Z 1
list recover 99 2026-11-27T12:00:00Z .github/workflows/recover.yml main workflow_dispatch Glyndor/apt success
keeps 99 2026-11-27T12:00:00Z 5
run_at 50 2026-11-27T09:00:00Z
check "the recovery's own record, from its first attempt, is not the newest record: the one before the run recovered from is" "0 1" \
	"$(SELF=99 chain 50) $(grep -c '^newest 30 2026-11-26T16:00:00Z' "$WORK/chain")"
# R5. The recovered run is judged by its latest attempt too: run 40 was created before run 30 and started again after it,
# so run 30 is not later than the attempt of run 40 that the recovery is about.
fresh
list publish 30 2026-11-27T09:00:00Z .github/workflows/publish.yml main schedule Glyndor/apt success
run_at 40 2026-11-26T16:00:00Z 2026-11-28T08:00:00Z
keeps 30 2026-11-27T09:00:00Z 1
check "the recovered run is judged by the start of its latest attempt: a run created after it, and started before, is not later" "0 0 1" \
	"$(chain 40) $(grep -c 'published after run 40' "$WORK/out") $(grep -c '^before 30 2026-11-27T09:00:00Z' "$WORK/chain")"
echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
