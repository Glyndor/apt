#!/usr/bin/env bash
#
# A key that expires within thirty days is written in an issue; one that does not is not. The keys
# are made here, in a temporary keyring, and a stand-in for gh records the writes and every other call.
# A run that is not a scheduled or manual run of the default branch must stop before any gh call.
#
# Requires: bash, gpg.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$HERE/scripts/monitoring/key-expiry.sh"
WORK="$(mktemp -d)"
trap 'GNUPGHOME="$WORK/gpg" timeout 10 gpgconf --kill all 2>/dev/null || true; rm -rf "$WORK"' EXIT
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

mkdir -p "$WORK/bin" "$WORK/gpg"
chmod 700 "$WORK/gpg"
cat >"$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
filter=.
url=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	case "${args[i]}" in
	--jq) filter="${args[i + 1]}" ;;
	repos/*) url="${args[i]}" ;;
	esac
done
case "$1 $2" in
"api "*)
	case "$url" in
	*/comments*) [ -z "${COMMENTS:-}" ] || jq -r "$filter" "$COMMENTS" ;;
	*) [ -z "${ISSUES:-}" ] || jq "$filter" "$ISSUES" ;;
	esac
	;;
"issue create" | "issue comment" | "issue reopen")
	echo "$*" >>"$DONE"
	[ "$2" != create ] || echo https://github.com/o/r/issues/3
	;;
*) exit 1 ;;
esac
GH
chmod +x "$WORK/bin/gh"

key() { # <name> <expiry>
	GNUPGHOME="$WORK/gpg" gpg --batch --quiet --passphrase '' --quick-generate-key "$1@example.invalid" ed25519 sign "$2" 2>/dev/null
	GNUPGHOME="$WORK/gpg" gpg --armor --export "$1@example.invalid" >"$WORK/$1.asc"
}
go() { # <file> [issues file] [comments file]; the event and the ref are EV and RF (unset: schedule on main)
	: >"$WORK/done"
	: >"$WORK/calls"
	PATH="$WORK/bin:$PATH" DONE="$WORK/done" CALLS="$WORK/calls" ISSUES="${2:-}" COMMENTS="${3:-}" REPO=o/r \
		GITHUB_EVENT_NAME="${EV-schedule}" GITHUB_REF="${RF-refs/heads/main}" bash "$SCRIPT" "$1" >"$WORK/out" 2>&1 && rc=0 || rc=$?
}
written() { grep -c 'issue create' "$WORK/done" || true; }
calls() { grep -c . "$WORK/calls" || true; }

key never never
key far 90d
key near 10d
echo nonsense >"$WORK/bad.asc"

go "$WORK/never.asc"
check "a key with no expiry passes" "0 0" "$rc $(written)"
go "$WORK/far.asc"
check "a key ninety days out passes" "0 0" "$rc $(written)"
go "$WORK/near.asc"
check "a key ten days out is written down" "0 1" "$rc $(written)"
line="$(grep -o -- '- .*' "$WORK/out" | sed -n 1p)"
issue() { # <state> <body>
	jq -n --arg s "$1" --arg b "$2" '[{number:3,title:"A published signing key has expired or is about to",user:{login:"github-actions[bot]"},state:$s,body:$b}]'
}
issue open "text" >"$WORK/same.json"
jq -n --arg b "$line" '[{user:{login:"github-actions[bot]"},body:$b}]' >"$WORK/mine.json"
go "$WORK/near.asc" "$WORK/same.json" "$WORK/mine.json"
check "what the issue already says is not written again" "0" "$(grep -c . "$WORK/done" || true)"
issue closed older >"$WORK/closed.json"
go "$WORK/near.asc" "$WORK/closed.json"
check "a closed issue is reopened and commented, not doubled" "1 1 0" "$(grep -c 'issue reopen 3' "$WORK/done") $(grep -c 'issue comment 3' "$WORK/done") $(written)"
jq -n --arg b "$line" '[{user:{login:"outsider"},body:$b}]' >"$WORK/comments.json"
go "$WORK/near.asc" "$WORK/closed.json" "$WORK/comments.json"
check "the line said by someone else counts for nothing" "1" "$(grep -c 'issue comment 3' "$WORK/done" || true)"
issue open "$line" >"$WORK/edited.json"
jq -n --arg b "$line" '[{user:{login:"github-actions[bot]"},created_at:"a",updated_at:"b",body:$b}]' >"$WORK/reworked.json"
go "$WORK/near.asc" "$WORK/edited.json" "$WORK/reworked.json"
check "neither the body nor an edited comment counts" "1" "$(grep -c 'issue comment 3' "$WORK/done" || true)"
go "$WORK/bad.asc"
check "a file with no key is an error and not a pass" "0" "$([ "$rc" != 0 ] && echo 0 || echo 1)"

# The guard: only a scheduled or a manual run of the default branch reads and writes. Each check states
# the exit, the issues written, the gh calls made, and whether the reason was printed.
go "$WORK/near.asc"
check "a scheduled run on main writes the expiring key, and calls gh" "0 1 yes" "$rc $(written) $([ "$(calls)" -gt 0 ] && echo yes || echo no)"
EV=workflow_dispatch go "$WORK/near.asc"
check "a manual run on main writes the expiring key, and calls gh" "0 1 yes" "$rc $(written) $([ "$(calls)" -gt 0 ] && echo yes || echo no)"
EV=schedule RF=refs/heads/feature go "$WORK/near.asc"
check "a scheduled run on another branch writes nothing and does not call gh" "0 0 0 1" "$rc $(written) $(calls) $(grep -c 'is not the default branch' "$WORK/out")"
EV=workflow_dispatch RF=refs/heads/feature go "$WORK/near.asc"
check "a manual run on another branch writes nothing and does not call gh" "0 0 0 1" "$rc $(written) $(calls) $(grep -c 'is not the default branch' "$WORK/out")"
EV=pull_request go "$WORK/near.asc"
check "a pull_request run on main writes nothing and does not call gh" "0 0 0 1" "$rc $(written) $(calls) $(grep -c 'does not write' "$WORK/out")"
EV=push go "$WORK/near.asc"
check "a push run on main writes nothing and does not call gh" "0 0 0 1" "$rc $(written) $(calls) $(grep -c 'does not write' "$WORK/out")"
EV='' go "$WORK/near.asc"
check "an empty event writes nothing and does not call gh" "0 0 0 1" "$rc $(written) $(calls) $(grep -c 'does not write' "$WORK/out")"
RF='' go "$WORK/near.asc"
check "an empty ref writes nothing and does not call gh" "0 0 0 1" "$rc $(written) $(calls) $(grep -c 'is not the default branch' "$WORK/out")"

GNUPGHOME="$WORK/gpg" gpg --batch --yes --pinentry-mode loopback --passphrase '' --armor --export-secret-keys never@example.invalid >"$WORK/secret.asc" 2>/dev/null
go "$WORK/secret.asc"
check "a secret key file is refused, not read" "1 1" "$rc $(grep -c 'holds no public key' "$WORK/out")"
REPO=o/r GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main bash "$SCRIPT" >/dev/null 2>&1 && rc=0 || rc=$?
check "a run with no key file is an error and not a pass" "1" "$rc"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
