#!/usr/bin/env bash
# The grace period of a new cron in .github/workflows/reusable-schedule-freshness.yml.
#
# A watcher added with the cron it watches has nothing on record until the
# first firing, and without a grace period it is born red. The grace is counted
# from the commit that added the cron, not the file: a workflow that was on the
# branch long before it gained a schedule gets the same grace as a new one. It
# applies only to a workflow with no scheduled run of any conclusion on record,
# whose cron was added to the branch less than the limit ago, and it passes with
# a notice that says when it ends. Past the limit it fails; a date that cannot be
# read (a history that cannot be deepened, a cron never added) fails; and a
# workflow with old runs and no recent one fails as it always did, because that
# is a dead cron. A cron that was already there and only edited does not restart
# the grace. A cron removed and added again does, and that is accepted: it needs
# write access to the default branch. The checkout is one commit deep, and the
# step deepens it only in the branch that needs the history.
#
# The step is read out of the workflow as it ships and run in a throwaway git
# repository whose commit dates are set, with a stub `gh` that answers by URL.
#
# Requires: git, python3 with PyYAML, GNU date.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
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
said() { printf '%s' "$1" | grep -q -- "$2" && echo 1 || echo 0; }

python3 -I - "$HERE/.github/workflows/reusable-schedule-freshness.yml" > "$WORK/step.sh" <<'PY'
import sys
import yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["freshness"]["steps"]
print(next(s["run"] for s in steps if s.get("name") == "Check the newest successful scheduled run"))
PY
check "the step was read from the workflow" "1" "$(grep -c 'git fetch --quiet --unshallow --no-tags origin' "$WORK/step.sh")"

# The checkout is one commit deep: the history is read in one branch only, and the
# step deepens it there, so every other run does not clone the repository's past.
check "the checkout of the workflow is one commit deep" "1" "$(python3 -I - "$HERE/.github/workflows/reusable-schedule-freshness.yml" <<'PY'
import sys
import yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["freshness"]["steps"]
print(next(s["with"]["fetch-depth"] for s in steps if str(s.get("uses", "")).startswith("actions/checkout@")))
PY
)"

# The stub: the count of scheduled runs of any conclusion for the URL that asks
# for it, and the newest run for the others; every call is recorded.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$2" >> "$GH_LOG"
if [ -n "${STUB_ERROR:-}" ]; then
	echo "gh: $STUB_ERROR" >&2
	exit 1
fi
case "$2" in
*per_page=1) printf '%s' "$STUB_TOTAL" ;;
*created=*) printf '%s' "$STUB_WINDOWED" ;;
*) printf '%s' "$STUB_LATEST" ;;
esac
STUB
printf '#!/bin/sh\n:\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/gh" "$WORK/bin/sleep"

# The workflow file with its schedule, or with another trigger and no cron line.
scheduled() { printf 'on:\n  schedule:\n    - cron: "%s"\n' "${1:-23 5 * * 1}"; }
unscheduled() { printf 'on:\n  push:\n    branches: [main]\n'; }

# Commit what is staged, dated <$1> (a date that date(1) reads, such as "16 days ago").
commit_at() { # <date> <message>
	when="$(date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ)"
	GIT_AUTHOR_DATE="$when" GIT_COMMITTER_DATE="$when" \
		git -C "$WORK/r" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm "$2"
}

# Write the workflow file as <content>, and commit it dated <date>.
put() { # <date> <content> <message>
	printf '%s\n' "$2" > "$WORK/r/.github/workflows/new.yml"
	git -C "$WORK/r" add -A
	commit_at "$1" "$3"
}

# A repository with one old commit and no workflow file.
fresh() {
	rm -rf "$WORK/r" "$WORK/shallow"
	mkdir -p "$WORK/r/.github/workflows"
	git -C "$WORK/r" init -q -b main
	echo base > "$WORK/r/README.md"
	git -C "$WORK/r" add -A
	commit_at "40 days ago" base
}

# A repository whose workflow file was added <days> ago with its schedule, or never (-).
repo() {
	fresh
	if [ "$1" != - ]; then
		put "$1 days ago" "$(scheduled)" add
	fi
}

# The date of the newest commit, as the notice words it.
head_date() { date -u -d "@$(git -C "$WORK/r" log -1 --format=%ct)" +%Y-%m-%dT%H:%M:%SZ; }

run() { # $1=dir $2=total scheduled runs $3=newest run (unwindowed) -> out, rc
	: > "$WORK/gh.log"
	out="$(cd "$1" && PATH="$WORK/bin:$PATH" GH_LOG="$WORK/gh.log" STUB_TOTAL="$2" STUB_WINDOWED="" \
		STUB_LATEST="$3" STUB_ERROR="${STUB_ERROR:-}" GH_TOKEN=dummy REPO=owner/repo WORKFLOW=new.yml MAX_AGE_DAYS=15 \
		MAX_AGE_HOURS='' ANY_CONCLUSION=false bash -e -o pipefail "$WORK/step.sh" 2>&1)"
	rc=$?
}

repo 3; run "$WORK/r" 0 ""
check "a new workflow with no run on record, added three days ago, passes" "0" "$rc"
check "and says it is in its grace period" "1" "$(said "$out" '::notice::new.yml has no scheduled run on record yet')"
check "and when the grace ends, the limit after the commit that added it" "1" \
	"$(said "$out" "grace period until $(date -u -d "@$(( $(git -C "$WORK/r" log -1 --format=%ct) + 15 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ)")"
check "and it asked whether any scheduled run exists at all" "1" "$(grep -c 'event=schedule&per_page=1$' "$WORK/gh.log")"

repo 16; run "$WORK/r" 0 ""
check "the same workflow added sixteen days ago, past the limit, fails" "1" "$rc"
check "and says there is no run on record" "1" "$(said "$out" 'No successful scheduled run on record for new.yml')"

repo 3; run "$WORK/r" 2 ""
check "a new workflow whose scheduled runs all failed gets no grace" "1" "$rc"

repo 3; run "$WORK/r" 4 "$(date -u -d '30 days ago' +%Y-%m-%dT%H:%M:%SZ)"
check "a workflow with old runs and no recent one fails as always" "1" "$rc"
check "and is reported by the age of its newest run" "1" "$(said "$out" 'last succeeded on a schedule 30 days ago')"

repo 3; git clone -q --depth 1 "file://$WORK/r" "$WORK/shallow"; run "$WORK/shallow" 0 ""
check "a one-commit checkout is deepened, so the schedule is dated and the grace applies" "0" "$rc"
check "and the grace is the one the full history gives" "1" "$(said "$out" '::notice::new.yml has no scheduled run on record yet')"
check "and the checkout is no longer shallow" "false" "$(git -C "$WORK/shallow" rev-parse --is-shallow-repository)"

repo 3; git clone -q --depth 1 "file://$WORK/r" "$WORK/shallow"; git -C "$WORK/shallow" remote set-url origin "file://$WORK/nowhere"; run "$WORK/shallow" 0 ""
check "a one-commit checkout that cannot be deepened, which cannot date the schedule, fails" "1" "$rc"
check "and says the date could not be read" "1" "$(said "$out" 'could not be read, or lies in the future, so no grace period applies')"
check "and the checkout is still shallow" "true" "$(git -C "$WORK/shallow" rev-parse --is-shallow-repository)"

repo 3; git clone -q --depth 1 "file://$WORK/r" "$WORK/shallow"; run "$WORK/shallow" 4 "$(date -u -d '1 day ago' +%Y-%m-%dT%H:%M:%SZ)"
check "a workflow with a recent run never needs the history, and the checkout stays shallow" "true" "$(git -C "$WORK/shallow" rev-parse --is-shallow-repository)"

repo -; run "$WORK/r" 0 ""
check "a workflow whose cron was never added fails" "1" "$rc"
check "for the same reason" "1" "$(said "$out" 'could not be read, or lies in the future, so no grace period applies')"

# A commit dated in the future, which its committer can do, is no date.
repo -
put "400 days" "$(scheduled)" "add, dated ahead"
run "$WORK/r" 0 ""
check "a workflow whose cron was added at a date in the future gets no grace" "1" "$rc"
check "and is told the date is unreadable or ahead" "1" "$(said "$out" 'could not be read, or lies in the future, so no grace period applies')"

# An old workflow that gains its schedule: the grace is the schedule's.
fresh; put "30 days ago" "$(unscheduled)" "add the workflow"
put "2 hours ago" "$(scheduled)" "add the schedule"
run "$WORK/r" 0 ""
check "an old workflow whose schedule was added today, with no run on record, passes" "0" "$rc"
check "and says the schedule was added on that date" "1" \
	"$(said "$out" "Its schedule was added to the branch on $(head_date), so it is in its grace period")"
check "and the grace ends the limit after the schedule's commit" "1" \
	"$(said "$out" "grace period until $(date -u -d "@$(( $(git -C "$WORK/r" log -1 --format=%ct) + 15 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ)")"

fresh; put "30 days ago" "$(unscheduled)" "add the workflow"
put "16 days ago" "$(scheduled)" "add the schedule"
run "$WORK/r" 0 ""
check "an old workflow whose schedule was added past the limit fails" "1" "$rc"
check "and says there is no run on record" "1" "$(said "$out" 'No successful scheduled run on record for new.yml')"

# The schedule was there before and this commit only edits it: the grace is
# the first schedule's, which is long past the limit.
fresh; put "30 days ago" "$(unscheduled)" "add the workflow"
put "20 days ago" "$(scheduled '23 5 * * 1')" "add the schedule"
put "2 hours ago" "$(scheduled '24 5 * * 1')" "move the schedule"
run "$WORK/r" 0 ""
check "an old schedule that was only edited today gets no new grace" "1" "$rc"
check "and no grace notice is printed" "0" "$(said "$out" '::notice::new.yml has no scheduled run')"

# A schedule removed and added again starts the grace over: accepted, because it
# needs write access to the default branch.
fresh; put "30 days ago" "$(scheduled)" "add the schedule"
put "20 days ago" "$(unscheduled)" "drop the schedule"
put "2 hours ago" "$(scheduled)" "add the schedule again"
run "$WORK/r" 0 ""
check "a schedule removed and added again today gets the grace from today" "0" "$rc"
check "and says it was added on that date" "1" \
	"$(said "$out" "Its schedule was added to the branch on $(head_date), so it is in its grace period")"

# A schedule added in the future is no date either.
fresh; put "30 days ago" "$(unscheduled)" "add the workflow"
put "400 days" "$(scheduled)" "add the schedule, dated ahead"
run "$WORK/r" 0 ""
check "an old workflow whose schedule is dated in the future gets no grace" "1" "$rc"

# Any scheduled run on record ends the grace, whatever the dates.
fresh; put "30 days ago" "$(unscheduled)" "add the workflow"
put "2 hours ago" "$(scheduled)" "add the schedule"
run "$WORK/r" 3 ""
check "an old workflow with a run on record gets no grace, though its schedule is new" "1" "$rc"
check "and no grace notice is printed" "0" "$(said "$out" '::notice::new.yml has no scheduled run')"

# GitHub answers 404 for a workflow file it does not know yet: a schedule added on a
# pull request. With the file in the checkout it has no run on record, and the grace
# applies as it does for any new cron; without it, the watched workflow does not exist.
fresh; put "2 hours ago" "$(scheduled)" "add the schedule"
STUB_ERROR="Not Found (HTTP 404)" run "$WORK/r" 0 ""
check "a 404 for a cron added today, with the file in the checkout, passes" "0" "$rc"
check "and says it is in its grace period" "1" "$(said "$out" '::notice::new.yml has no scheduled run on record yet')"
check "and says nothing does not exist" "0" "$(said "$out" 'does not exist')"

repo 16
STUB_ERROR="Not Found (HTTP 404)" run "$WORK/r" 0 ""
check "a 404 for a cron added past the limit, with the file in the checkout, fails" "1" "$rc"
check "and says there is no run on record" "1" "$(said "$out" 'No successful scheduled run on record for new.yml')"

repo -
STUB_ERROR="Not Found (HTTP 404)" run "$WORK/r" 0 ""
check "a 404 with no such file in the checkout fails" "1" "$rc"
check "and says the watched workflow does not exist" "1" "$(said "$out" 'The watched workflow new.yml does not exist')"
check "and gives no grace notice" "0" "$(said "$out" '::notice::')"

repo 3
STUB_ERROR="Server Error (HTTP 500)" run "$WORK/r" 0 ""
check "any other API error fails as before" "1" "$rc"
check "and shows the error" "1" "$(said "$out" 'HTTP 500')"
check "and gives no grace notice" "0" "$(said "$out" '::notice::')"

mkdir -p "$WORK/nogit"; run "$WORK/nogit" 0 ""
check "a checkout with no history at all fails" "1" "$rc"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
