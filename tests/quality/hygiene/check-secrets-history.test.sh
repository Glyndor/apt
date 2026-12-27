#!/usr/bin/env bash
#
# Tests for scripts/quality/hygiene/check-secrets.sh over the history of a range: every
# commit of the range, not only the net diff; a private key whose header is indented,
# quoted or assigned in YAML; and a range git cannot list. The credential-shaped strings
# are assembled at run time, so this file does not trip the check it tests, and no value
# is ever printed by the script.
set -u

HERE="$(cd "$(dirname "$0")/../../.." && pwd)"
SCRIPT="$HERE/scripts/quality/hygiene/check-secrets.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

check() { # <desc> <want> <got>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}

rep() { printf '%*s' "$2" '' | tr ' ' "$1"; } # <char> <count>

repo="$WORK/repo"
git init -q "$repo"
gitc() { git -C "$repo" -c user.name=t -c user.email=t@x -c commit.gpgSign=false "$@"; }
echo base > "$repo/README"; gitc add -A; gitc commit -q -m base
base="$(git -C "$repo" rev-parse HEAD)"
trunk="$(git -C "$repo" symbolic-ref --short HEAD)"

# fresh: the trunk again, at the base, with no branch of a case left checked out.
fresh() {
	git -C "$repo" checkout -q -f "$trunk"
	git -C "$repo" reset -q --hard "$base"
}

token="gh$(printf 'p')_$(rep a 36)"
body="$(rep M 64)"
H="-----BEGIN $(printf 'RSA')$(printf ' PRIVATE KEY')-----"

# scanfile <content>: the file alone, as one commit on the base, then scanned.
scanfile() {
	fresh
	printf '%s' "$1" > "$repo/probe.yml"; gitc add -A; gitc commit -q -m probe
	(cd "$repo" && "$SCRIPT" "$base" HEAD 2>&1)
}

out="$(scanfile "$(printf 'key: |\n  %s\n  %s\n  %s\n' "$H" "$body" "$body")")"; rc=$?
check "an indented private key in YAML fails" 1 "$rc"
check "...and is named as a private key block" 1 "$(printf '%s' "$out" | grep -c 'private key block')"
check "...without printing the body" 0 "$(printf '%s' "$out" | grep -cF "$body")"

out="$(scanfile "$(printf 'KEY = "%s\n%s\n%s"\n' "$H" "$body" "$body")")"; rc=$?
check "a private key in quotes over several lines fails" 1 "$rc"
check "...and is named as a private key block" 1 "$(printf '%s' "$out" | grep -c 'private key block')"

out="$(scanfile "$(printf 'secrets:\n  - name: k\n    value: %s\n      %s\n' "$H" "$body")")"; rc=$?
check "a private key assigned in YAML, with its body below, fails" 1 "$rc"
check "...and is named as a private key block" 1 "$(printf '%s' "$out" | grep -c 'private key block')"

# A token that one commit adds and the next takes out is still in the history.
fresh
printf 't=%s\n' "$token" > "$repo/h.txt"; gitc add -A; gitc commit -q -m "add"
printf 'clean\n' > "$repo/h.txt"; gitc add -A; gitc commit -q -m "remove"
out="$(cd "$repo" && "$SCRIPT" "$base" HEAD 2>&1)"; rc=$?
check "a credential added by one commit and removed by the next fails" 1 "$rc"
check "...and is named" 1 "$(printf '%s' "$out" | grep -c 'GitHub token')"
check "...without printing it" 0 "$(printf '%s' "$out" | grep -cF "$token")"

# A merge whose branch adds a token in one commit and removes it in the next: the net diff
# of the merge is clean, and the commits of the branch are where the token is.
fresh
git -C "$repo" checkout -q -b side "$base"
printf 't=%s\n' "$token" > "$repo/side.txt"; gitc add -A; gitc commit -q -m "side adds it"
printf 'clean\n' > "$repo/side.txt"; gitc add -A; gitc commit -q -m "side removes it"
git -C "$repo" checkout -q -f "$trunk"
printf 'plain\n' > "$repo/main.txt"; gitc add -A; gitc commit -q -m "main"
gitc merge -q --no-ff -m "merge side" side
out="$(cd "$repo" && "$SCRIPT" "$base" HEAD 2>&1)"; rc=$?
check "a merge that brings in a removed credential fails" 1 "$rc"
check "...and is named" 1 "$(printf '%s' "$out" | grep -c 'GitHub token')"
check "...without printing it" 0 "$(printf '%s' "$out" | grep -cF "$token")"
git -C "$repo" branch -q -D side

# A root commit with no parent that adds a token, a second commit that removes it, merged.
fresh
git -C "$repo" checkout -q --orphan rootside
git -C "$repo" rm -q -rf . 2>/dev/null
printf 't=%s\n' "$token" > "$repo/orphan.txt"; gitc add -A; gitc commit -q -m "root with a token"
printf 'clean\n' > "$repo/orphan.txt"; gitc add -A; gitc commit -q -m "removes it"
git -C "$repo" checkout -q -f "$trunk"
gitc merge -q --allow-unrelated-histories --no-ff -m "merge the root branch" rootside
out="$(cd "$repo" && "$SCRIPT" "$base" HEAD 2>&1)"; rc=$?
check "a root commit that adds a credential, merged, fails" 1 "$rc"
check "...and is named" 1 "$(printf '%s' "$out" | grep -c 'GitHub token')"
check "...without printing it" 0 "$(printf '%s' "$out" | grep -cF "$token")"
git -C "$repo" branch -q -D rootside

# A range that git cannot list: rev-list fails and the scan must refuse, not report that
# nothing was added. The shim fails only rev-list; every other git call is the real one.
fresh
printf 'plain\n' > "$repo/plain.txt"; gitc add -A; gitc commit -q -m "plain"
REAL_GIT="$(command -v git)"
mkdir -p "$WORK/unlistable"
cat > "$WORK/unlistable/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
	if [ "\$a" = rev-list ]; then echo "fatal: simulated failure to list" >&2; exit 1; fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$WORK/unlistable/git"
out="$(cd "$repo" && PATH="$WORK/unlistable:$PATH" "$SCRIPT" "$base" HEAD 2>&1)"; rc=$?
check "a range that cannot be listed fails" 1 "$rc"
check "...and says it could not be listed" 1 "$(printf '%s' "$out" | grep -c 'could not list')"
check "...and does not report a clean scan" 0 "$(printf '%s' "$out" | grep -c 'no credential-shaped lines added')"

fresh
echo
echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
