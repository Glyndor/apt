#!/usr/bin/env bash
#
# Verify that the archive being served matches the archive that was signed.
#
# The publish pipeline verifies every product .deb before admitting it, and then
# uploads the result without ever asking whether what it published is actually
# reachable. It is not: a publish has finished green with the signed InRelease
# declaring an index file that returned 404 (see issue #47), and the archive
# stayed that way until the next scheduled run. This script closes that gap by
# reading the live archive back and comparing it against its own signature.
#
# The signed index is the source of truth for what must exist. Every file it
# declares is fetched from the live URL and checked for exact size and SHA256.
# Nothing here is derived from a list written by hand, so an index file that
# reprepro starts or stops emitting is picked up with no change to this script.
#
# The whole signed chain is walked, not just its first link:
#
#   InRelease (signed by the archive key)
#     -> main/binary-<arch>/Packages   (size + SHA256 declared in InRelease)
#       -> pool/**/*.deb               (size + SHA256 declared in Packages)
#
# Stopping at the indices would read as a stronger guarantee than it is. A
# missing uncompressed Packages breaks only clients that do not prefer the .gz;
# a missing .deb breaks apt install for everyone.
#
# Fails closed: an unverifiable signature, a malformed index, an unreachable
# file or any size/hash mismatch is a non-zero exit, so the publish goes red
# rather than reporting success over a broken archive.
#
# Retries before failing, because the Cloudflare purge that precedes this check
# is asynchronous: a gate that goes red on a condition which clears itself
# seconds later is a gate that gets ignored. Mismatches are re-read on a bounded
# schedule and only one that never converges fails the run.
#
# That is the ONLY thing the retry buys, and the schedule (6 x 10 s by default)
# is not measured: nobody has timed how long an edge purge takes to propagate.
# It was originally also justified by a write-then-read visibility lag in R2,
# which turned out not to exist: #47's object was deleted by the publish racing
# itself, not briefly invisible (#53). Retrying a deleted object only fails
# slower. If the retry ever needs re-tuning, measure the purge; do not reason
# from the lag.
#
# Trust rests on the archive public key, never on the transport: an http:// base
# URL is accepted (the test suite serves one locally) because TLS is not what
# makes the answer trustworthy here; the signature is.
#
# Requires: curl, gpg, sha256sum.
#
# Usage:
#   verify-published.sh <base-url> [<pubkey-asc>] [<attempts>] [<delay-seconds>]
#                       [<budget-seconds>] [<expected-inrelease-sha256>]
#
# Publish passes the local InRelease digest to bind this read-back to the build
# just uploaded. Without it, health checks can still verify a consistent signed
# archive independently of a local build. A valid older signature alone is not
# evidence that the latest publish reached the edge.
#
# budget-seconds bounds the WHOLE run, and it exists because attempts and delay
# cannot. A peer that accepts a connection and then never answers burns
# --max-time per attempt, and curl's own --retry multiplies that again, so the
# script could spend far longer than the job that calls it is allowed to live.
# The job would then be cancelled and the operator would read "cancelled after
# 15 minutes" instead of which file is not being served as signed. Measured
# 2026-09-08 against a socket that accepts and never responds: four attempts and
# 18.0s at --max-time 3, which is 1800s at the 300 this used to carry, against a
# 900s job.
#
# The budget bounds every wait and every transfer, not only the loops around
# them. It used to be read between rounds, which left two holes: a delay longer
# than the budget was slept in full, so a run given a 3600s delay and a 10s
# budget waited an hour before it looked at the budget again; and the transfer
# limits were fixed at 30s and 60s, so one download could spend more than the
# whole budget before the budget was even consulted. Both are now sized against
# what is left of it, and the budget is read before every download.

set -euo pipefail

BASE_URL="${1:?usage: verify-published.sh <base-url> [<pubkey-asc>] [<attempts>] [<delay-seconds>]}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PUBKEY_ASC="${2:-$HERE/keyring/glyndor-apt-key.asc}"
ATTEMPTS="${3:-6}"
DELAY="${4:-10}"
# The default is generous because the suite passes its own, and because a run
# with no budget argument is a local one where the wall is a person's patience.
# publish.yml and health-check.yml pass theirs from beside their own
# timeout-minutes, so the two numbers are read together rather than drifting.
BUDGET="${5:-600}"
EXPECTED_INRELEASE_SHA256="${6-}"
STARTED_AT="$(date -u +%s)"

# Strip a trailing slash so the URLs built below never contain a double one;
# some edges treat "//dists" as a distinct, uncached path.
BASE_URL="${BASE_URL%/}"
DIST_PATH="dists/stable"

# An index file is metadata, not a package. The cap is far above any plausible
# Packages file and exists so a wrong or hostile object cannot fill the runner's
# disk before the size comparison below ever gets to reject it.
MAX_INDEX_BYTES=$((64 * 1024 * 1024))
# A bound on how many files the index may declare, for the same reason: the
# signed body is authentic, but authenticity is not a size limit.
# Overridable from the environment so the suite can exercise the cap on a
# small archive; production never sets it and gets the default.
MAX_ENTRIES="${VERIFY_PUBLISHED_MAX_ENTRIES:-200}"
# A package is a real binary, so it gets its own, larger per-object cap, kept
# in step with the per-.deb cap publish.yml enforces on the way in.
MAX_POOL_OBJECT_BYTES=$((300 * 1024 * 1024))

# The detached signature over the bootstrap keyring package. An armoured Ed25519
# signature is a few hundred bytes; this is the same generous-but-finite shape
# as the caps above.
MAX_BOOTSTRAP_SIG_BYTES=$((64 * 1024))
# And a budget for the whole pool. The archive is latest-only, so this grows
# with the number of products rather than with time; blowing through it means
# the check needs redesigning, which should be an error and not a slow publish.
MAX_POOL_BYTES="${VERIFY_PUBLISHED_MAX_POOL_BYTES:-$((2 * 1024 * 1024 * 1024))}"

case "$ATTEMPTS" in '' | *[!0-9]*) echo "::error::attempts must be a positive integer, got '$ATTEMPTS'" >&2; exit 1 ;; esac
case "$DELAY" in '' | *[!0-9]*) echo "::error::delay must be a non-negative integer, got '$DELAY'" >&2; exit 1 ;; esac
[ "$ATTEMPTS" -ge 1 ] || { echo "::error::attempts must be at least 1" >&2; exit 1; }
case "$BUDGET" in '' | *[!0-9]*) echo "::error::budget must be a positive integer, got '$BUDGET'" >&2; exit 1 ;; esac
[ "$BUDGET" -ge 1 ] || { echo "::error::budget must be at least 1 second" >&2; exit 1; }
if [ "$#" -ge 6 ] && ! [[ "$EXPECTED_INRELEASE_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
	echo "::error::expected InRelease SHA256 must be 64 lowercase hex characters" >&2
	exit 1
fi

# Seconds spent so far. Used to decide whether another attempt can finish
# inside the budget rather than to abort one already running: a fetch that is
# under way is bounded by its own deadline, and killing it would lose the
# diagnosis this script exists to print.
elapsed() { echo $(( $(date -u +%s) - STARTED_AT )); }

# What is left of the budget. Read before every download rather than once at
# the start: a run that spends its budget on the first transfer must not start
# the next one with the deadline it would have had at the beginning.
remaining() { echo $(( BUDGET - $(elapsed) )); }

# retry_wait
# The seconds to wait before the next attempt: the configured delay, shortened
# to what is left of the budget. A delay longer than the remaining budget used
# to be slept in full, which is how a 3600s delay kept a 10s-budget run waiting
# an hour before it looked at the budget again.
#
# Prints nothing and returns non-zero when the budget is already spent, and
# that is how the caller tells "no time left" from "no delay asked for": a
# delay of zero is a delay, and it is printed as the number zero.
retry_wait() { local _left; _left="$(remaining)"; [ "$_left" -gt 0 ] || return 1; echo $(( DELAY < _left ? DELAY : _left )); }
[ -f "$PUBKEY_ASC" ] || { echo "::error::archive public key $PUBKEY_ASC not found" >&2; exit 1; }

WORK="$(mktemp -d)"
GNUPGHOME="$(mktemp -d)"
export GNUPGHOME
chmod 700 "$GNUPGHOME"
cleanup() {
	timeout 10 gpgconf --homedir "$GNUPGHOME" --kill all 2>/dev/null || true
	gpgconf --homedir "$GNUPGHOME" --remove-socketdir > /dev/null 2>&1 || true
	rm -rf "$WORK" "$GNUPGHOME"
}
trap cleanup EXIT

gpg --batch --quiet --import "$PUBKEY_ASC" \
	|| { echo "::error::could not import the archive public key from $PUBKEY_ASC" >&2; exit 1; }

# fetch <url> <destination> [<max-bytes>]
# Transport-level retries only. An HTTP error is retried too (--retry-all-errors
# with -f), which absorbs a brief 404 while an object becomes visible; the
# caller's own retry loop handles a lag longer than that.
fetch() {
	# --max-time bounds one attempt and --retry-max-time bounds the sequence,
	# which is what curl's own --retry would otherwise multiply. Both are
	# generous against measurement rather than against imagination: the largest
	# object this archive serves is 6.19 MB and fetched in 0.90s on 2026-09-08,
	# so 30 leaves better than thirty times the margin.
	#
	# Every deadline below is the time that is LEFT, not a fixed number. The
	# fixed pair could spend more than the whole budget on a single transfer:
	# measured against a socket that accepts and never answers, one fetch took
	# 61s at --max-time 30 and --retry-max-time 60, which is more than a 1s
	# budget allows before the first download has even started. The delay
	# between two attempts cannot outlast the budget either.
	#
	# The floor of one second keeps a transfer attempted rather than refused on
	# a rounding boundary; the budget is read before every download, so it is
	# only ever reached with a little time left.
	#
	# --max-time is expanded unquoted because it is an integer this script
	# computed: the repository's own "every curl carries --max-time" gate
	# reads a deadline as that flag followed by a number or a variable, and a
	# quoted expansion is not a shape it recognises.
	local _left _max _retry_max _delay; _left="$(remaining)"
	_max=$(( _left < 1 ? 1 : (_left < 30 ? _left : 30) )); _retry_max=$(( _left < 1 ? 1 : (_left < 60 ? _left : 60) ))
	_delay=$(( _left < 0 ? 0 : (_left < 2 ? _left : 2) ))
	curl -fsS --retry 3 --retry-all-errors --retry-delay "$_delay" \
		--max-time $_max --retry-max-time "$_retry_max" \
		--max-filesize "${3:-$MAX_INDEX_BYTES}" "$1" -o "$2"
}

# verify_clearsigned <clearsigned-file> <output-body>
# Writes the cryptographically verified body, so everything parsed downstream
# is what the archive key actually signed. gpgv, not gpg --decrypt: the latter
# exits 0 over any OpenPGP packet, including an unsigned literal data packet,
# so a fixture that is valid OpenPGP but carries no signature would slip past.
# gpgv requires a signature from a key in --keyring and refuses the rest.
verify_clearsigned() {
	gpgv --keyring "$GNUPGHOME/pubring.kbx" --quiet --output "$2" "$1"
}

# sha256_of <file>
sha256_of() { sha256sum "$1" | cut -d' ' -f1; }

# declared_files <verified-index-body>
# Emits "<sha256> <size> <path>" for every entry in the index's SHA256 section.
# The section runs from the "SHA256:" header to the next line that does not
# start with whitespace, which is what keeps the PGP armour and the other digest
# sections (MD5Sum, SHA1) out of the result.
declared_files() {
	awk '
		/^SHA256:/ { in_section = 1; next }
		/^[^[:space:]]/ { in_section = 0 }
		in_section && NF == 3 { print $1, $2, $3 }
	' "$1"
}

# declared_packages <verified-Packages-file>
# Emits "<sha256> <size> <path>" for every package stanza. This is the third
# link of the chain: the signed index vouches for these Packages bytes, and
# these Packages bytes vouch for the .deb files an apt client actually installs.
declared_packages() {
	# A `Package:` line opens a stanza, so it also closes the previous one. Without
	# that, two stanzas that lost the blank line between them were read as one and
	# only the last one's fields survived: the first package was never verified.
	#
	# A stanza that declares a package must carry Filename, Size and SHA256 once
	# each. One that lacks any of them used to be dropped without a word, and a
	# valid stanza of another package was enough to satisfy the rule that the
	# index lists something at all, so a signed index could hide a product from
	# this check. A missing or repeated field is an error that names the package.
	awk '
		function flush() {
			if (pkg == "" && (filename != "" || size != "" || hash != "")) {
				print "::error::a Packages stanza has fields but no Package line" > "/dev/stderr"; bad = 1
			} else if (pkg != "") {
				if (filename == "" || size == "" || hash == "") {
					print "::error::the Packages stanza for " pkg " lacks Filename, Size or SHA256" > "/dev/stderr"; bad = 1
				} else print hash, size, filename
			}
			pkg = ""; filename = ""; size = ""; hash = ""
		}
		function once(have, field) {
			if (have != "") { print "::error::the Packages stanza for " pkg " repeats " field > "/dev/stderr"; bad = 1 }
		}
		/^Package:/ { flush(); pkg = $2 }
		/^Filename:/ { once(filename, "Filename"); filename = $2 }
		/^Size:/ { once(size, "Size"); size = $2 }
		/^SHA256:/ { once(hash, "SHA256"); hash = $2 }
		/^[[:space:]]*$/ { flush() }
		END { flush(); exit bad }
	' "$1"
}

# declared_entry <verified-index-body> <package-name>
# Emits "<sha256> <size> <filename>" for one package's stanza. Same parse as
# declared_packages, keyed on the name rather than emitting everything, because
# the caller wants one specific package and matching on the pool path instead
# would be a second place that knows how reprepro lays the pool out.
declared_entry() {
	# The `found` flag is not decoration. awk's `exit` runs the END block on its
	# way out, and END's guard was still true with the stanza's fields still set,
	# so the matching entry printed TWICE: once from the blank-line rule and once
	# from END. Measured in run 34171012608 against the live archive, where the
	# gate reported "all 2 bootstrap package" over a single object and fetched it
	# twice. Every test passed through it, because they all assert a refusal or
	# the closing message and none asserted the count.
	awk -v want="$2" '
		/^Package:/ { name = $2 }
		/^Filename:/ { filename = $2 }
		/^Size:/ { size = $2 }
		/^SHA256:/ { hash = $2 }
		/^[[:space:]]*$/ {
			if (name == want && filename != "") {
				print hash, size, filename; found = 1; exit
			}
			name = ""; filename = ""; size = ""; hash = ""
		}
		END {
			if (!found && name == want && filename != "") {
				print hash, size, filename
			}
		}
	' "$1"
}

# reject_unsafe_paths <label> <entries-file>
# The paths come from a signed document, so they are authentic, but authentic
# is not the same as safe, and the key that signs them is the one thing this
# script cannot detect the compromise of. Reject anything that is not a plain
# relative path before it is pasted into a URL or used as a filename.
reject_unsafe_paths() {
	local label="$1" path
	while read -r _ _ path; do
		case "$path" in
			. | .. | ./* | */./* | */. | */../* | ../* | */.. | /* | *//*)
				echo "::error::the $label declares a path that is not a plain relative path: $path" >&2
				exit 1 ;;
		esac
		case "$path" in
			*[!A-Za-z0-9._/+~-]*)
				echo "::error::the $label declares a path with unexpected characters: $path" >&2
				exit 1 ;;
		esac
	done < "$2"
}

# check_entry <sha256> <size> <path> <url-prefix> <max-bytes> <save-dir>
# Fetches one declared file and compares it against the declaration. On success
# the verified bytes are kept under save-dir, so a later stage can parse exactly
# what was checked rather than re-downloading and re-opening the gap between
# what was verified and what was used. Prints a diagnostic and returns non-zero
# on any disagreement.
check_entry() {
	local want_hash="$1" want_size="$2" path="$3" prefix="$4" max_bytes="$5" save_dir="$6"
	local url="$BASE_URL${prefix:+/$prefix}/$path" dest="$WORK/served"
	local got_hash got_size

	rm -f "$dest"
	if ! fetch "$url" "$dest" "$max_bytes"; then
		echo "  unreachable: $path"
		return 1
	fi
	got_size="$(stat -c%s "$dest")"
	if [ "$got_size" != "$want_size" ]; then
		echo "  size mismatch: $path (signed $want_size, served $got_size)"
		return 1
	fi
	got_hash="$(sha256_of "$dest")"
	if [ "$got_hash" != "$want_hash" ]; then
		echo "  hash mismatch: $path (signed $want_hash, served $got_hash)"
		return 1
	fi
	if [ -n "$save_dir" ]; then
		mkdir -p "$save_dir"
		mv "$dest" "$save_dir/${path//\//_}"
	fi
	return 0
}

# verify_set <label> <entries-file> <url-prefix> <max-bytes> <save-dir>
# Checks every entry, re-reading only the ones that disagree, on a bounded
# schedule. Exits non-zero once they stop converging.
verify_set() {
	local label="$1" entries_file="$2" prefix="$3" max_bytes="$4" save_dir="$5"
	local -a pending failed
	local attempt=1 entry entry_hash entry_size entry_path total

	mapfile -t pending < "$entries_file"
	total="${#pending[@]}"

	# A verified file is saved under its path with every / turned into _, and _
	# is a legal character in a signed path, so two paths can share one saved
	# name: the second would replace the first and the gate would go on to read
	# a file it had not looked at. A signer that does that has to fail the run,
	# not make it check less.
	if [ -n "$save_dir" ]; then
		local shadowed
		shadowed="$(awk '{ print $3 }' "$entries_file" | tr '/' '_' | LC_ALL=C sort | uniq -d | sed -n '1p')"
		if [ -n "$shadowed" ]; then
			echo "::error::two signed $label paths map to the same saved name ($shadowed); one would shadow the other" >&2
			exit 1
		fi
	fi

	while :; do
		failed=()
		for entry in "${pending[@]}"; do
			read -r entry_hash entry_size entry_path <<< "$entry"
			# The budget is global, so it is read before every transfer and
			# not only between rounds: a round over a slow peer would
			# otherwise start every remaining download after the budget was
			# already spent. What is not started is counted as not served as
			# signed, and named below like any other.
			if [ "$(elapsed)" -ge "$BUDGET" ]; then
				failed+=("$entry")
				continue
			fi
			if ! check_entry "$entry_hash" "$entry_size" "$entry_path" \
				"$prefix" "$max_bytes" "$save_dir"; then
				failed+=("$entry")
			fi
		done

		if [ "${#failed[@]}" -eq 0 ]; then
			break
		fi
		# Two ways to stop retrying, and both end here so the operator gets
		# the same named list either way. Attempts alone cannot bound this:
		# against a peer that accepts and never answers, one attempt already
		# costs --max-time times curl's own retries, and the job would be
		# cancelled before this message was ever printed.
		#
		# The wait is sized against what is left of the budget, and the budget
		# is read again right before it, so a delay longer than the remaining
		# budget cannot outlast the budget it was meant to fit in. No time
		# left at all is the third way to stop: the run says so instead of
		# sleeping through a delay it cannot afford.
		_wait="$(retry_wait)" || _wait=""
		_spent="$(elapsed)"
		if [ "$attempt" -ge "$ATTEMPTS" ] || [ "$_spent" -ge "$BUDGET" ] || [ -z "$_wait" ]; then
			if [ "$_spent" -ge "$BUDGET" ] || [ -z "$_wait" ]; then
				echo "::error::${#failed[@]} of $total $label are not being served as signed, and the ${BUDGET}s budget ran out after ${_spent}s on attempt $attempt" >&2
			else
				echo "::error::${#failed[@]} of $total $label are not being served as signed, after $attempt attempt(s)" >&2
			fi
			for entry in "${failed[@]}"; do
				echo "::error::  ${entry##* }" >&2
			done
			exit 1
		fi
		echo "attempt $attempt/$ATTEMPTS: ${#failed[@]} $label not yet consistent, re-reading in ${_wait}s"
		sleep "$_wait"
		pending=("${failed[@]}")
		attempt=$((attempt + 1))
	done

	echo "all $total $label are served exactly as signed"
}

echo "verifying the archive served at $BASE_URL against its signed index"

# --- The signed index itself -------------------------------------------------

for attempt in $(seq 1 "$ATTEMPTS"); do
	if [ "$(elapsed)" -ge "$BUDGET" ]; then
		echo "::error::InRelease did not converge to the published build before the ${BUDGET}s budget ran out" >&2
		exit 1
	fi
	if ! fetch "$BASE_URL/$DIST_PATH/InRelease" "$WORK/InRelease"; then
		echo "::error::could not fetch $BASE_URL/$DIST_PATH/InRelease" >&2
		exit 1
	fi
	if ! verify_clearsigned "$WORK/InRelease" "$WORK/InRelease.body"; then
		echo "::error::InRelease signature verification failed; the served index is unsigned or signed by an untrusted key" >&2
		exit 1
	fi
	served_inrelease_sha256="$(sha256_of "$WORK/InRelease")"
	if [ -z "$EXPECTED_INRELEASE_SHA256" ] || [ "$served_inrelease_sha256" = "$EXPECTED_INRELEASE_SHA256" ]; then
		break
	fi
	echo "InRelease does not match the published build (expected $EXPECTED_INRELEASE_SHA256, served $served_inrelease_sha256)"
	if [ "$attempt" -ge "$ATTEMPTS" ] || [ "$(elapsed)" -ge "$BUDGET" ]; then
		echo "::error::InRelease does not match the published build after $attempt attempt(s) within the ${BUDGET}s budget" >&2
		exit 1
	fi
	# The wait is sized against what is left of the budget, like every other
	# wait in this script. Zero when the budget is already gone: the next
	# round reads the budget again and names it.
	_wait="$(retry_wait)" || _wait=0
	echo "attempt $attempt/$ATTEMPTS: InRelease not yet consistent, re-reading in ${_wait}s"
	sleep "$_wait"
done

# The detached pair apt falls back to when it does not use InRelease. A stale
# Release would declare hashes the current archive no longer serves, so check
# that it verifies and that it agrees with InRelease rather than assuming the
# sync uploaded both halves of the same build.
#
# The budget is read before this download like before every other one: it is
# two transfers, and a run that has already spent its budget must not start
# them.
[ "$(elapsed)" -lt "$BUDGET" ] || { echo "::error::the detached Release / Release.gpg pair was not fetched before the ${BUDGET}s budget ran out" >&2; exit 1; }
if ! fetch "$BASE_URL/$DIST_PATH/Release" "$WORK/Release" \
	|| ! fetch "$BASE_URL/$DIST_PATH/Release.gpg" "$WORK/Release.gpg"; then
	echo "::error::could not fetch the detached Release / Release.gpg pair" >&2
	exit 1
fi
if ! gpg --batch --verify "$WORK/Release.gpg" "$WORK/Release" 2>/dev/null; then
	echo "::error::Release.gpg does not verify against Release; the detached pair is stale or untrusted" >&2
	exit 1
fi
if ! diff -q <(declared_files "$WORK/InRelease.body") <(declared_files "$WORK/Release") >/dev/null; then
	echo "::error::Release and InRelease declare different files; the archive is serving two different builds" >&2
	exit 1
fi

# --- What the index declares -------------------------------------------------

declared_files "$WORK/InRelease.body" > "$WORK/index-entries"
index_count="$(wc -l < "$WORK/index-entries")"
if [ "$index_count" -eq 0 ]; then
	echo "::error::the signed index declares no SHA256 entries; it is malformed" >&2
	exit 1
fi
if [ "$index_count" -gt "$MAX_ENTRIES" ]; then
	echo "::error::the signed index declares $index_count files, over the $MAX_ENTRIES cap" >&2
	exit 1
fi
reject_unsafe_paths "signed index" "$WORK/index-entries"

echo "the signed index declares $index_count index file(s)"
verify_set "index file(s)" "$WORK/index-entries" "$DIST_PATH" "$MAX_INDEX_BYTES" "$WORK/indices"

# --- The same files by hash --------------------------------------------------

# An index that says `Acquire-By-Hash: yes` makes apt ask for every file it
# declares as <its directory>/by-hash/SHA256/<sha256>, not by its name, so those
# are the objects a client fetches: a copy that is missing or holds other bytes
# fails `apt update` the way a missing Packages does. Each one is read back
# like the files above, with no saved copy, since the files above are the ones
# the pool leg parses. An index without the field is fetched by name only, and
# that is what the check above read. apt also takes other spellings of yes, and
# this archive writes only `yes`, so another value is refused rather than read
# as either.
by_hash="$(awk '/^[^[:space:]]+:/ && $1 == "Acquire-By-Hash:" { sub(/^Acquire-By-Hash:[[:space:]]*/, ""); print; exit }' "$WORK/InRelease.body")"
case "$by_hash" in
	yes)
		awk '{ dir = $3; sub(/[^\/]*$/, "", dir); print $1, $2, dir "by-hash/SHA256/" $1 }' \
			"$WORK/index-entries" > "$WORK/by-hash-entries"
		echo "the signed index offers its $index_count index file(s) by hash"
		verify_set "by-hash index file(s)" "$WORK/by-hash-entries" "$DIST_PATH" "$MAX_INDEX_BYTES" ""
		;;
	'')
		echo "the signed index does not offer Acquire-By-Hash, so no by-hash copy is read back"
		;;
	*)
		echo "::error::the signed index says 'Acquire-By-Hash: $by_hash', and this archive writes only 'yes'" >&2
		exit 1
		;;
esac

# --- What the verified indices declare ---------------------------------------

# The chain does not end at the indices. Each Packages file declares the .deb an
# apt client actually installs, with its size and SHA256, and that is the object
# whose absence breaks every client rather than a subset. Parse the Packages
# bytes that were just verified above, never a fresh download, or the gap
# between what was checked and what was used reopens here.
#
# Pool objects are served under a one-year immutable cache. They used to be
# left out of the publish's purge, which meant a bad edge copy could outlast a
# bad index by a year AND could not be cleared by publishing again; #59 added
# them to the purge, so a bad edge copy is now bounded by the publish cadence
# like everything else. A wrong object in R2 itself is still only fixed by the
# next correct upload; purging does not conjure the right bytes.
#
# Deduplicate: an architecture-independent package (the keyring) is declared in
# every architecture's Packages, and fetching it once per architecture proves
# nothing extra.
: > "$WORK/pool-entries"
shopt -s nullglob
for index in "$WORK"/indices/*_Packages; do
	declared_packages "$index" >> "$WORK/pool-entries" || exit 1
done
shopt -u nullglob
LC_ALL=C sort -u -o "$WORK/pool-entries" "$WORK/pool-entries"

pool_count="$(wc -l < "$WORK/pool-entries")"
if [ "$pool_count" -eq 0 ]; then
	echo "::error::the verified indices declare no packages; an archive serving no installable package is broken" >&2
	exit 1
fi
if [ "$pool_count" -gt "$MAX_ENTRIES" ]; then
	echo "::error::the verified indices declare $pool_count packages, over the $MAX_ENTRIES cap" >&2
	exit 1
fi
reject_unsafe_paths "verified indices" "$WORK/pool-entries"

# The declaration is authentic, not a budget. Cap the total so the archive
# outgrowing what this check can afford to download fails loudly here rather
# than quietly turning every publish into a long transfer.
pool_bytes="$(awk '{ total += $2 } END { print total + 0 }' "$WORK/pool-entries")"
if [ "$pool_bytes" -gt "$MAX_POOL_BYTES" ]; then
	echo "::error::the verified indices declare $pool_bytes bytes of packages, over the $MAX_POOL_BYTES cap; this check needs to move to ranged or sampled reads" >&2
	exit 1
fi

echo "the verified indices declare $pool_count package(s), $pool_bytes byte(s)"
verify_set "package(s)" "$WORK/pool-entries" "" "$MAX_POOL_OBJECT_BYTES" ""

# --- The bootstrap pair ------------------------------------------------------

# Everything above walks the chain an apt CLIENT follows. Nobody arrives as an
# apt client: the first command a stranger runs pipes the installer into a root
# shell, and that installer downloads two files served from the ROOT of the
# archive, outside dists/ and outside pool/.
#
# So nothing above reads them back. The run could report success with the root
# copy of the keyring missing, truncated, or left over from a previous publish,
# and the first thing to notice would be somebody running the install line.
#
# The keyring package is served twice: once in pool/, declared by the signed
# index and verified above, and once at the root under a fixed name, which is
# the copy the installer fetches. They are the same bytes by construction, so
# the pool object's SIGNED hash is what the root copy is held to. That is what
# ties the bootstrap copy into the same signed chain as everything else, rather
# than into a second opinion about it.
KEYRING_PACKAGE="glyndor-archive-keyring"
BOOTSTRAP_DEB="$KEYRING_PACKAGE.deb"

: > "$WORK/bootstrap-entry"
shopt -s nullglob
for index in "$WORK"/indices/*_Packages; do
	declared_entry "$index" "$KEYRING_PACKAGE" > "$WORK/bootstrap-entry"
	[ -s "$WORK/bootstrap-entry" ] && break
done
shopt -u nullglob

if [ ! -s "$WORK/bootstrap-entry" ]; then
	echo "::error::the verified indices declare no $KEYRING_PACKAGE; the archive cannot be bootstrapped and the install line is broken" >&2
	exit 1
fi

# Re-key the entry onto the root path. The hash and size stay the ones the
# signed index declares; only the URL changes, which is the whole point.
awk -v name="$BOOTSTRAP_DEB" '{ print $1, $2, name }' \
	"$WORK/bootstrap-entry" > "$WORK/bootstrap-entries"

echo "the signed index pins the bootstrap keyring package"
verify_set "bootstrap package(s)" "$WORK/bootstrap-entries" "" \
	"$MAX_POOL_OBJECT_BYTES" "$WORK/bootstrap"

# And the detached signature beside it. This one is not in any index -- an
# index declares what apt fetches, and apt never fetches this -- so it is
# checked cryptographically rather than by hash: the archive key must have
# signed the bytes that were just verified above.
#
# gpgv against the key this script already imported, which is the repository's
# own published key, not the one inside the downloaded package. The installer
# has to read the key out of the package because it has nothing else; here the
# real key is on disk, so use it and check the stronger property.
#
# Retried on the same schedule as everything else. The Cloudflare purge is
# asynchronous, and this file has exactly the staleness window the purge exists
# to close: a root object under a fixed name, served for a day.
bootstrap_sig_ok=0
for attempt in $(seq 1 "$ATTEMPTS"); do
	# Same budget as the sets above, for the same reason: this loop fetches
	# too, so attempts alone cannot bound what it costs.
	if [ "$(elapsed)" -ge "$BUDGET" ]; then
		echo "::error::$BOOTSTRAP_DEB.asc did not verify and the ${BUDGET}s budget ran out on attempt $attempt; the install line refuses a package whose signature does not check out, so this archive cannot be bootstrapped" >&2
		exit 1
	fi
	if fetch "$BASE_URL/$BOOTSTRAP_DEB.asc" "$WORK/bootstrap.asc" \
		"$MAX_BOOTSTRAP_SIG_BYTES" \
		&& gpgv --keyring "$GNUPGHOME/pubring.kbx" --quiet \
			"$WORK/bootstrap.asc" "$WORK/bootstrap/$BOOTSTRAP_DEB" 2>/dev/null; then
		bootstrap_sig_ok=1
		break
	fi
	# The wait is sized against what is left of the budget, like every other
	# wait in this script. Zero when the budget is already gone: the next
	# round reads the budget again and names it.
	_wait="$(retry_wait)" || _wait=0
	[ "$attempt" -lt "$ATTEMPTS" ] && sleep "$_wait"
done

if [ "$bootstrap_sig_ok" -ne 1 ]; then
	echo "::error::$BOOTSTRAP_DEB.asc is missing or does not verify against the archive key, after $ATTEMPTS attempt(s); the install line refuses a package whose signature does not check out, so this archive cannot be bootstrapped" >&2
	exit 1
fi

echo "the bootstrap keyring package and its signature are served as signed"
