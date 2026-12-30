#!/usr/bin/env bash
# The additional packages a product's release carries, declared in extra-packages.txt, beside this file, as
# "<product>=<package>:<arch>" entries. publish.yml and the recovery (republish-previous.sh) read the list here, so
# both refuse the same entries. An extra is downloaded into debs/<package>, never into the product's directory: each
# directory is verified against the one package name it is called after. Sourced, not run.

EXTRA_PACKAGES_FILE="${BASH_SOURCE[0]%.sh}.txt"

# parse_extra_packages <products> <architectures>: fills EXTRA_ENTRIES with "<product> <package> <arch>", or
# refuses the whole list. A list that cannot be read is refused, never taken as an empty one. <products> is PRODUCTS, "<name>" or "<name>:<arch>,<arch>" entries.
parse_extra_packages() {
	local LC_ALL=C
	local products="$1" architectures="$2"
	local list line
	local -a entries=() names=()
	local entry spec product package arch prior other_product other_package other_arch
	local shape='^([a-z0-9][a-z0-9+.-]*)=([a-z0-9][a-z0-9+.-]+):([a-z0-9]+)$'
	EXTRA_ENTRIES=()
	if [ ! -f "$EXTRA_PACKAGES_FILE" ] || ! list="$(cat -- "$EXTRA_PACKAGES_FILE")"; then
		echo "::error::cannot read $EXTRA_PACKAGES_FILE, the list of additional packages; refusing to go on without it"
		return 1
	fi
	line=$'(^|\n)[[:blank:]]*#[^\n]*'
	while [[ "$list" =~ $line ]]; do
		list="${list/"${BASH_REMATCH[0]}"/"${BASH_REMATCH[1]}"}"
	done
	# read, not an unquoted expansion: an entry is never taken as a glob.
	read -r -d '' -a entries <<< "$list" || true
	for spec in $products; do
		names+=("${spec%%:*}")
	done
	for entry in "${entries[@]}"; do
		if ! [[ "$entry" =~ $shape ]]; then
			echo "::error::extra-packages.txt entry '$entry' is not <product>=<package>:<arch>"
			return 1
		fi
		product="${BASH_REMATCH[1]}"
		package="${BASH_REMATCH[2]}"
		arch="${BASH_REMATCH[3]}"
		case " ${names[*]} " in
			*" $product "*) ;;
			*)
				echo "::error::extra-packages.txt entry '$entry' names a product that is not in PRODUCTS (${names[*]})"
				return 1
				;;
		esac
		case " $architectures all " in
			*" $arch "*) ;;
			*)
				echo "::error::extra-packages.txt entry '$entry' declares architecture $arch, which is not in ARCHITECTURES ($architectures) or all"
				return 1
				;;
		esac
		case "$package" in
			"$product"-?*) ;;
			*)
				echo "::error::extra-packages.txt entry '$entry': an extra of $product must be named $product-<something>"
				return 1
				;;
		esac
		case " ${names[*]} " in
			*" $package "*)
				echo "::error::extra-packages.txt entry '$entry' carries the name of a product in PRODUCTS"
				return 1
				;;
		esac
		for prior in "${EXTRA_ENTRIES[@]}"; do
			read -r other_product other_package other_arch <<< "$prior"
			[ "$other_package" = "$package" ] || continue
			if [ "$other_product" != "$product" ]; then
				echo "::error::extra-packages.txt declares $package for both $other_product and $product"
				return 1
			fi
			if [ "$other_arch" = "$arch" ] || [ "$other_arch" = all ] || [ "$arch" = all ]; then
				echo "::error::extra-packages.txt declares $package more than once for the same architecture"
				return 1
			fi
		done
		EXTRA_ENTRIES+=("$product $package $arch")
	done
}

# is_extra_asset <product> <version> <asset-name>: whether the name is a declared extra of this product at this
# version, so the product's own selection by architecture suffix leaves it to download_extra_packages.
is_extra_asset() {
	local entry product package arch
	for entry in "${EXTRA_ENTRIES[@]}"; do
		read -r product package arch <<< "$entry"
		[ "$product" = "$1" ] || continue
		case "$3" in
			"${package}_$2_${arch}.deb" | "${package}_$2_${arch}.deb.sig" | "${package}_$2_${arch}.deb.mldsa65.sig")
				return 0
				;;
		esac
	done
	return 1
}

# download_extra_packages <product> <tag> <assets>: every extra declared for the product, from the tag the product was
# pinned to, by its exact name. <assets> is the "<size> <name>" listing whose sizes the caller has already capped;
# MAX_DEB_BYTES and MAX_SIG_BYTES come from asset-caps.sh and are checked again on what arrived.
download_extra_packages() {
	local product="$1" tag="$2" assets="$3"
	local version="${tag#v}"
	local entry owner package arch deb name dir file cap bytes has_deb has_sig has_pq
	local -a patterns
	for entry in "${EXTRA_ENTRIES[@]}"; do
		read -r owner package arch <<< "$entry"
		[ "$owner" = "$product" ] || continue
		# The tag becomes part of a file name and of a --pattern glob.
		case "$version" in
			'' | *[!A-Za-z0-9.+~-]*)
				echo "::error::Glyndor/$product's tag $tag does not give a version usable in a file name"
				return 1
				;;
		esac
		deb="${package}_${version}_${arch}.deb"
		has_deb=''
		has_sig=''
		has_pq=''
		while IFS=' ' read -r _ name; do
			case "$name" in
				"$deb") has_deb=1 ;;
				"$deb.sig") has_sig=1 ;;
				"$deb.mldsa65.sig") has_pq=1 ;;
			esac
		done <<< "$assets"
		if [ -z "$has_deb" ] || [ -z "$has_sig" ]; then
			echo "::error::Glyndor/$product's $tag release does not carry $deb and $deb.sig, declared in extra-packages.txt; refusing to publish an archive without it"
			return 1
		fi
		dir="debs/$package"
		mkdir -p "$dir"
		patterns=(--pattern "$deb" --pattern "$deb.sig")
		[ -z "$has_pq" ] || patterns+=(--pattern "$deb.mldsa65.sig")
		if ! gh release download "$tag" --repo "Glyndor/$product" "${patterns[@]}" --dir "$dir" --clobber; then
			echo "::error::could not download $deb (+.sig) of Glyndor/$product's $tag release; refusing to publish an archive without it"
			return 1
		fi
		if [ ! -f "$dir/$deb" ] || [ ! -f "$dir/$deb.sig" ]; then
			echo "::error::Glyndor/$product's $tag download did not deliver $deb and $deb.sig"
			return 1
		fi
		for file in "$dir/$deb" "$dir/$deb.sig" "$dir/$deb.mldsa65.sig"; do
			[ -f "$file" ] || continue
			case "$file" in
				*.sig) cap="$MAX_SIG_BYTES" ;;
				*) cap="$MAX_DEB_BYTES" ;;
			esac
			bytes="$(stat -c%s "$file")"
			if [ "$bytes" -gt "$cap" ]; then
				echo "::error::$file is $bytes bytes, over the ${cap}-byte cap"
				return 1
			fi
		done
		echo "downloaded $deb, an extra package of $product"
	done
}
