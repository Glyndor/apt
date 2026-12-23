#!/usr/bin/env bash
#
# Write an issue when a committed public key expires within WARN_DAYS. Only public keys are read.
#
# Usage: key-expiry.sh <public-key file>...
# Environment: GH_TOKEN and REPO; WARN_DAYS (30) and NOW (epoch seconds).
set -euo pipefail
export LC_ALL=C

# The write is for a scheduled run or one started by hand, and only on the default branch. Anything
# else stops here, before any key is read and before gh is called.
event="${GITHUB_EVENT_NAME:-}"
ref="${GITHUB_REF:-}"
if [ "$event" != schedule ] && [ "$event" != workflow_dispatch ]; then echo "key-expiry: event '${event:-none}' does not write, so nothing is read"; exit 0; fi
if [ "$ref" != refs/heads/main ]; then echo "key-expiry: ref '${ref:-none}' is not the default branch, so nothing is read"; exit 0; fi
: "${REPO:?REPO is required}"
[ "$#" -gt 0 ] || { echo "::error::no key file was named" >&2; exit 1; }
WARN_DAYS="${WARN_DAYS:-30}"
NOW="${NOW:-$(date -u +%s)}"
TITLE="A published signing key has expired or is about to"
home="$(mktemp -d)"
trap 'rm -rf "$home"' EXIT

near=()
for file in "$@"; do
	listing="$(GNUPGHOME="$home" gpg --batch --with-colons --show-keys "$file")"
	grep -q '^pub:' <<<"$listing" || { echo "::error::$file holds no public key" >&2; exit 1; }
	# Field 2 is the validity, 5 the key id, 7 the expiry in epoch seconds (empty: never).
	while IFS=: read -r kind validity _ _ id _ expires _; do
		case "$kind" in pub | sub) ;; *) continue ;; esac
		if [ "$validity" = r ] || [ -z "$expires" ]; then continue; fi
		[ $((expires - NOW)) -le $((WARN_DAYS * 86400)) ] || continue
		near+=("- $file: key $id expires on $(date -u -d "@$expires" +%F)")
	done <<<"$listing"
done

if [ "${#near[@]}" = 0 ]; then
	echo "key-expiry: no key expires within $WARN_DAYS days"
	exit 0
fi
printf '%s\n' "${near[@]}"
# One issue, open or closed; it is written to again only when there is something the bot did not say.
BOT="github-actions[bot]"
issues="$(gh api --paginate "repos/$REPO/issues?state=all&creator=github-actions%5Bbot%5D&per_page=100" \
	--jq '.[] | select(.pull_request == null)' | jq -cs .)"
issue="$(jq -c --arg t "$TITLE" --arg b "$BOT" '[.[] | select(.title == $t and .user.login == $b)] | max_by(.number) // empty' <<<"$issues")"
body="$(printf '%s\n' "${near[@]}")"
if [ -z "$issue" ]; then
	url="$(gh issue create -R "$REPO" --title "$TITLE" --label type:bug --label prio:P1 --body "$body")"
	gh issue comment "$url" -R "$REPO" --body "$body" >/dev/null
	exit 0
fi
number="$(jq -r .number <<<"$issue")"
# Anyone with write access can edit a body or a comment: only an unedited comment of the bot counts.
written="$(gh api --paginate "repos/$REPO/issues/$number/comments?per_page=100" \
	--jq ".[] | select(.user.login == \"$BOT\" and .updated_at == .created_at) | .body")"
for line in "${near[@]}"; do
	grep -qF -- "$line" <<<"$written" && continue
	[ "$(jq -r .state <<<"$issue")" = open ] || gh issue reopen "$number" -R "$REPO" >/dev/null
	gh issue comment "$number" -R "$REPO" --body "$body" >/dev/null
	break
done
