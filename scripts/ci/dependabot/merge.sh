#!/usr/bin/env bash
#
# Merge one Dependabot pull request that only raises patch or minor versions and whose checks are
# all green. A major version, anything that cannot be read as patch or minor, and a change to what
# verifies release signatures wait for a person. What could merge and does not (behind main, held,
# refused) is written in one issue.
#
# Nothing is merged before this repository has seen what it proposes for MIN_AGE_DAYS: first-seen.sh
# marks each proposal the first time and measures from the date GitHub gave the mark. No decision is
# taken from the text of the pull request, and no update is exempt.
#
# Nothing of the pull request is checked out or run: its data is read through the API. The level, the
# files and the sign-off are those of one head; first-seen.sh reads the files by that hash, the head is
# asked again before the merge, and the merge names it, so a later push is not merged.
#
# The merge is the last thing a pass does. With GUARD_JOB set, a merge of an earlier pass that the
# guard of main never judged comes first: it is handed on again and nothing is merged on top of it.
#
# Environment: GH_TOKEN and REPO. HOLD_PATHS: path prefixes, separated by spaces, that a person
# merges. MIN_AGE_DAYS (7), passed on to first-seen.sh. GUARD_WORKFLOW: asked, before the script
# ends, to judge the merge commit of this pass or of an earlier one. GUARD_JOB: when set, a check run
# of that name is left in progress on a commit this pass merged, for the guard of main to close. One still in
# progress after STALE_SECONDS (3600) is closed as failed and the guard is asked again; a verdict of
# the guard replaces that failure.
# JOB_STARTED (epoch seconds, default: when this script started) and MERGE_BEFORE (420): no merge
# once that many seconds of the job have passed, to leave time for what follows a merge.
set -euo pipefail
export LC_ALL=C

: "${REPO:?REPO is required}"
export HOLD_PATHS="${HOLD_PATHS:-}"
export MIN_AGE_DAYS="${MIN_AGE_DAYS:-7}"
GUARD_JOB="${GUARD_JOB:-}"
GUARD_WORKFLOW="${GUARD_WORKFLOW:-}"
MERGE_BEFORE="${MERGE_BEFORE:-420}"
STALE_SECONDS="${STALE_SECONDS:-3600}"
started="${JOB_STARTED:-$(($(date +%s) - SECONDS))}"
TITLE_ISSUE="Dependabot pull requests are waiting for a person"
BOT="github-actions[bot]"
SEEN="$(dirname "${BASH_SOURCE[0]}")/first-seen.sh"

# Every call to GitHub has a deadline, so a hanging one cannot use up the time of the job.
# shellcheck disable=SC2032,SC2033 # timeout runs the program, not this function, which is meant
gh() { timeout "${GH_TIMEOUT:-60}" gh "$@"; }

say() { printf 'dependabot-merge: %s\n' "$*"; }

# Whether a pull request is Dependabot's: `gh pr` names the app one way and the REST API the other.
# The judging workflow carries this same line, and a suite holds the two together.
DEPENDABOT='def dependabot: . == "app/dependabot" or . == "dependabot[bot]";'

# "minor" when every commit is Dependabot's and every dependency it names is a patch or minor raise.
level() { # <pull request json>
	jq -r '
		def bot: (.authors // []) | length > 0 and (map(.login) - ["dependabot[bot]", "app/dependabot"] | length == 0);
		if (.commits | length) == 0 or (all(.commits[]; bot) | not) then "not-only-dependabot"
		# The commits have to be those of the head that is judged.
		elif .commits[-1].oid != .headRefOid then "unreadable"
		else
			([.commits[].messageBody] | join("\n")) as $m
			| [$m | scan("(?m)^- dependency-name:")] as $named
			| [$m | scan("(?m)^  update-type: version-update:semver-([a-z]+)") | .[0]] as $types
			| if ($named | length) == 0 then "unreadable"
			  elif any($types[]; . != "patch" and . != "minor") then "major"
			  elif ($types | length) == ($named | length) then "minor"
			  else "unreadable" end
		end' <<<"$1"
}

# Dependabot's own trailer, and the only one this job ever writes: release notes quoted in a
# message can carry anybody's.
SIGNOFF="Signed-off-by: dependabot[bot] <support@github.com>"
# Every commit ends with it: it is looked for in the last paragraph of each message.
signed() { # <pull request json>
	jq -e --arg l "$SIGNOFF" 'all(.commits[]; .messageBody | gsub("\r"; "") | sub("\\s+$"; "")
		| split("\n\n") | last // "" | split("\n") | any(. == $l))' <<<"$1" >/dev/null
}

# Open or not, only what the bot wrote counts as already said.
tell() { # <line>...
	local issues issue number written line
	local -a new=()
	issues="$(gh api --paginate "repos/$REPO/issues?state=all&creator=github-actions%5Bbot%5D&per_page=100" \
		--jq '.[] | select(.pull_request == null)' | jq -cs .)"
	issue="$(jq -c --arg t "$TITLE_ISSUE" --arg b "$BOT" '[.[] | select(.title == $t and .user.login == $b)] | max_by(.number) // empty' <<<"$issues")"
	number="" written=""
	if [ -n "$issue" ]; then
		number="$(jq -r .number <<<"$issue")"
		# Anyone with write access can edit a body or a comment: only an unedited comment of the bot counts.
		written="$(gh api --paginate "repos/$REPO/issues/$number/comments?per_page=100" \
			--jq ".[] | select(.user.login == \"$BOT\" and .updated_at == .created_at) | .body")"
	fi
	for line in "$@"; do
		grep -qF -- "$line" <<<"$written" || new+=("- $line")
	done
	[ "${#new[@]}" -gt 0 ] || return 0
	if [ -z "$number" ]; then
		number="$(gh issue create -R "$REPO" --title "$TITLE_ISSUE" --label type:deps --body "$(printf '%s\n' "${new[@]}")")"
		gh issue comment "$number" -R "$REPO" --body "$(printf '%s\n' "${new[@]}")" >/dev/null
		return 0
	fi
	[ "$(jq -r .state <<<"$issue")" = open ] || gh issue reopen "$number" -R "$REPO" >/dev/null
	gh issue comment "$number" -R "$REPO" --body "$(printf '%s\n' "${new[@]}")" >/dev/null
}

# A check this job left in progress and nobody closed is closed as failed once it is old. It stays
# marked "unjudged", so the guard is still asked, and its verdict replaces it.
expire() { # <commit> <name, encoded>
	local date runs id started_at
	runs="$(gh api "repos/$REPO/commits/$1/check-runs?check_name=$2&filter=all&per_page=100" \
		--jq '.check_runs[] | select(.app.id == 15368 and .status != "completed" and .external_id == "unjudged") | "\(.id) \(.started_at)"')" || return 0
	[ -n "$runs" ] || return 0
	date="$(gh api -i rate_limit | tr -d '\r' | sed -n 's/^[Dd]ate: //p')" || return 0
	[ -n "$date" ] || return 0
	while read -r id started_at; do
		[ $(($(date -u -d "$date" +%s) - $(date -u -d "$started_at" +%s))) -ge "$STALE_SECONDS" ] || continue
		gh api -X PATCH "repos/$REPO/check-runs/$id" -f status=completed -f conclusion=failure >/dev/null || true
	done <<<"$runs"
}

# The oldest of the last commits of main that this job merged and the guard has given no verdict on.
# A verdict is a run the judge marked "judged"; a run of the guard of main itself is not one.
# GitHub's records say both: who merged the pull request and the check runs of the commit.
unjudged() {
	local name commits commit done_runs number
	name="$(jq -rn --arg n "$GUARD_JOB" '$n | @uri')"
	commits="$(gh api "repos/$REPO/commits?sha=main&per_page=20" --jq '.[].sha' | tac)"
	for commit in $commits; do
		done_runs="$(gh api "repos/$REPO/commits/$commit/check-runs?check_name=$name&filter=all&per_page=100" \
			--jq '[.check_runs[] | select(.app.id == 15368 and .status == "completed" and .external_id == "judged")] | length')"
		[ "$done_runs" = 0 ] || continue
		number="$(gh api "repos/$REPO/commits/$commit/pulls?per_page=100" \
			--jq "$DEPENDABOT [.[] | select(.merge_commit_sha == \"$commit\" and .base.ref == \"main\" and (.user.login | dependabot)) | .number][0] // empty")"
		[ -n "$number" ] || continue
		[ "$(gh api "repos/$REPO/pulls/$number" --jq '.merged_by.login')" = "$BOT" ] || continue
		expire "$commit" "$name"
		printf '%s\n' "$commit"
		return 0
	done
}

# The next push to main asks for the guard of this commit: it must find one running. Called only for
# a commit this pass merged: a check on any other would never be closed.
running() {
	[ -n "$GUARD_JOB" ] || return 0
	check_id="$(gh api -X POST "repos/$REPO/check-runs" -f name="$GUARD_JOB" -f head_sha="$merge_commit" \
		-f status=in_progress -f external_id=unjudged --jq .id)" || check_id=""
}

# Apart, so that an issue that cannot be written does not stop the merge.
rc=0
report() { # <line>...
	[ "$#" -gt 0 ] || return 0
	set +e
	(set -e; tell "$@")
	local status=$?
	set -e
	[ "$status" -eq 0 ] || rc=1
}
waiting=()
merged=0
merge_commit=""
check_id=""
# However this ends, a merge already made has to reach the guard: it is asked from here, and not from
# a later step of the workflow, which would need a condition on what this script says. A check the
# guard was not asked about is closed; it stays marked "unjudged", so the next pass asks again.
# shellcheck disable=SC2317,SC2329 # reached through the trap
finish() {
	local status=$?
	if [ -n "$GUARD_WORKFLOW" ] && [ -n "$merge_commit" ] &&
		! gh workflow run "$GUARD_WORKFLOW" -R "$REPO" --ref main -f commit="$merge_commit" </dev/null; then
		say "the guard could not be asked about $merge_commit"
		[ -z "$check_id" ] ||
			gh api -X PATCH "repos/$REPO/check-runs/$check_id" -f status=completed -f conclusion=failure </dev/null >/dev/null || true
		status=1
	fi
	[ -z "${GITHUB_OUTPUT:-}" ] ||
		printf 'merged=%s\nmerge_commit=%s\ncheck_id=%s\n' "$merged" "$merge_commit" "$check_id" >>"$GITHUB_OUTPUT"
	exit "$status"
}
# The pass ends here, with what it reported.
leave() {
	exit "$rc"
}
trap finish EXIT
if [ -n "$GUARD_JOB" ]; then
	merge_commit="$(unjudged)"
	if [ -n "$merge_commit" ]; then
		say "$merge_commit was merged and never judged: the guard is asked first and nothing is merged"
		# A pass after the merge, and still no verdict: this is where that is said.
		report "the merge ${merge_commit:0:12} has no verdict of the guard of main: read the runs of $GUARD_WORKFLOW"
		leave
	fi
fi
candidate=""
numbers="$(gh pr list -R "$REPO" --state open --limit 50 --json number,author,isDraft,isCrossRepository,baseRefName \
	--jq "$DEPENDABOT"'.[] | select((.author.login | dependabot)
		and (.isDraft | not) and (.isCrossRepository | not) and .baseRefName == "main") | .number')"
for n in $numbers; do
	[[ "$n" =~ ^[0-9]+$ ]] || continue
	pr="$(gh pr view "$n" -R "$REPO" --json number,title,author,isDraft,isCrossRepository,baseRefName,headRefName,headRefOid,mergeStateStatus,commits)"
	# Asked again of the pull request itself: the list was read a moment ago.
	jq -e "$DEPENDABOT"'(.author.login | dependabot)
		and (.isDraft | not) and (.isCrossRepository | not) and .baseRefName == "main"' <<<"$pr" >/dev/null || continue
	found="$(level "$pr")"
	sha="$(jq -r .headRefOid <<<"$pr")"
	state="$(jq -r .mergeStateStatus <<<"$pr")"
	# Every proposal is marked the day it is first seen, whatever else holds it.
	verdict="$(timeout 120 bash "$SEEN" "$n" "$sha" main)" || verdict=unknown
	if [ "$verdict" = new ]; then
		say "#$n is seen for the first time"
		continue
	fi
	case "$found" in
	minor) ;;
	major)
		say "#$n is left for a person: $found"
		continue
		;;
	*)
		waiting+=("#$n at ${sha:0:12}: it cannot be read as a patch or minor of Dependabot's alone")
		continue
		;;
	esac
	if [ "$verdict" = held ]; then
		waiting+=("#$n at ${sha:0:12}: it changes what verifies release signatures")
		continue
	fi
	if ! signed "$pr"; then
		waiting+=("#$n at ${sha:0:12}: a commit of it lacks Dependabot's sign-off")
		continue
	fi
	case "$state" in
	CLEAN) ;;
	BEHIND | DIRTY)
		waiting+=("#$n at ${sha:0:12}: it is behind main; comment @dependabot rebase on it")
		continue
		;;
	*)
		say "#$n waits for its checks: $state"
		continue
		;;
	esac
	# One merge a pass: the next one has to be judged against the main this one leaves.
	[ -z "$candidate" ] || continue
	case "$verdict" in
	ready) ;;
	young)
		say "#$n waits until it has been seen for $MIN_AGE_DAYS days"
		continue
		;;
	*)
		waiting+=("#$n at ${sha:0:12}: how long what it proposes has been seen cannot be told")
		continue
		;;
	esac
	candidate="$n"
	candidate_sha="$sha"
	# The subject is the first line of the title, without control characters, and the number, 200
	# characters at most in all. The title carries the dependency's own text, and a further line
	# could be read as a trailer.
	subject="$(jq -r --arg n "$n" '" (#\($n))" as $s
		| ((.title | split("\n")[0] // "") | gsub("[[:cntrl:]]"; ""))[0:200 - ($s | length)] + $s' <<<"$pr")"
done

report "${waiting[@]}"

if [ -n "$candidate" ] && [ $(($(date +%s) - started)) -ge "$MERGE_BEFORE" ]; then
	say "#$candidate is left for the next pass: this one has run too long to merge"
elif [ -n "$candidate" ] && [ "$(gh api "repos/$REPO/pulls/$candidate" --jq .head.sha)" != "$candidate_sha" ]; then
	say "#$candidate moved while it was judged: it is left for the next pass"
elif [ -n "$candidate" ]; then
	n="$candidate"
	# The REST merge asks for write access to contents alone, and answers with the commit it made.
	if merge_commit="$(gh api -X PUT "repos/$REPO/pulls/$n/merge" -f sha="$candidate_sha" -f merge_method=squash \
		-f commit_title="$subject" -f commit_message="$SIGNOFF" --jq .sha)"; then
		merged="$n"
		say "#$n merged as $merge_commit"
		running
	else
		# An answer can be lost after the merge was made. It is this pass's only when the pull request
		# says the job token merged the head that was judged.
		merge_commit=""
		after="$(gh api "repos/$REPO/pulls/$n" --jq 'if .merged then "\(.merge_commit_sha) \(.merged_by.login) \(.head.sha)" else "" end')" || after=""
		read -r commit by head <<<"$after" || true
		if [ "${by:-}" = "$BOT" ] && [ "${head:-}" = "$candidate_sha" ]; then
			merge_commit="$commit"
			merged="$n"
			say "#$n merged as $merge_commit"
			running
		else
			report "#$n at ${candidate_sha:0:12}: GitHub refused the merge"
		fi
	fi
fi
leave
