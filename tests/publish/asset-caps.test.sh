#!/usr/bin/env bash
#
# The byte caps of the release assets: the constants publish.yml and the recovery read, and cap_for, which names the cap
# of a .deb and of a .sig and none for any other asset.
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the caps under test
. "$ROOT/scripts/publish/asset-caps.sh"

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

check "$MAX_DEB_BYTES" "314572800" "a .deb is capped at 300 MB"
check "$MAX_SIG_BYTES" "4096" "a signature is capped at 4096 bytes"
check "$(cap_for podup_1.2.3_amd64.deb)" "314572800" "cap_for a .deb is the .deb cap"
check "$(cap_for podup_1.2.3_amd64.deb.sig)" "4096" "cap_for a .sig is the signature cap"
check "$(cap_for podup_1.2.3_amd64.deb.mldsa65.sig)" "4096" "cap_for an ML-DSA-65 signature is the signature cap"
check "$(cap_for SHA256SUMS)" "0" "cap_for any other asset is 0, which names no cap"

echo "DONE asset-caps.test.sh $pass $fail"
[ "$fail" -eq 0 ]
