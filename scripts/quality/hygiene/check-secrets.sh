#!/usr/bin/env bash
#
# Refuse a pull request that adds something shaped like a credential.
#
# Looks only at the lines <base>..<head> adds, so an old file is never a reason to
# fail. It reports file and line and the name of the pattern, never the value: a
# CI log of a public repository is public too.
#
# What it reads. Every commit of the range, against each of its parents (a root commit
# against the empty tree), and the net diff from the merge base to <head>, so a credential
# added by one commit and removed by the next is still found. The message of each commit is
# read too. A range that git cannot list, or a diff it cannot take, stops the scan: reading
# nothing must never read as finding nothing.
#
# What it knows: private key blocks, whether the header is a whole PEM file, indented,
# quoted or assigned in YAML or code, and whether its body follows on the next added line
# (code that only writes or checks the header line is not one); the token formats of AWS,
# GitHub, GitLab, Slack, npm, Google and OpenAI; JWTs; and an assignment of a long value to
# a name that says secret, token, password or key. The last one is what catches a
# credential with a format of its own, such as a signing key in base64. A line whose
# text carries the word secret-scan:allow is skipped, for a value that is public on
# purpose; say why next to it. A file cannot carry a comment, so a repository that
# keeps throwaway test keys lists the paths in .secret-scan-allow at its root, one
# literal path per line, each with a comment saying why. A line names one file, or a
# directory when it ends in `/`, and then every file under it; it is compared with the
# path of a changed file alone, never with a line of it, and by string equality or
# prefix, not by pattern. There are no wildcards and no expressions, because whether
# an expression matches every path but one cannot be decided by reading it. A line
# with a wildcard or an expression character (`* ? [ ^ $ | ( \`), one that starts with
# `/` or `./`, and one that holds `..` fail the scan, naming the line. The list is read
# from <base>, the commit the change merges into, never from <head>: a change
# that listed its own paths would switch the scan off for them, so an entry takes
# effect from the pull request after the one that adds it.
#
# Where the lines come from. The paths are the ones git lists for each diff, and the
# lines of each are read from a diff of that one path, so what a file contains can
# never name another file: a line of added text that looks like a diff header is
# only text. A path with a control character in it is refused, because no record
# of it could be told from two. The diffs ignore what the tree under review says
# about how to show a file (`.gitattributes`, a textconv or an external diff), and
# they ask git for text with --text. A binary file is therefore read like any other:
# the bytes it adds are split into lines and checked against the same patterns, so a
# credential inside one is found, and an image that holds none passes. Git never prints
# "Binary files differ" under --text, so there is no separate refusal for a binary. What
# it can still print is nothing at all for a file whose content changed (an empty file
# is the one honest case, and passes: it has no line to read); that fails the scan,
# since a file git shows no change for is a file nobody read.
# A file whose content the base already holds, as a move or a copy leaves it, adds
# nothing to the history and is not read again.
#
# This is a filter for the mistake, not a vault: GitHub's push protection and
# secret scanning remain the other half.
#
# Usage: check-secrets.sh <base> <head>

set -euo pipefail
export LC_ALL=C

base="${1:?base}"; head="${2:?head}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# The separator of a record: "path SEP line SEP text". A control character cannot be in a
# path (refused below) and a line of text does not carry one in practice.
SEP=$'\037'

git_diff() { # <git diff arguments>
	git --literal-pathspecs diff --no-color --no-renames --text --no-textconv --no-ext-diff "$@"
}

# Every grep that filters accepts "no line" (status 1) and nothing else: a grep that failed
# for any other reason must stop the scan, not read as a scan that found nothing.
matching() { # <grep options and arguments>: the matching lines on stdout, in any case
	local rc=0
	grep -a "$@" || rc=$?
	[ "$rc" -le 1 ] || exit 2
}

# Paths the repository declares as holding throwaway keys on purpose, read from
# the base commit, one literal path per line. A missing file is an empty list; a file
# that cannot be read, or a line that is not a literal path, is a failure: a pattern
# cannot be judged by reading it (`^[^z]` and `.*[^a]$` match everything but one
# name), so none is accepted. A line is a path relative to the root of the repository
# and holds no wildcard and no expression character, does not start with `/` or `./`
# and has no `..` in it.
allow_paths=()
if git cat-file -e "$base:.secret-scan-allow" 2>/dev/null; then
	allow="$(git show "$base:.secret-scan-allow")" \
		|| { echo "::error::could not read .secret-scan-allow at $base" >&2; exit 1; }
	while IFS= read -r numbered; do
		n="${numbered%%:*}"; entry="${numbered#*:}"
		case "$entry" in
			*'*'* | *'?'* | *'['* | *'^'* | *'$'* | *'|'* | *'('* | *\\*)
				echo "::error::.secret-scan-allow line $n: holds a wildcard or an expression character; a line is a literal path: $entry" >&2
				exit 1
				;;
			/* | ./*)
				echo "::error::.secret-scan-allow line $n: starts with / or ./; a path is relative to the root of the repository: $entry" >&2
				exit 1
				;;
			*..*)
				echo "::error::.secret-scan-allow line $n: holds ..; a path stays under the root of the repository: $entry" >&2
				exit 1
				;;
		esac
		allow_paths+=("$entry")
	done < <(printf '%s\n' "$allow" | grep -nvE '^[[:space:]]*(#|$)' || true)
fi

# An entry excuses the file it names, or, when it ends in `/`, every file under that
# directory. The comparison is of strings: equality or a prefix, never a pattern.
path_allowed() { # <path>
	local entry
	for entry in ${allow_paths[@]+"${allow_paths[@]}"}; do
		if [ "$1" = "$entry" ]; then return 0; fi
		case "$entry" in
			*/) if [ "${1#"$entry"}" != "$1" ]; then return 0; fi ;;
		esac
	done
	return 1
}

# The range is listed first and on its own: inside a process substitution the status of
# git rev-list is dropped, and the scan would say nothing was added over a range it never
# read. A range that cannot be listed is an error, never an empty range.
commits="$(git rev-list "$base..$head")" \
	|| { echo "::error::could not diff $base...$head: could not list its commits, so nothing was scanned" >&2; exit 1; }
merge_base="$(git merge-base "$base" "$head")" \
	|| { echo "::error::could not diff $base...$head: no merge base, so nothing was scanned" >&2; exit 1; }
empty_tree="$(git hash-object -t tree /dev/null)"

# The contents the base already holds. A file whose content is among them adds nothing
# to the history: a move or a copy shows up as an added file, and its every line would
# be read as new.
git ls-tree -r "$base" > "$work/tree" \
	|| { echo "::error::could not list the files of $base" >&2; exit 1; }
cut -f1 "$work/tree" | awk '{ print $3 }' | sort -u > "$work/base-blobs"

# The records: "path SEP line SEP text" for each added line of a diff, and one per line of
# each commit message. "added" holds the ones that are scanned; "allrecs" holds every record,
# marked lines included, for what has to read a line together with the one after it.
: > "$work/added"
: > "$work/allrecs"

# What <to> adds over <from>, both commits (or trees). The changed files come from git's own
# list, and each one is diffed on its own: a path read out of the patch would be read out of
# its text too. A diff that cannot be taken stops the scan.
scan_pair() { # <from> <to>
	local from="$1" to="$2" meta path old_blob new_blob hunks size
	git_diff --raw -z --no-abbrev --diff-filter=ACMRT "$from" "$to" > "$work/raw" \
		|| { echo "::error::could not diff $from...$to" >&2; exit 1; }
	while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
		read -r _ _ old_blob new_blob _ <<< "${meta#:}"
		case "$path" in
			*[[:cntrl:]]*)
				echo "::error::a changed file has a control character in its name ($(printf '%q' "$path")); the lines it adds cannot be told from the lines of another file" >&2
				exit 1
				;;
		esac
		if path_allowed "$path"; then continue; fi
		if grep -qxF -- "$new_blob" "$work/base-blobs"; then continue; fi
		git_diff -U0 "$from" "$to" -- "$path" > "$work/file.diff" \
			|| { echo "::error::could not diff $path" >&2; exit 1; }
		hunks="$(grep -ac '^@@ ' "$work/file.diff" || true)"
		if [ "$hunks" -eq 0 ] && [ "$old_blob" != "$new_blob" ]; then
			size="$(git cat-file -s "$new_blob")" \
				|| { echo "::error::could not read the size of $path" >&2; exit 1; }
			[ "$size" -eq 0 ] \
				|| { echo "::error::git shows no change for $path although its content changed, so the lines it adds were not scanned" >&2; exit 1; }
		fi
		# A line counts only inside a hunk. The path reaches awk from the environment.
		P="$path" S="$SEP" ALL="$work/allrecs" ADD="$work/added" awk '
			BEGIN { file = ENVIRON["P"]; sep = ENVIRON["S"]; all = ENVIRON["ALL"]; add = ENVIRON["ADD"] }
			/^@@/ { split($3, a, ","); line = substr(a[1], 2) + 0; inhunk = 1; next }
			inhunk && /^\+/ {
				text = substr($0, 2)
				record = file sep line sep text
				print record >> all
				if (index(text, "secret-scan:allow") == 0) print record >> add
				line++
			}
		' "$work/file.diff"
	done < "$work/raw"
}

# The net diff is what lands.
scan_pair "$merge_base" "$head"

# Each commit against each of its parents (the root against the empty tree), and its message:
# a token pasted into a message is a token published. The parents are the ones of the commit
# and nothing else: `%P` is empty for a root commit, which is then read against the empty tree.
while IFS= read -r sha; do
	[ -n "$sha" ] || continue
	parents="$(git show -s --format=%P "$sha")" \
		|| { echo "::error::could not read the parents of $sha, so nothing was scanned" >&2; exit 1; }
	[ -n "$parents" ] || parents="$empty_tree"
	for parent in $parents; do scan_pair "$parent" "$sha"; done
	message="$(git show -s --format='%B' "$sha")" \
		|| { echo "::error::could not read the message of $sha, so nothing was scanned" >&2; exit 1; }
	printf '%s\n' "$message" | tr -d '\000' \
		| FILE="commit-${sha:0:12}" S="$SEP" ALL="$work/allrecs" ADD="$work/added" awk '
			{
				record = ENVIRON["FILE"] ENVIRON["S"] NR ENVIRON["S"] $0
				print record >> ENVIRON["ALL"]
				print record >> ENVIRON["ADD"]
			}'
done <<< "$commits"

dedupe() { # <file>: the first copy of each line, in order
	awk '!seen[$0]++' "$1" > "$1.u" && mv "$1.u" "$1"
}
dedupe "$work/added"
dedupe "$work/allrecs"

[ -s "$work/allrecs" ] || { echo "no credential-shaped lines added"; exit 0; }

# The "path:line" of every line whose number arrives on stdin.
cut -d"$SEP" -f1,2 "$work/added" > "$work/locs"
cut -d"$SEP" -f3- "$work/added" > "$work/texts"
locate() {
	awk -F"$SEP" 'NR == FNR { want[$1]; next } FNR in want { print $1 ":" $2 }' - "$work/locs"
}

# The patterns read the text of a line alone. Line N of texts is line N of locs.
patterns=(
	'private key block|^[[:space:]]*(-[[:space:]]+)?([A-Za-z0-9_."'"'"'-]+[[:space:]]*[:=][[:space:]]*)?([|>][+-]?[[:space:]]*)?("""|'"'"''"'"''"'"'|["'"'"'`])?-----BEGIN ((RSA|EC|OPENSSH|DSA|PGP|ENCRYPTED) )?PRIVATE KEY( BLOCK)?-----[[:space:]]*$'
	'private key inside a string|-----BEGIN ((RSA|EC|OPENSSH|DSA|PGP|ENCRYPTED) )?PRIVATE KEY( BLOCK)?-----(\\n|[[:space:]])*[A-Za-z0-9+/]{20,}'
	'AWS access key|(AKIA|ASIA)[0-9A-Z]{16}'
	'GitHub token|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{50,}'
	'GitLab token|glpat-[A-Za-z0-9_-]{20}'
	'Slack token|xox[baprs]-[A-Za-z0-9-]{10,}'
	'npm token|npm_[A-Za-z0-9]{36}'
	'Google API key|AIza[0-9A-Za-z_-]{35}'
	'API key|sk-[A-Za-z0-9]{32,}'
	'JWT|eyJ[A-Za-z0-9_-]{15,}\.eyJ[A-Za-z0-9_-]{10,}'
)

bad=0
report() { # <name> <path:line per matching line>
	printf '%s\n' "$2" | sed "s|\$| $1|; s|^|::error::|"
	bad=1
}

for entry in "${patterns[@]}"; do
	name="${entry%%|*}"; re="${entry#*|}"
	hits="$(matching -anE -- "$re" "$work/texts" | cut -d: -f1 | locate)"
	[ -z "$hits" ] || report "$name" "$hits"
done

# A header with the body of the key on the next added line, however each is quoted or
# indented: a key put into a string over several lines has no header that ends its line
# and no body on the header's line. The next line is looked up by path and number, as
# fields, so a path cannot stand for another.
prefix="^[^${SEP}]*${SEP}[0-9]+${SEP}"
header_re='-----BEGIN ((RSA|EC|OPENSSH|DSA|PGP|ENCRYPTED) )?PRIVATE KEY( BLOCK)?-----'
body_re='^[[:space:]]*["'"'"'`]?[A-Za-z0-9+/]{32,}={0,2}[[:space:]]*(\\n)?["'"'"'`]?,?[[:space:]]*\\?$'
spread=""
# The candidates are captured first: a substitution inside a here-string would hide the status
# of `matching` from set -e, and a grep that failed would read as a scan with nothing to look at.
candidates="$(matching -E -- "$prefix.*($header_re)" "$work/allrecs")" || exit 2
while IFS="$SEP" read -r path n _; do
	[ -n "$path" ] || continue
	# Every record of that path and number, not the first: the same pair turns up once per
	# commit that touches the line, and the body can be in any of them.
	recs="$(P="$path" N="$((n + 1))" awk -F"$SEP" '$1 == ENVIRON["P"] && $2 == ENVIRON["N"] { print }' "$work/allrecs")" || exit 1
	while IFS= read -r rec; do
		[ -n "$rec" ] || continue
		next="${rec#*"$SEP"}"; next="${next#*"$SEP"}"
		if grep -aqE -- "$body_re" <<<"$next"; then
			spread="${spread:+$spread$'\n'}${path}:${n}"
			break
		fi
	done <<< "$recs"
done <<< "$candidates"
[ -z "$spread" ] || report "private key spread over lines" "$spread"

# A credential with a format of its own is caught by the name it is assigned to. What
# excuses a match is read from the part it concerns: the words of a sample value
# (example, placeholder, fake...) in the value alone, as whole words, and the suffix of
# a name that points at something else (a path, a file, a variable) in the name alone.
# A comment that says "example" or a name that does, next to a real key, excuses nothing.
generic='(token|secret|passw(or)?d|api[_-]?key|private[_-]?key|signing[_-]?key|access[_-]?key|ed25519[_-]?key|ml[_-]?dsa[_-]?(44|65|87)?[_-]?key|credential)[a-z0-9_]*["'"'"']?[ \t]*[:=][ \t]*["'"'"']?[a-z0-9+/_=-]{32,}'
hits="$(matching -anoiE -- "$generic" "$work/texts" | awk -v sq="'" '
	{
		n = substr($0, 1, index($0, ":") - 1)
		assign = substr($0, index($0, ":") + 1)
		i = match(assign, /[:=]/)
		name = tolower(substr(assign, 1, i))
		value = tolower(substr(assign, i + 1))
		sub(/^[ \t]*/, "", value)
		if (substr(value, 1, 1) == "\"" || substr(value, 1, 1) == sq) value = substr(value, 2)
		if (name ~ /_(file|path|dir|url|name|env|var)[a-z0-9_]*[^a-z0-9_]*$/) next
		if (value ~ /(^|[^a-z0-9])(example|placeholder|dummy|fake|fixture|changeme|redacted|your)([^a-z0-9]|$)/) next
		print n
	}' | sort -un | locate)"
[ -z "$hits" ] || report "long value assigned to a secret-like name" "$hits"

if [ "$bad" -ne 0 ]; then
	echo "Remove the value and rotate it if it was ever real; add secret-scan:allow only for a value that is public on purpose." >&2
	exit 1
fi
echo "no credential-shaped lines added"
