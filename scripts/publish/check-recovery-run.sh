#!/usr/bin/env bash
#
# Refuses to recover from a run that is not a finished, successful publication of
# this repository, started from main. recover.yml calls it before it downloads
# anything, so a recovery can only be built on the index a publication kept.
#
#   check-recovery-run.sh <run-id> <out-file>
#
# Env: REPO (owner/name), GH_TOKEN with actions: read. Exit 0 when the run is a
# finished publication; 1 when it is not, or when GitHub's answer cannot be read.
#
# A publication keeps its index as an artifact named previous-index-<attempt>, once per attempt of the run: a
# job that is run again must not replace what an earlier attempt kept. The artifact read is the lowest attempt
# that kept one; its name is written to <out-file>. A run with no such artifact, or with two for one attempt,
# is refused.
#
# The run must be of .github/workflows/publish.yml, on main of this repository,
# started by the schedule or by hand, and completed with success or failure. A
# run of another workflow, branch, fork or event is refused. A run that failed
# is accepted: its read-back failed after the archive was replaced, and the index
# it kept is the one the archive served before it, which is the set a recovery
# publishes again; the bucket read refuses when the archive still serves that
# index. A run that was cancelled or timed out is refused: it may have stopped
# halfway through the upload, so what it kept is not known.
#
# The branch name alone does not place the run, because a tag named main reads the same, so the run's commit is also
# checked against main's history, and these checks come before the artifacts of the run are listed:
#   - a run whose commit id is not 40 lowercase hex characters is refused: it has no usable commit;
#   - a commit of main that cannot be read, or is not a commit id, is fatal;
#   - a tag named main that exists is refused, since a run on it would read as a run on main; only a 404 means none;
#   - a run whose commit is not in the history of main (compare not "ahead" or "identical") is refused;
#   - any failure of the three calls to GitHub is fatal, with nothing written to the output file.
set -euo pipefail
export LC_ALL=C

[ "$#" -eq 2 ] || { echo "::error::usage: check-recovery-run.sh <run-id> <out-file>" >&2; exit 2; }
id="$1"
out="$2"
[[ "$id" =~ ^[0-9]+$ ]] || { echo "::error::$id is not a run id" >&2; exit 1; }
[ -n "${REPO:-}" ] || { echo "::error::REPO is not set" >&2; exit 2; }

run="$(gh api "repos/$REPO/actions/runs/$id" \
	--jq '[.path, .head_branch, .event, .status, (.conclusion // "-"), (.repository.full_name // "-"), (.head_sha // "-")] | @tsv')" \
	|| { echo "::error::cannot read run $id; what it served cannot be established" >&2; exit 1; }
# A run that has no conclusion yet answers "-": tab is white space to read, so an
# empty field would shift the ones after it.
IFS=$'\t' read -r path branch event status conclusion repo head_sha <<< "$run"

fail() { echo "::error::run $id is not a finished publication to recover from: $*" >&2; exit 1; }
[ "$path" = .github/workflows/publish.yml ] || fail "it is $path, not the publication"
[ "$branch" = main ] || fail "it ran on $branch, not main"
case "$event" in schedule | workflow_dispatch) ;; *) fail "it was started by $event" ;; esac
[ "$repo" = "$REPO" ] || fail "it belongs to $repo, not $REPO"
[ "$status" = completed ] || fail "it is $status"
case "$conclusion" in
	success | failure) ;;
	*) fail "it concluded with $conclusion" ;;
esac

# The commit the run was started on, then main's commit, then the proof that the first is in the second's history.
[[ "$head_sha" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::run $id has no usable commit" >&2; exit 1; }
main_sha="$(gh api "repos/$REPO/git/ref/heads/main" --jq .object.sha)" \
	|| { echo "::error::cannot read the commit of main in $REPO" >&2; exit 1; }
[[ "$main_sha" =~ ^[0-9a-f]{40}$ ]] \
	|| { echo "::error::the commit of main in $REPO is not a commit id: $main_sha" >&2; exit 1; }
# A tag named main answers the same branch-name test: refuse it if it exists. Only a 404 says there is none.
tag_err="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-.}}/check-recovery-tag.XXXXXX")"
trap 'rm -f "$tag_err"' EXIT
if gh api "repos/$REPO/git/ref/tags/main" --jq .object.sha > /dev/null 2> "$tag_err"; then
	echo "::error::a tag named main exists in $REPO: a run on it reads as a run on main; delete the tag and start again" >&2
	exit 1
fi
case "$(cat "$tag_err")" in
	*"HTTP 404"*) ;;
	*) echo "::error::cannot tell whether a tag named main exists in $REPO" >&2; exit 1 ;;
esac
# Compared as base = the run's commit, head = main: "ahead" means main has the run's commit in its history.
status="$(gh api "repos/$REPO/compare/$head_sha...$main_sha" --jq .status)" \
	|| { echo "::error::cannot compare run $id's commit with main" >&2; exit 1; }
case "$status" in
	ahead | identical) ;;
	*) echo "::error::run $id ran on commit $head_sha, which is not in the history of main" >&2; exit 1 ;;
esac

# The artifacts of the run: the names of the attempts that kept an index, unexpired. A name that is not
# previous-index-<number> is not one of them, and two names for the same attempt cannot both be read.
artifacts="$(gh api "repos/$REPO/actions/runs/$id/artifacts?per_page=100" --paginate \
	--jq '.artifacts[] | select(.expired == false) | .name')" \
	|| fail "cannot list the artifacts of run $id; which index it kept cannot be established"
best=""; best_attempt=""; seen=" "
while IFS= read -r name; do
	# An attempt is its number: no leading zero, at most four digits. Zero-padded is not a form the publication writes.
	case "$name" in
		previous-index-0*) [[ "$name" =~ ^previous-index-0[0-9]*$ ]] \
			&& fail "it keeps an index named $name, which the publication does not write" ;;
	esac
	[[ "$name" =~ ^previous-index-([1-9][0-9]{0,3})$ ]] || continue
	attempt="${BASH_REMATCH[1]}"
	case "$seen" in
		*" $attempt "*) fail "it keeps two indexes for attempt $attempt" ;;
	esac
	seen="$seen$attempt "
	if [ -z "$best" ] || [ "$attempt" -lt "$best_attempt" ]; then
		best="$name"; best_attempt="$attempt"
	fi
done <<< "$artifacts"
[ -n "$best" ] || fail "it keeps no index of any attempt (no previous-index-<attempt> artifact)"
printf '%s\n' "$best" > "$out"

echo "run $id is a finished publication of $REPO from main; its index is $best"
