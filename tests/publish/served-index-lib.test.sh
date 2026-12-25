#!/usr/bin/env bash
#
# The parsers of served-index-lib.sh: the entries a signed index declares, and the rows of a Packages file, with the
# refusals of a stanza that does not say what a row needs.
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the library under test
. "$ROOT/scripts/publish/served-index-lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
pass=0
fail=0
check() {
	if [ "$1" = "$2" ]; then
		pass=$((pass + 1))
		echo "ok   $3"
	else
		fail=$((fail + 1))
		echo "FAIL $3"
		echo "  want: $2"
		echo "  got:  $1"
	fi
}

# The entries of the SHA256 section, and only those: a line of the section with three fields, nothing after it.
printf 'Origin: Glyndor\nSHA256:\n aaa 12 main/binary-amd64/Packages\n bbb 3 Release\nOther: x\n ccc 4 outside\n' \
	> "$work/release"
check "$(declared_files "$work/release")" "$(printf 'aaa 12 main/binary-amd64/Packages\nbbb 3 Release')" \
	"the declared files are the three-field lines of the SHA256 section"

h1="$(printf '%064d' 1)"
h2="$(printf '%064d' 2)"
printf 'Package: podup\nVersion: 1.2.3\nArchitecture: amd64\nFilename: pool/main/p/podup/podup_1.2.3_amd64.deb\n' \
	> "$work/good"
printf 'Size: 100\nSHA256: %s\n\nPackage: epistle\nVersion: 0.18.0\nArchitecture: amd64\n' "$h1" >> "$work/good"
printf 'Filename: pool/main/e/epistle/epistle_0.18.0_amd64.deb\nSize: 200\nSHA256: %s\n' "$h2" >> "$work/good"
check "$(packages_of "$work/good")" "$(printf 'podup\t1.2.3\tamd64\tpool/main/p/podup/podup_1.2.3_amd64.deb\t%s\t100\nepistle\t0.18.0\tamd64\tpool/main/e/epistle/epistle_0.18.0_amd64.deb\t%s\t200' "$h1" "$h2")" \
	"each stanza is one tab-separated row: product, version, arch, path, sha256, size"

# A stanza without its size is refused, and the row is not written.
printf 'Package: podup\nVersion: 1.2.3\nArchitecture: amd64\nFilename: pool/x.deb\nSHA256: %s\n' "$h1" > "$work/nosize"
rc=0
packages_of "$work/nosize" > /dev/null 2> "$work/err" || rc=$?
check "$rc:$(cat "$work/err")" "1:::error::the Packages stanza for podup lacks Version, Architecture, Filename, Size or SHA256" \
	"a stanza without its size is refused"

# Fields that come before any Package line are refused.
printf 'Version: 1.0\nArchitecture: amd64\n' > "$work/nopackage"
rc=0
packages_of "$work/nopackage" > /dev/null 2> "$work/err" || rc=$?
check "$rc:$(cat "$work/err")" "1:::error::a Packages stanza has fields but no Package line" \
	"fields with no Package line are refused"

# A field the stanza repeats is refused, not taken twice.
printf 'Package: podup\nVersion: 1.0\nVersion: 2.0\nArchitecture: amd64\nFilename: pool/x.deb\nSize: 1\nSHA256: %s\n' \
	"$h1" > "$work/repeat"
rc=0
packages_of "$work/repeat" > /dev/null 2> "$work/err" || rc=$?
check "$rc:$(cat "$work/err")" "1:::error::the Packages stanza for podup repeats Version" \
	"a field repeated in a stanza is refused"

# index_listed: an InRelease named in the listing is the one this index is read from; another file is not.
listed='{"Contents": [{"Key": "dists/stable/InRelease"}, {"Key": "dists/stable/Release"}]}'
other='{"Contents": [{"Key": "dists/stable/Release"}]}'
answer() {
	if index_listed "$1" "$2"; then echo yes; else echo no; fi
}
check "$(answer "$listed" stable)" yes "a listing that names the InRelease of the index lists it"
check "$(answer "$other" stable)" no "a listing without the InRelease does not list it"
check "$(answer "$listed" testing)" no "the InRelease of another index is not this one's"
check "$(answer '' stable)" no "an empty listing does not list it"

echo "DONE served-index-lib.test.sh $pass $fail"
[ "$fail" -eq 0 ]
