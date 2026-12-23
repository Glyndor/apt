#!/usr/bin/env bash
#
# Tests for scripts/build/build-keyring.sh.
#
# The one that matters is reproducibility. The package's version encodes the
# date the signing key changed, so its pool filename is stable across rebuilds
# while its bytes were not, and publish.yml syncs pool/ with --size-only and
# serves it immutable for a year. A rebuild that landed on the same size was
# therefore never uploaded, while reprepro had already written the NEW hash into
# the signed index, so the archive served a package its own index rejected.
# Locking determinism here is what stops that returning silently.
#
# The build reads git history to derive its version, so the cases below run
# against a throwaway repository built here rather than against this checkout.
# That keeps the suite hermetic: CI clones shallow (fetch-depth defaults to 1),
# and a test that only passes on a full clone is a test that fails for a reason
# having nothing to do with the code.
#
# Requires: gpg, dpkg-deb, git.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
# The script under test reads a keyring file and never asks for a secret key,
# but gpg still wants a home to read its configuration from, and without this
# one it would reach for the machine's own keyring: the agent of that keyring
# would be started by this run and left running after it, on a machine where
# it is nobody's business. This run gets a home of its own, and it is closed
# with the rest.
export GNUPGHOME="$WORK/gnupg-ambient"
mkdir -m 700 "$GNUPGHOME"
# The temporary keyrings the case makes are all under $WORK: every one of them
# is closed on the way out, and none of them is left running. The kill names
# the homedir it belongs to, so the agent of THIS run stops and not the one of
# the machine's own keyring, which the bare form would have killed instead
# while leaving the temporary ones running. The socket dir GnuPG made for each
# homedir is removed as well: GnuPG leaves it behind under
# /run/user/<uid>/gnupg/d.*, and killing the agent does not take it away.
cleanup() {
	local dir
	for dir in "$WORK"/*/.gnupg "$WORK"/gnupg-* "$WORK"/sk-gnupg; do
		[ -d "$dir" ] || continue
		timeout 10 gpgconf --homedir "$dir" --kill all > /dev/null 2>&1 || true
		gpgconf --homedir "$dir" --remove-socketdir > /dev/null 2>&1 || true
	done
	rm -rf "$WORK"
}
trap cleanup EXIT

REPO="$WORK/repo"
BUILD="$REPO/scripts/build/build-keyring.sh"
mkdir -p "$REPO/scripts/build" "$REPO/keyring/upgrade"
cp "$HERE/scripts/build/build-keyring.sh" "$REPO/scripts/build/"
cp -r "$HERE"/keyring/* "$REPO/keyring/"
git -C "$REPO" init -q
git -C "$REPO" add -A
git -C "$REPO" -c user.name=test -c user.email=test@example.invalid \
	commit -qm "fixture"

pass=0
fail=0

ok() {
	echo "ok   - $1"
	pass=$((pass + 1))
}

no() {
	echo "FAIL - $1"
	fail=$((fail + 1))
}

# --- Reproducibility ---------------------------------------------------------

mkdir -p "$WORK/first" "$WORK/second"
"$BUILD" "$WORK/first" >/dev/null
# Build the second one a moment later, so a build that stamps the clock rather
# than the inputs is guaranteed to differ rather than merely likely to.
sleep 2
"$BUILD" "$WORK/second" >/dev/null

first="$WORK/first/glyndor-archive-keyring.deb"
second="$WORK/second/glyndor-archive-keyring.deb"

if [ "$(stat -c%s "$first")" = "$(stat -c%s "$second")" ]; then
	ok "two builds of the same checkout are the same size"
else
	no "two builds of the same checkout are the same size ($(stat -c%s "$first") vs $(stat -c%s "$second"))"
fi

if cmp -s "$first" "$second"; then
	ok "two builds of the same checkout are byte-identical"
else
	no "two builds of the same checkout are byte-identical ($(sha256sum "$first" | cut -d' ' -f1) vs $(sha256sum "$second" | cut -d' ' -f1))"
fi

# --- The package is still a valid keyring package ----------------------------
# Reproducibility is worthless if it was achieved by building the wrong thing.

control="$(dpkg-deb --field "$first")"
if printf '%s' "$control" | grep -q '^Package: glyndor-archive-keyring$'; then
	ok "the built package declares the reserved keyring name"
else
	no "the built package declares the reserved keyring name"
fi

if printf '%s' "$control" | grep -qE '^Version: .+\+pkg[0-9]{14}$'; then
	ok "the version carries the packaged inputs' change date"
else
	no "the version carries the packaged inputs' change date"
fi

# --- The version tracks every packaged input ---------------------------------
# Tracking only the key meant a change to the sources list reached clients'
# machines only if someone also remembered to bump keyring/version by hand.
# When they forgot, apt saw a version it already had and never delivered the
# new configuration, and nothing caught it, because the published archive
# stays perfectly self-consistent while being wrong.

before_version="$(dpkg-deb --field "$first" Version)"

bump_input() {
	local path="$1" line="$2" out="$3" date="$4"
	printf '%s\n' "$line" >> "$REPO/$path"
	git -C "$REPO" add -A
	# A distinct, strictly later commit date per call. The two edits move
	# through 2030-01-02 and 2030-01-03, so the suffix must move only when
	# the input that changed at that date is in PACKAGED_INPUTS. Fixed
	# rather than "now" so the case cannot race the clock.
	git -C "$REPO" -c user.name=test -c user.email=test@example.invalid \
		-c "commit.gpgsign=false" \
		commit -qm "touch $path" --date="$date"
	GIT_COMMITTER_DATE="$date" \
		git -C "$REPO" -c user.name=test -c user.email=test@example.invalid \
		commit -q --amend --no-edit --date="$date"
	mkdir -p "$WORK/$out"
	"$BUILD" "$WORK/$out" >/dev/null
	dpkg-deb --field "$WORK/$out/glyndor-archive-keyring.deb" Version
}

after_sources="$(bump_input keyring/glyndor.sources "# tracked-input probe" sources-bump "2030-01-02T03:04:05+00:00")"
if dpkg --compare-versions "$after_sources" gt "$before_version"; then
	ok "editing the sources list moves the version ($before_version -> $after_sources)"
else
	no "editing the sources list moves the version (stayed $before_version)"
fi

# Same guarantee for the unattended-upgrades allowlist. Shipping a changed
# allowlist under a version apt has already installed means apt never offers it,
# so the file would be correct in the archive and absent on every machine.
# Compare against the build immediately before, not the original: a fix that
# removes this input from PACKAGED_INPUTS would leave the first edit in place
# and the second assertion would still pass against the original.
after_unattended="$(bump_input keyring/glyndor-unattended-upgrades "// tracked-input probe" unattended-bump "2030-01-03T03:04:05+00:00")"
if dpkg --compare-versions "$after_unattended" gt "$after_sources"; then
	ok "editing the unattended-upgrades config moves the version ($after_sources -> $after_unattended)"
else
	no "editing the unattended-upgrades config moves the version (stayed $after_sources)"
fi

# apt refuses to move a client backwards, so a version that changes but does not
# INCREASE is as undeliverable as one that never moved.
if dpkg --compare-versions "$after_sources" gt "$before_version"; then
	ok "the new version sorts strictly above the old one"
else
	no "the new version sorts strictly above the old one ($before_version -> $after_sources)"
fi

# The suffix was renamed from +key to +pkg once it stopped tracking only the
# key. A rename that sorted below what is already published would strand every
# installed client on a version apt would refuse to upgrade.
if dpkg --compare-versions "1.0.0+pkg20260614003800" gt "1.0.0+key20260613233717"; then
	ok "the +pkg suffix sorts above the +key versions already published"
else
	no "the +pkg suffix sorts above the +key versions already published"
fi

contents="$(dpkg-deb --contents "$first")"
for path in ./usr/share/keyrings/glyndor.gpg ./etc/apt/sources.list.d/glyndor.sources \
	./etc/apt/apt.conf.d/51glyndor-unattended-upgrades \
	./usr/lib/glyndor-archive-keyring/glyndor-upgrade \
	./usr/lib/systemd/system/glyndor-upgrade.service \
	./usr/lib/systemd/system/glyndor-upgrade.timer; do
	if printf '%s' "$contents" | grep -qF " $path"; then
		ok "the package ships $path"
	else
		no "the package ships $path"
	fi
done

# --- Fails closed without history --------------------------------------------
# The version must never silently fall back to one that does not bump on a key
# rotation: apt would then never deliver the renewal, which is the single
# guarantee this package exists to provide.

detached="$WORK/detached"
mkdir -p "$detached/scripts/build" "$detached/keyring/upgrade" "$detached/out"
cp "$BUILD" "$detached/scripts/build/"
# Every packaged input, not just the ones this case is about: the build fails
# closed on a missing one, and a fixture short of a file would fail here for
# that reason instead of the missing history this case exists to check.
cp -r "$REPO"/keyring/* "$detached/keyring/"

got=0
out="$("$detached/scripts/build/build-keyring.sh" "$detached/out" 2>&1)" || got=$?
if [ "$got" -ne 0 ] && printf '%s' "$out" | grep -qF "no git history"; then
	ok "a build outside a git checkout fails closed"
else
	no "a build outside a git checkout fails closed (exit $got)"
fi

# --- a key clients cannot use must not be packaged --------------------------
#
# Counting keys is not the same as having a usable one: an expired or revoked
# key dearmors and counts exactly like a live one. A client that installed it
# would reject every Release signature this archive produces, and the breakage
# would read as "the archive is broken" rather than "the key is expired",
# because nothing in the publish log mentioned expiry.

key_repo() { # $1=dir $2=gpg lifetime spec
	local dir="$1" life="$2"
	rm -rf "$dir"; mkdir -p "$dir/scripts/build" "$dir/keyring/upgrade"
	cp "$HERE/scripts/build/build-keyring.sh" "$dir/scripts/build/"
	cp -r "$HERE"/keyring/* "$dir/keyring/"
	rm -f "$dir/keyring/glyndor-apt-key.asc"
	local home="$dir/.gnupg"; mkdir -p "$home"; chmod 700 "$home"
	GNUPGHOME="$home" gpg --batch --quiet --passphrase '' \
		--quick-generate-key "fixture <f@test.invalid>" default default "$life" \
		>/dev/null 2>&1
	GNUPGHOME="$home" gpg --batch --armor --export fixture \
		> "$dir/keyring/glyndor-apt-key.asc"
	timeout 10 gpgconf --homedir "$home" --kill all >/dev/null 2>&1 || true
	git -C "$dir" init -q
	git -C "$dir" add -A
	git -C "$dir" -c user.name=test -c user.email=test@example.invalid \
		commit -qm fixture
}

# The acceptance half first. Without it the refusal below is satisfied by a
# script that refuses every generated key, and the case would prove nothing.
key_repo "$WORK/live" "never"
rc=0
out="$("$WORK/live/scripts/build/build-keyring.sh" "$WORK/out-live" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ]; then
	ok "a key with no expiry is packaged"
else
	no "a key with no expiry is packaged (exit $rc: $out)"
fi

# `seconds=1` plus a wait, rather than a date in the past: gpg refuses to create
# a key that is already expired.
key_repo "$WORK/exp" "seconds=1"
sleep 2
rc=0
out="$("$WORK/exp/scripts/build/build-keyring.sh" "$WORK/out-exp" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then
	ok "an expired key is refused"
else
	no "an expired key is refused (exited 0)"
fi
if printf '%s' "$out" | grep -q 'clients cannot use'; then
	ok "and the error says clients could not use it"
else
	no "and the error says clients could not use it (got: $out)"
fi
if printf '%s' "$out" | grep -q 'expired:'; then
	ok "and says which way it is unusable"
else
	no "and says which way it is unusable (got: $out)"
fi
if [ ! -f "$WORK/out-exp/glyndor-archive-keyring.deb" ]; then
	ok "and no package was written"
else
	no "and no package was written"
fi

# Live today, expiring soon: a warning, not a refusal. The archive publishes
# daily, so the log is read long before the expiry lands.
key_repo "$WORK/soon" "7d"
rc=0
out="$("$WORK/soon/scripts/build/build-keyring.sh" "$WORK/out-soon" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ]; then
	ok "a key expiring soon is still packaged"
else
	no "a key expiring soon is still packaged (exit $rc: $out)"
fi
if printf '%s' "$out" | grep -q 'expires in'; then
	ok "and the run warns how long is left"
else
	no "and the run warns how long is left (got: $out)"
fi

# --- Result ------------------------------------------------------------------

echo
# --- A keyring with no public key is refused, not packaged --------------------
# `gpg --dearmor` accepts any armoured packet, and a file that dearmors cleanly
# but carries no public key (a detached signature block is the smallest such
# file) reaches the packaging step with nothing in it. Packaged, it installs
# cleanly, verifies nothing, and every fresh install refuses it on the
# fingerprint check. The build must stop here; the line existed in the script
# and not as a test. A zero-byte file is not the fixture: dearmor refuses that
# on its own before the check is reached.

NOKEY="$WORK/nokey"
cp -r "$REPO" "$NOKEY"
export GNUPGHOME="$WORK/gnupg-nokey"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --quiet --passphrase '' --quick-generate-key 'nokey <nokey@example.invalid>' ed25519 sign never 2>/dev/null
printf 'payload\n' > "$WORK/payload"
rm -f "$NOKEY/keyring/glyndor-apt-key.asc"
gpg --batch --quiet --armor --detach-sign --output "$NOKEY/keyring/glyndor-apt-key.asc" "$WORK/payload"
# Back to this run's own home, not to the machine's: `unset` here would send
# the gpg calls that follow back to the machine's keyring.
export GNUPGHOME="$WORK/gnupg-ambient"
git -C "$NOKEY" add -A
git -C "$NOKEY" -c user.name=test -c user.email=test@example.invalid commit -qm "no key"
mkdir -p "$WORK/nokey-out"
if out="$("$NOKEY/scripts/build/build-keyring.sh" "$WORK/nokey-out" 2>&1)"; then
	no "an armoured file carrying no public key refuses to build"
else
	ok "an armoured file carrying no public key refuses to build"
fi
if printf '%s' "$out" | grep -q 'keyring contains no usable key'; then
	ok "and it is refused for the missing key, not something else"
else
	no "and it is refused for the missing key, not something else ($(printf '%s' "$out" | tail -n 1))"
fi
if [ ! -e "$WORK/nokey-out/glyndor-archive-keyring.deb" ]; then
	ok "and no package was written"
else
	no "and no package was written"
fi

# --- hostile inputs ------------------------------------------------------------

# expect <description> <condition command...>: ok when the command succeeds.
expect() {
	local description="$1"; shift
	if "$@"; then ok "$description"; else no "$description"; fi
}

# A throwaway copy of the fixture repository with one input changed, built.
variant() { # $1=name  $2=shell snippet run inside the copy, before the commit
	local d="$WORK/v-$1"
	rm -rf "$d"
	cp -r "$REPO" "$d"
	( cd "$d" && eval "$2" && git add -A \
		&& git -c user.name=test -c user.email=test@example.invalid commit -qm "variant $1" )
	mkdir -p "$WORK/v-$1-out"
	rc=0
	out="$("$d/scripts/build/build-keyring.sh" "$WORK/v-$1-out" 2>&1)" || rc=$?
}

# keyring/version goes into the control file as it is.
variant multiline-version "printf '1.0\nDepends: evil\n' > keyring/version"
expect "a version file with a second line is refused" [ "$rc" -ne 0 ]
expect "and the error says why" grep -q 'not a single Debian upstream version' <<<"$out"
variant empty-version ": > keyring/version"
expect "an empty version file is refused" [ "$rc" -ne 0 ]

# A secret key pasted next to the public one is copied by `gpg --dearmor`.
sk_home="$WORK/sk-gnupg"; mkdir -p "$sk_home"; chmod 700 "$sk_home"
GNUPGHOME="$sk_home" gpg --batch --quiet --passphrase '' --quick-generate-key "secret test <secret@example.invalid>" ed25519 sign never 2>/dev/null
variant secret-key "GNUPGHOME='$sk_home' gpg --armor --export >> keyring/glyndor-apt-key.asc; GNUPGHOME='$sk_home' gpg --armor --export-secret-keys >> keyring/glyndor-apt-key.asc"
expect "a keyring input carrying a secret key is refused" [ "$rc" -ne 0 ]
expect "and the error names the secret key" grep -q 'SECRET key' <<<"$out"
expect "and no package was written" test ! -e "$WORK/v-secret-key-out/glyndor-archive-keyring.deb"

# The same refusal when gpg is still writing its listing as the grep matches.
# The stub prints a public record, a secret record, then 20,000 more lines, so
# the grep that stops at the secret record leaves gpg writing into a closed
# pipe. Under pipefail the old pipeline reported that as "no secret key" and
# packaged the key; the refusal must hold whatever the timing. Everything but
# --show-keys goes to the real gpg, so the dearmor step is the real one.
long="$WORK/long"; rm -rf "$long"; cp -r "$REPO" "$long"
stub_dir="$WORK/gpg-stub"; mkdir -p "$stub_dir"
real_gpg="$(command -v gpg)"
cat > "$stub_dir/gpg" <<EOF
#!/usr/bin/env bash
case " \$* " in
	*" --show-keys "*)
		printf '%s\n' 'pub:-:255:22:0000000000000001:1700000000:::::::::::ed25519:::0:'
		printf '%s\n' 'sec:-:255:22:0000000000000001:1700000000:::::::::::ed25519:::0:'
		for i in \$(seq 1 20000); do
			printf '%s\n' 'uid:-::::1700000000::0000000000000000000000000000000000000000::filler <filler@example.invalid>::::::::::0:'
		done
		;;
	*) exec "$real_gpg" "\$@" ;;
esac
EOF
chmod +x "$stub_dir/gpg"
mkdir -p "$WORK/long-out"
rc=0
out="$(PATH="$stub_dir:$PATH" "$long/scripts/build/build-keyring.sh" "$WORK/long-out" 2>&1)" || rc=$?
expect "a keyring whose listing outlasts the grep that finds its secret key is refused" [ "$rc" -ne 0 ]
expect "and the error names the secret key, not a closed pipe" grep -q 'SECRET key' <<<"$out"
expect "and no package was written for it" test ! -e "$WORK/long-out/glyndor-archive-keyring.deb"

# The version has to grow with the commits whatever zone their author is in.
# 01:00 at +0200 is 23:00 UTC the day before; 00:30 at +0000 is later.
tz="$WORK/tz"; rm -rf "$tz"; cp -r "$REPO" "$tz"
git -C "$tz" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m base
echo "# one" >> "$tz/keyring/glyndor.sources"
git -C "$tz" add -A
GIT_COMMITTER_DATE="2026-10-02T01:00:00+0200" GIT_AUTHOR_DATE="2026-10-02T01:00:00+0200" \
	git -C "$tz" -c user.name=test -c user.email=test@example.invalid commit -qm early
mkdir -p "$WORK/tz-a"; "$tz/scripts/build/build-keyring.sh" "$WORK/tz-a" >/dev/null
echo "# two" >> "$tz/keyring/glyndor.sources"
git -C "$tz" add -A
GIT_COMMITTER_DATE="2026-10-02T00:30:00+0000" GIT_AUTHOR_DATE="2026-10-02T00:30:00+0000" \
	git -C "$tz" -c user.name=test -c user.email=test@example.invalid commit -qm late
mkdir -p "$WORK/tz-b"; "$tz/scripts/build/build-keyring.sh" "$WORK/tz-b" >/dev/null
va="$(dpkg-deb --field "$WORK/tz-a/glyndor-archive-keyring.deb" Version)"
vb="$(dpkg-deb --field "$WORK/tz-b/glyndor-archive-keyring.deb" Version)"
if dpkg --compare-versions "$vb" gt "$va"; then
	ok "a later commit made from another time zone gets a greater version ($va < $vb)"
else
	no "a later commit made from another time zone gets a greater version ($va vs $vb)"
fi

# Every file that goes into the package moves the version when it changes. The
# timer units and the maintainer scripts were once missing from the list the
# date is taken from, so a change to them shipped under an unchanged version.
n=0
for input in glyndor-upgrade glyndor-upgrade.service glyndor-upgrade.timer maintainer-postinst maintainer-prerm maintainer-postrm; do
	n=$((n + 1))
	day="0$n"
	d="$WORK/in-$n"; rm -rf "$d"; cp -r "$REPO" "$d"
	echo "# changed" >> "$d/keyring/upgrade/$input"
	git -C "$d" add -A
	GIT_COMMITTER_DATE="2031-01-${day}T12:00:00+0000" GIT_AUTHOR_DATE="2031-01-${day}T12:00:00+0000" \
		git -C "$d" -c user.name=test -c user.email=test@example.invalid commit -qm "touch $input"
	mkdir -p "$WORK/in-$n-out"; "$d/scripts/build/build-keyring.sh" "$WORK/in-$n-out" >/dev/null
	version="$(dpkg-deb --field "$WORK/in-$n-out/glyndor-archive-keyring.deb" Version)"
	expect "a change to keyring/upgrade/$input moves the package version" \
		test "${version#*+pkg}" = "203101${day}120000"
done

# --- A packaged input that is not there is refused by name ----------------------
# The version is derived from the change dates of these files; one that is absent would drop out of the date, and the
# version would go on as if it had never changed.
mv "$REPO/keyring/glyndor.sources" "$WORK/sources.away"
rc=0; mkdir -p "$WORK/missing-out"; "$BUILD" "$WORK/missing-out" >"$WORK/missing.out" 2>&1 || rc=$?
mv "$WORK/sources.away" "$REPO/keyring/glyndor.sources"
expect "a missing packaged input fails the build" test "$rc" -eq 1
expect "and the error names the input" grep -q 'missing build input: keyring/glyndor.sources' "$WORK/missing.out"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
