#!/usr/bin/env bash
# The byte caps of the release assets this archive takes: a .deb of at most 300 MB and a signature of at most 4096
# bytes (the ML-DSA-65 signature of 3309 bytes is under it). publish.yml and the recovery (republish-previous.sh) read
# them from here, before a transfer and after it. Sourced, not run.
MAX_DEB_BYTES=$((300 * 1024 * 1024))
MAX_SIG_BYTES=4096

# cap_for <asset-name>: the cap of a release asset, or 0 for a name this archive takes no asset of.
cap_for() {
	case "$1" in
		*.deb) echo "$MAX_DEB_BYTES" ;;
		*.sig) echo "$MAX_SIG_BYTES" ;;
		*) echo 0 ;;
	esac
}
