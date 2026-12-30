#!/usr/bin/env bash
# The additional packages of scripts/publish/extra-packages.txt, through publish.yml's own download and signature steps.
#
# Both `run:` blocks are read out of the workflow and run in a sandbox, against a stubbed `gh` that serves a release
# directory of real, signed .deb files. So a case says what the archive would admit from a given release, with the
# real verify-debs.sh deciding.
#
# Requires: python3 with the `cryptography` module, dpkg-deb.
set -u

HERE="$(cd "$(dirname "$0")/../.." && pwd)"
WF="$HERE/.github/workflows/publish.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		echo "ok    $1"; pass=$((pass + 1))
	else
		echo "FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"
		fail=$((fail + 1))
	fi
}

extract() { # <step name> -> the run: body of the step, dedented
	python3 -I - "$WF" "$1" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
start = next(i for i, l in enumerate(lines) if "name: " + sys.argv[2] in l)
run = next(i for i, l in enumerate(lines) if i > start and l.strip() == "run: |")
body = []
for line in lines[run + 1:]:
	if not line.strip():
		body.append("")
		continue
	if not line.startswith(" " * 10):
		break
	body.append(line[10:])
print("\n".join(body))
PY
}

extract "Download the latest .deb of each product" > "$WORK/download.sh"
extract "Verify product .deb release signatures" > "$WORK/verify.sh"
check "the download step was extracted and reads the extras" "1" "$(grep -c 'download_extra_packages "' "$WORK/download.sh")"
# shellcheck disable=SC2016  # literal workflow text
check "the signature step was extracted and reads the extras" "1" "$(grep -c 'verify-debs.sh.*"debs/\$package"' "$WORK/verify.sh")"

python3 -I - "$WORK" <<'PY'
import base64, os, sys
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
w = sys.argv[1]
k = Ed25519PrivateKey.generate()
raw = serialization.Encoding.Raw
open(os.path.join(w, "key.b64"), "w").write(base64.b64encode(k.public_key().public_bytes(raw, serialization.PublicFormat.Raw)).decode() + "\n")
open(os.path.join(w, "priv.b64"), "w").write(base64.b64encode(k.private_bytes(raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())).decode())
PY

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
# Serves $RELEASE as the one release of every repository, tagged $TAG.
printf '%s\n' "$*" >> "$CALLS"
case "$1 $2" in
	"release view")
		case "$*" in
			*"--json tagName"*) printf '%s\n' "$TAG" ;;
			*) for f in "$RELEASE"/*; do printf '%s %s\n' "$(stat -c%s "$f")" "${f##*/}"; done ;;
		esac
		;;
	"release download")
		dir=""; patterns=()
		shift 3
		# FAIL_GET: the download of a file fails. DROP: it succeeds without delivering it.
		case "$*" in *"--pattern ${FAIL_GET:-@}"*) exit 1 ;; esac
		while [ $# -gt 0 ]; do
			case "$1" in
				--dir) dir="$2"; shift 2 ;;
				--pattern) patterns+=("$2"); shift 2 ;;
				--repo) shift 2 ;;
				*) shift ;;
			esac
		done
		mkdir -p "$dir"
		for f in "$RELEASE"/*; do
			for pat in "${patterns[@]}"; do
				# shellcheck disable=SC2053 # --pattern is a glob, as gh reads it
				if [[ "${f##*/}" == $pat ]]; then
					[ "${f##*/}" != "${DROP:-}" ] || continue
					cp "$f" "$dir/"
					# GROW: the file that arrives is larger than the one that was listed.
					[ "${f##*/}" != "${GROW:-}" ] || truncate -s 5000 "$dir/${f##*/}"
				fi
			done
		done
		;;
	*) exit 1 ;;
esac
GH
chmod +x "$WORK/bin/gh"

asset() { # <release dir> <file name> <package> <version> <architecture>: a signed .deb under that name
	local root
	root="$(mktemp -d "$WORK/root.XXXXXX")"
	mkdir -p "$1" "$root/DEBIAN"
	printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: Glyndor <packages@glyndor.net>\nDescription: fixture\n' \
		"$3" "$4" "$5" > "$root/DEBIAN/control"
	dpkg-deb --root-owner-group --build "$root" "$1/$2" > /dev/null
	python3 -I - "$WORK/priv.b64" "$1/$2" <<'PY'
import base64, sys
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
k = Ed25519PrivateKey.from_private_bytes(base64.b64decode(open(sys.argv[1]).read()))
open(sys.argv[2] + ".sig", "wb").write(k.sign(open(sys.argv[2], "rb").read()))
PY
}

release() { # <name> [<Package> <Version> <Architecture> of the extra] -> a release of epistle 1.0.0 with epistle-sendmail
	local d="$WORK/release-$1"
	asset "$d" epistle_1.0.0_amd64.deb epistle 1.0.0 amd64
	asset "$d" epistle-sendmail_1.0.0_all.deb "${2:-epistle-sendmail}" "${3:-1.0.0}" "${4:-all}"
	echo "$d"
}

run() { # <release dir> <list file content> [<PRODUCTS>]: the download step; sets rc, box and $WORK/out
	box="$(mktemp -d "$WORK/box.XXXXXX")"
	mkdir -p "$box/scripts/publish" "$box/scripts/verify" "$box/keyring"
	cp "$HERE/scripts/publish/asset-caps.sh" "$HERE/scripts/publish/extra-packages.sh" "$box/scripts/publish/"
	cp "$HERE/scripts/verify/verify-debs.sh" "$box/scripts/verify/"
	cp "$WORK/key.b64" "$box/keyring/glyndor-release-ed25519.b64"
	printf '%s\n' "$2" > "$box/scripts/publish/extra-packages.txt"
	: > "$WORK/calls"
	rc=0
	(cd "$box" && RELEASE="$1" TAG="${TAG:-v1.0.0}" CALLS="$WORK/calls" PATH="$WORK/bin:$PATH" GH_TOKEN=x \
		PRODUCTS="${3:-epistle:amd64}" ARCHITECTURES="amd64 arm64" \
		bash "$WORK/download.sh") > "$WORK/out" 2>&1 || rc=$?
}

verify() { # <list file content>: the signature step over what the last run downloaded; sets rc
	rc=0
	printf '%s\n' "$1" > "$box/scripts/publish/extra-packages.txt"
	(cd "$box" && PRODUCTS="epistle:amd64" ARCHITECTURES="amd64 arm64" \
		bash "$WORK/verify.sh") > "$WORK/out" 2>&1 || rc=$?
}

said() { grep -c -- "$1" "$WORK/out"; }
downloads() { grep -c '^release download' "$WORK/calls" || true; }
ONE="epistle=epistle-sendmail:all"

# --- accepted ---------------------------------------------------------------------------------------------------
good="$(release good)"
run "$good" "$ONE"
check "a declared extra is downloaded" "0" "$rc"
check "into its own directory" "1" "$([ -f "$box/debs/epistle-sendmail/epistle-sendmail_1.0.0_all.deb.sig" ] && echo 1 || echo 0)"
check "and not into the product's" "epistle_1.0.0_amd64.deb epistle_1.0.0_amd64.deb.sig" "$(cd "$box/debs/epistle" && echo *)"
check "from the tag the product was pinned to, by exact name" "1" \
	"$(grep -c '^release download v1.0.0 --repo Glyndor/epistle --pattern epistle-sendmail_1.0.0_all.deb --pattern epistle-sendmail_1.0.0_all.deb.sig --dir debs/epistle-sendmail --clobber$' "$WORK/calls")"
verify "$ONE"
check "and it verifies under its own name" "0" "$rc"
check "as the product does" "1" "$(said 'epistle-sendmail_1.0.0_all.deb')"

both="$WORK/release-both"
asset "$both" epistle_1.0.0_all.deb epistle 1.0.0 all
asset "$both" epistle-sendmail_1.0.0_all.deb epistle-sendmail 1.0.0 all
run "$both" "$ONE" "epistle:all"
check "an 'all' extra of an 'all' product is not taken for the product's own .deb" "0" "$rc"
check "and the product's directory holds the product alone" "epistle_1.0.0_all.deb epistle_1.0.0_all.deb.sig" "$(cd "$box/debs/epistle" && echo *)"

# --- the empty list, and an asset nobody declared ----------------------------------------------------------------
alone="$WORK/release-alone"
asset "$alone" epistle_1.0.0_amd64.deb epistle 1.0.0 amd64
run "$alone" ""
calls_alone="$(cat "$WORK/calls")"
run "$good" ""
check "with an empty list the release is read as before" "0" "$rc"
check "with the same calls as a release without the asset" "$calls_alone" "$(cat "$WORK/calls")"
check "and the undeclared asset is left where it is" "epistle" "$(cd "$box/debs" && echo *)"

# --- the list file -----------------------------------------------------------------------------------------------
run "$good" "# $ONE
  # <product>=<package>:<arch>

$ONE"
check "a list with comment lines and blank lines is read" "0" "$rc"
check "and its entry is downloaded" "1" "$([ -f "$box/debs/epistle-sendmail/epistle-sendmail_1.0.0_all.deb" ] && echo 1 || echo 0)"
run "$good" "# $ONE"
check "a commented out entry declares nothing" "epistle" "$(cd "$box/debs" && echo *)"

mkdir -p "$WORK/nocat"
# Only the list cannot be read: the steps read other files with cat.
printf '#!/bin/sh\ncase "$*" in *extra-packages.txt) exit 1 ;; esac\nPATH=/usr/bin:/bin exec cat "$@"\n' > "$WORK/nocat/cat"
chmod +x "$WORK/nocat/cat"
stops() { # <description> <step file> <command that breaks the list, or nothing> [<PATH prefix>]
	run "$good" "$ONE"
	: > "$WORK/calls"
	eval "$3"
	rc=0
	(cd "$box" && RELEASE="$good" TAG=v1.0.0 CALLS="$WORK/calls" PATH="${4:-}$WORK/bin:$PATH" GH_TOKEN=x \
		PRODUCTS="epistle:amd64" ARCHITECTURES="amd64 arm64" bash "$2") > "$WORK/out" 2>&1 || rc=$?
	check "$1 stops the run" "1" "$rc"
	check "$1: it says the list cannot be read" "1" "$(said 'cannot read scripts/publish/extra-packages.txt')"
	check "$1: before any call to gh" "0" "$(wc -l < "$WORK/calls")"
}
# shellcheck disable=SC2016 # expanded by the eval in stops, where box exists
LIST='"$box/scripts/publish/extra-packages.txt"'
for step in download verify; do
	stops "$step step, no list file" "$WORK/$step.sh" "rm $LIST"
	stops "$step step, a list that is no file" "$WORK/$step.sh" "rm $LIST; mkdir $LIST"
	stops "$step step, a list that cannot be read" "$WORK/$step.sh" "" "$WORK/nocat:"
done

# --- missing ----------------------------------------------------------------------------------------------------
for gone in epistle-sendmail_1.0.0_all.deb epistle-sendmail_1.0.0_all.deb.sig; do
	d="$(release "no-$gone")"
	rm "$d/$gone"
	run "$d" "$ONE"
	check "a release without $gone fails the run" "1" "$rc"
	check "and says the declared extra is missing" "1" "$(said 'declared in extra-packages.txt; refusing to publish')"
done

# --- the same caps and the same tag -------------------------------------------------------------------------------
big="$(release big)"
truncate -s 5000 "$big/epistle-sendmail_1.0.0_all.deb.sig"
run "$big" "$ONE"
check "an extra signature listed over the cap is refused" "1" "$rc"
check "before any download" "0" "$(downloads)"
export GROW=epistle-sendmail_1.0.0_all.deb.sig
run "$good" "$ONE"
unset GROW
check "an extra signature that arrives over the cap is refused" "1" "$rc"
check "and says so" "1" "$(said 'over the 4096-byte cap')"
export FAIL_GET=epistle-sendmail_1.0.0_all.deb
run "$good" "$ONE"
unset FAIL_GET
check "an extra whose download fails is refused" "1" "$rc"
check "and says it could not download it" "1" "$(said 'could not download epistle-sendmail_1.0.0_all.deb')"
export DROP=epistle-sendmail_1.0.0_all.deb.sig
run "$good" "$ONE"
unset DROP
check "a download that does not deliver the signature is refused" "1" "$rc"
check "and says what did not arrive" "1" "$(said 'did not deliver epistle-sendmail_1.0.0_all.deb')"
TAG='v1.0.0*' run "$good" "$ONE"
check "a tag that is no file name version is refused" "1" "$rc"
check "and says so" "1" "$(said 'does not give a version usable in a file name')"

# --- what the package declares ------------------------------------------------------------------------------------
refused_by_verify() { # <description> <name> <Package> <Version> <Architecture> <message>
	local d
	d="$(release "$2" "$3" "$4" "$5")"
	run "$d" "$ONE"
	check "$1: it is downloaded" "0" "$rc"
	verify "$ONE"
	check "$1: the signature step refuses it" "1" "$rc"
	check "$1: for that reason" "1" "$(said "$6")"
}
refused_by_verify "an extra that declares another Package" pkg epistle-other 1.0.0 all 'package name mismatch'
refused_by_verify "an extra that declares another product's name" theft podup 1.0.0 all 'package name mismatch'
refused_by_verify "an extra of another version" version epistle-sendmail 0.9.0 all 'version'
refused_by_verify "an extra of another architecture" arch epistle-sendmail 1.0.0 amd64 'architecture'

# --- the second signature of the product is the extra's too ----------------------------------------------------------
run "$good" "$ONE"
echo epistle > "$box/keyring/pq-required-products"
# The product's own directory would be refused first: let it through, so that the step reaches the extra.
mv "$box/scripts/verify/verify-debs.sh" "$box/scripts/verify/verify-debs-real.sh"
cat > "$box/scripts/verify/verify-debs.sh" <<'STUB'
#!/usr/bin/env bash
case " $* " in *" debs/epistle "*) exit 0 ;; esac
exec "${0%.sh}-real.sh" "$@"
STUB
chmod +x "$box/scripts/verify/verify-debs.sh"
verify "$ONE"
check "an extra of a product that requires the second signature is refused without it" "1" "$rc"
check "and named, though only its product is listed" "1" "$(said 'epistle-sendmail requires the hybrid release signature')"

# --- entries refused before any download ----------------------------------------------------------------------------
refused_entry() { # <description> <list file content> <message>
	run "$good" "$2" "epistle:amd64 epistle-panel:all podup"
	check "$1 is refused" "1" "$rc"
	check "$1: for that reason" "1" "$(said "$3")"
	check "$1: before any call to gh" "0" "$(wc -l < "$WORK/calls")"
}
refused_entry "an entry with no product" "epistle-sendmail:all" 'is not <product>=<package>:<arch>'
refused_entry "an entry with no architecture" "epistle=epistle-sendmail" 'is not <product>=<package>:<arch>'
refused_entry "an entry with a fourth part" "epistle=epistle-sendmail:all:x" 'is not <product>=<package>:<arch>'
refused_entry "a glob as a package" "epistle=*:all" 'is not <product>=<package>:<arch>'
refused_entry "a path as a package" "epistle=epistle-/../x:all" 'is not <product>=<package>:<arch>'
refused_entry "an unknown product" "helmly=helmly-cli:all" 'not in PRODUCTS'
refused_entry "an unknown architecture" "epistle=epistle-sendmail:riscv64" 'not in ARCHITECTURES'
refused_entry "a name outside the product's prefix" "epistle=sendmail:all" 'must be named epistle-<something>'
refused_entry "the name of another product" "epistle=podup:all" 'must be named epistle-<something>'
refused_entry "the name of a product that shares the prefix" "epistle=epistle-panel:all" 'name of a product in PRODUCTS'
refused_entry "the extra of another product" "epistle-panel=epistle-panel-ctl:all epistle=epistle-panel-ctl:all" 'for both epistle-panel and epistle'
refused_entry "an extra declared twice" "$ONE $ONE" 'more than once'
refused_entry "an extra both 'all' and per architecture" "$ONE epistle=epistle-sendmail:amd64" 'more than once'

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${0##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
