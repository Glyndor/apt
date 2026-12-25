#!/usr/bin/env bash
# Parsers of the index files that the keep step and the recovery both read. Sourced, not run: the keep step writes
# served-index.tsv with packages_of, and republish-previous.sh derives its rows from the same function, so the
# two cannot disagree on a line. Fields are TAB-separated: product, version, arch, pool path, sha256, size.
# index_listed <listing> <dist>: 0 when a bucket listing (aws s3api list-objects-v2, JSON) names dists/<dist>/InRelease.
# It is how the keep step and the recovery tell an absent InRelease from one that cannot be read.
# declared_files <verified-index-body>
# Emits "<sha256> <size> <path>" for every entry in the index's SHA256 section.
# Copied from scripts/verify/verify-published.sh, which keeps the same awk.
index_listed() {
	case "$1" in
		*'"Key": "dists/'"$2"'/InRelease"'*) return 0 ;;
		*) return 1 ;;
	esac
}

# verify_kept_index <previous-dir> <pubkey> <work>: the kept index of a publication, verified with the archive key in
# <pubkey>, the key of this tree. Its InRelease must verify; every file it declares must be kept, with the size and
# sha256 it gives; its own sha256 must be the one <previous-dir>/served-inrelease.sha256 names; and the rows of its
# signed Packages files are written, sorted, to <work>/rows-sorted, in the fields packages_of gives. Sets
# kept_inrelease_sha. A refusal is the caller's fail, so the caller defines fail. Scratch: <work>/gnupg, kept-Release,
# kept-declared and derived.
verify_kept_index() {
	local previous="$1" pubkey="$2" work="$3" kept want path sum size got_size
	kept="$previous/dists/stable"
	[ -f "$kept/InRelease" ] || fail "the kept index has no InRelease"
	mkdir -m 700 "$work/gnupg"
	GNUPGHOME="$work/gnupg" gpg --batch --quiet --import "$pubkey" \
		|| fail "could not import the archive public key from $pubkey"
	GNUPGHOME="$work/gnupg" gpgv --keyring "$work/gnupg/pubring.kbx" --quiet --output "$work/kept-Release" "$kept/InRelease" \
		|| fail "the kept index does not verify against the archive key"
	declared_files "$work/kept-Release" > "$work/kept-declared"
	while read -r sum size path <&3; do
		case "$path" in
			/* | . | .. | ./* | ../* | */. | */.. | */./* | */../* | *//*)
				fail "the kept index declares a path that is not a plain relative path: $path" ;;
		esac
		case "/$path" in
			*[!A-Za-z0-9._/+~-]* | */.* | */-*)
				fail "the kept index declares a path with unexpected characters or a component that starts with a dot or a dash: $path" ;;
		esac
		[ -f "$kept/$path" ] || fail "the kept index declares $path, which is not kept"
		got_size="$(stat -c%s "$kept/$path")"
		[ "$got_size" = "$size" ] && [ "$(kept_sha256 "$kept/$path")" = "$sum" ] \
			|| fail "the kept copy of $path is not what the kept index declares"
	done 3< "$work/kept-declared"
	kept_inrelease_sha="$(kept_sha256 "$kept/InRelease")"
	want="$(cat "$previous/served-inrelease.sha256")" || fail "could not read $previous/served-inrelease.sha256"
	[ "$kept_inrelease_sha" = "$want" ] \
		|| fail "the kept index is not the one its served-inrelease.sha256 names"
	: > "$work/derived"
	while read -r sum size path <&3; do
		case "${path##*/}" in
			Packages) packages_of "$kept/$path" >> "$work/derived" || fail "could not read the kept Packages $path" ;;
		esac
	done 3< "$work/kept-declared"
	LC_ALL=C sort -u "$work/derived" > "$work/rows-sorted"
}
kept_sha256() {
	local sum
	sum="$(sha256sum "$1")"
	echo "${sum%% *}"
}
declared_files() {
	awk '
		/^SHA256:/ { in_section = 1; next }
		/^[^[:space:]]/ { in_section = 0 }
		in_section && NF == 3 { print $1, $2, $3 }
	' "$1"
}

packages_of() {
	awk '
		BEGIN { OFS = "\t" }
		function error(text) { print "::error::" text > "/dev/stderr"; bad = 1 }
		function flush() {
			if (pkg == "" && (version != "" || arch != "" || filename != "" || size != "" || hash != "")) {
				error("a Packages stanza has fields but no Package line")
			} else if (pkg != "") {
				if (version == "" || arch == "" || filename == "" || size == "" || hash == "") {
					error("the Packages stanza for " pkg " lacks Version, Architecture, Filename, Size or SHA256")
				} else print pkg, version, arch, filename, hash, size
			}
			pkg = ""; version = ""; arch = ""; filename = ""; size = ""; hash = ""
		}
		function once(have, field) {
			if (have != "") error("the Packages stanza for " pkg " repeats " field)
		}
		/^Package:/ { flush(); pkg = $2 }
		/^Version:/ { once(version, "Version"); version = $2 }
		/^Architecture:/ { once(arch, "Architecture"); arch = $2 }
		/^Filename:/ { once(filename, "Filename"); filename = $2 }
		/^Size:/ { once(size, "Size"); size = $2 }
		/^SHA256:/ { once(hash, "SHA256"); hash = $2 }
		/^[[:space:]]*$/ { flush() }
		END { flush(); exit bad }
	' "$1"
}

# The two shapes a removed path can have, and no other: install/<name>, as installers have always been, and
# pool/<component>/<prefix>/<source>/<file>.deb, the layout reprepro gives the pool. A name is made of the characters
# Debian file names use, and no segment starts with a dot or a dash. A control character, an absolute path, a path
# that ends in a slash (an empty file name) and any '..' are refused whatever the shape.
pruned_path_ok() { # $1=path -> 0 when it has one of the two shapes
	local p="$1" pool_re='^pool/[A-Za-z0-9][A-Za-z0-9+~_.-]*/[A-Za-z0-9][A-Za-z0-9+~_.-]*/[A-Za-z0-9][A-Za-z0-9+~_.-]*/[A-Za-z0-9][A-Za-z0-9+~_.-]*\.deb$'
	if [[ "$p" == *[[:cntrl:]]* || "$p" == /* || "$p" == */ || "$p" == *..* ]]; then
		return 1
	fi
	case "$p" in
		install/?*) return 0 ;;
	esac
	[[ "$p" =~ $pool_re ]]
}

# The spellings a removed path is requested under. The edge keeps a separate copy for each spelling of an escaped name:
# measured on the live archive, a package whose name held '+' was three copies, as written, with '%2B' and with '%2b'. apt 3.2
# asks for the lower-case escapes, and another client may mix the two cases, so every '+' and every '~' of a path is spelled on
# its own: as written, in upper case or in lower case. A name with neither is one spelling, a name with one of them three, and
# a name with both nine. The path is in the form the purge writes it: '+' and '~' as they are, every other character escaped.
path_spellings() { # $1=path -> its spellings, one per line, sorted and without repeats
	local plus tilde spelled
	for plus in '+' '%2B' '%2b'; do
		for tilde in '~' '%7E' '%7e'; do
			spelled="${1//"+"/$plus}"
			spelled="${spelled//"~"/$tilde}"
			printf '%s\n' "$spelled"
		done
	done | LC_ALL=C sort -u
}
