#!/usr/bin/env bash
#
# What the last publication of this archive left behind: the Date and SHA256 of the InRelease it published, from the
# artifact its own run kept. Whoever can write the bucket cannot write that.
#
#   read-publication-record.sh <out-file>
#   read-publication-record.sh --chain <run-id> <out-file>
#
# Writes '<time> <sha256>', or 'none' when no run that is read has recorded one. Env: REPO (owner/name), GH_TOKEN with
# actions: read.
#
# --chain reads the same records for a recovery and writes two lines: 'newest <run> <time> <sha256>', the newest record
# of any run that is read (or 'newest none'), and 'before <run> <time> <sha256>', the newest record of a run started
# before <run-id> (by its time, and by its id when the times are equal), or 'before none'. The run's own record, if it
# wrote one, is the newest; it is never the 'before' one. The time of a run is run_started_at, the start of its latest
# attempt: a run that is run again is later than when it was created.
#
# The runs read are those of the last 91 days, the life of the artifact a publication keeps: every page of them is
# listed, not only the first, and they are walked from the newest to the oldest, because the order of a page is not the
# order of their creation.
#
# Only a run on main of this repository is read: of .github/workflows/publish.yml, started by the schedule or by hand,
# and of .github/workflows/recover.yml, started by hand. The newest of them holds the record. An artifact of the same
# name from another workflow, branch, fork or event is ignored. Any answer of GitHub that
# cannot be read is a failure, never 'none'.
set -euo pipefail
export LC_ALL=C

NAME="apt-published-index"
chain=""; self=""
if [ "${1:-}" = --chain ]; then
	[ "$#" -eq 5 ] && [ "$3" = --self ] || { echo "::error::usage: read-publication-record.sh --chain <run-id> --self <run-id> <out-file>" >&2; exit 2; }
	chain="$2"; self="$4"; out="$5"
	[[ "$chain" =~ ^[0-9]+$ ]] || { echo "::error::usage: read-publication-record.sh --chain <run-id> --self <run-id> <out-file>: '$chain' is not a run id" >&2; exit 2; }
	[[ "$self" =~ ^[0-9]+$ ]] || { echo "::error::usage: read-publication-record.sh --chain <run-id> --self <run-id> <out-file>: '$self' is not a run id" >&2; exit 2; }
else
	[ "$#" -eq 1 ] || { echo "::error::usage: read-publication-record.sh <out-file>" >&2; exit 2; }
	out="$1"
fi
[ -n "${REPO:-}" ] || { echo "::error::REPO is not set" >&2; exit 2; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chain_at=""
if [ -n "$chain" ]; then
	chain_at="$(gh api "repos/$REPO/actions/runs/$chain" --jq .run_started_at)" \
		|| { echo "::error::cannot read the time of run $chain" >&2; exit 1; }
	[[ "$chain_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
		|| { echo "::error::run $chain has no usable time: '$chain_at'" >&2; exit 1; }
fi

# The artifact of a publication is kept for 90 days, so a run of 91 days ago can still hold one: every run of that
# time is asked for, and every page of them. The filter is created=>=<day>, the day 91 days ago. The window is the
# created time, the order is the start time of the latest attempt: a run created before the window and started again
# inside it is not listed. That cannot happen while a run's log is kept for less than the window (90 days by default),
# because a run cannot be started again once its log is gone; a longer retention needs this window widened.
since="$(date -u -d '91 days ago' +%Y-%m-%d)"
# A publication and a recovery both write the record, and both are read: the list of each is asked for on its own, page
# by page, and the two are merged. A recovery is a run of recover.yml, and only one started by hand is read.
runs=""
newest=""; before=""
for workflow in publish.yml recover.yml; do
	case "$workflow" in publish.yml) what=publish ;; *) what=recovery ;; esac
	if part="$(gh api --paginate "repos/$REPO/actions/workflows/$workflow/runs?branch=main&per_page=100&created=>=$since" \
		--jq '.workflow_runs[] | [((.run_started_at // "-") | if . == "" then "(empty)" else . end), (.id | tostring), .path, .head_branch, .event, (.head_repository.full_name // ""), (.conclusion // "")] | @tsv' \
		2> "$work/listing-error")"; then
		:
	elif [ "$workflow" = recover.yml ] && case "$(cat "$work/listing-error")" in *"HTTP 404"*) true ;; *) false ;; esac; then
		# A 404 means there are no recovery runs only while the repository has no recovery workflow. Once it has one, a
		# 404 hides the recovery's record, and what the last recovery served cannot be established.
		workflows="$(gh api --paginate "repos/$REPO/actions/workflows" --jq '.workflows[].path')" \
			|| { echo "::error::cannot list the workflows of $REPO; what the last one served cannot be established" >&2; exit 1; }
		case $'\n'"$workflows"$'\n' in
			*$'\n'.github/workflows/recover.yml$'\n'*)
				echo "::error::cannot list the runs of the recovery; what the last one served cannot be established" >&2; exit 1 ;;
		esac
		part=""
	else
		echo "::error::cannot list the runs of the $what; what the last one served cannot be established" >&2
		exit 1
	fi
	runs="$runs$part"$'\n'
done
# The page is not read in the order it comes: the newest run is the first one to hold the record.
runs="$(printf '%s' "$runs" | sort -t$'\t' -k1,1r -k2,2nr)"
# A run the record is read from: a run of main of this repository, which is a publication by schedule or by hand, or a
# recovery by hand. wanted <branch> <repository> <path> <event>.
wanted() {
	[ "$1" = main ] && [ "$2" = "$REPO" ] && case "$3:$4" in
		.github/workflows/publish.yml:schedule | .github/workflows/publish.yml:workflow_dispatch) ;;
		.github/workflows/recover.yml:workflow_dispatch) ;;
		*) false ;;
	esac
}
# A wanted run needs its start time: the order is decided by it, and there is no other time to fall back on. A run with
# no start time ('-' in the list: null or missing) has not started, whatever it concluded: it cannot have replaced the
# bucket, so it is passed over. A start time that is present but is not a timestamp ('(empty)' when it is an empty string)
# refuses the read here, before any record is read: the run may have published, and only its removal or the window's end
# lets the reads go on.
while IFS=$'\t' read -r started id path branch event head conclusion; do
	[ -n "$id" ] || continue
	wanted "$branch" "$head" "$path" "$event" || continue
	[[ "$started" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] && continue
	case "$started" in -) continue ;; esac
	echo "::error::run $id has no usable time: '$started'; it may have published, and the archive cannot be read until it leaves the window: delete the run, or wait" >&2
	exit 1
done <<< "$runs"
# In a chain, a run started after the one recovered from refuses the recovery, with or without a record: a run that
# failed or was cancelled may have replaced the archive without leaving one. A run that was skipped never reached its
# upload, and the recovery's own run is not a publication. The list is newest first: the first run of the kind that is
# not newer ends the search.
later=""
if [ -n "$chain" ]; then
	while IFS=$'\t' read -r started id path branch event head conclusion; do
		[ -n "$id" ] || continue
		[ "$id" != "$self" ] || continue
		wanted "$branch" "$head" "$path" "$event" || continue
		if [ "$started" = - ]; then continue; fi
		case "$conclusion" in skipped | startup_failure) continue ;; esac
		if [[ "$started" > "$chain_at" ]] || { [ "$started" = "$chain_at" ] && [ "$id" -gt "$chain" ]; }; then
			later="$id"; later_path="$path"; later_conclusion="$conclusion"
		fi
		break
	done <<< "$runs"
	if [ -n "$later" ]; then
		# The way forward is named only where check-recovery-run.sh would accept that run: a publication that succeeded or
		# failed. A recovery cannot be recovered from, and a run that was cancelled or is still going cannot either.
		case "$later_path:$later_conclusion" in
			.github/workflows/recover.yml:*)
				advice="a recovery cannot be undone by another recovery; the way forward is an ordinary publication" ;;
			*:success | *:failure)
				advice="to undo run $later, recover from it instead" ;;
			*)
				advice="run $later ended with ${later_conclusion:-no conclusion yet} and cannot be recovered from; the way forward is an ordinary publication" ;;
		esac
		echo "::error::run $later published after run $chain; recovering $chain would undo it; $advice" >&2
		exit 1
	fi
fi
while IFS=$'\t' read -r started id path branch event head conclusion; do
	[ -n "$id" ] || continue
	wanted "$branch" "$head" "$path" "$event" || continue
	# A run that has not started published nothing. The recovery's own run is not a record of the archive's history: its
	# record from a first attempt must not refuse the attempt that reads it.
	[ "$started" != - ] || continue
	[ "${self:-}" != "$id" ] || continue
	[[ "$id" =~ ^[0-9]+$ ]] || { echo "::error::the list of runs names '$id', which is not a run id" >&2; exit 1; }
	count="$(gh api "repos/$REPO/actions/runs/$id/artifacts?per_page=100" \
		--jq "[.artifacts[] | select(.name == \"$NAME\" and .expired == false)] | length")" \
		|| { echo "::error::cannot list the artifacts of run $id" >&2; exit 1; }
	case "$count" in
		0) continue ;;
		1) ;;
		*) echo "::error::run $id answers '$count' artifacts named $NAME" >&2; exit 1 ;;
	esac
	gh run download "$id" --repo "$REPO" --name "$NAME" --dir "$work/found" \
		|| { echo "::error::cannot download $NAME of run $id" >&2; exit 1; }
	line="$(cat "$work/found/published-index")" || { echo "::error::$NAME of run $id holds no published-index" >&2; exit 1; }
	[[ "$line" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ [0-9a-f]{64}$ ]] \
		|| { echo "::error::the record of run $id is not '<time> <sha256>'" >&2; exit 1; }
	if [ -z "$chain" ]; then
		printf '%s\n' "$line" > "$out"
		echo "run $id (started $started) recorded the index it published: $line"
		exit 0
	fi
	[ -n "$newest" ] || newest="$id $line"
	if [ -z "$before" ] && { [[ "$started" < "$chain_at" ]] || { [ "$started" = "$chain_at" ] && [ "$id" -lt "$chain" ]; }; }; then
		before="$id $line"
	fi
	[ -z "$newest" ] || [ -z "$before" ] || break
done <<< "$runs"
if [ -z "$chain" ]; then
	echo none > "$out"
	echo "::notice::no run of the publish that was read has recorded the index it published; the served one has to be recent"
	exit 0
fi
{
	if [ -n "$newest" ]; then echo "newest $newest"; else echo "newest none"; fi
	if [ -n "$before" ]; then echo "before $before"; else echo "before none"; fi
} > "$out"
