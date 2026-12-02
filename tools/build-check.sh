#!/bin/bash
# Build modules/ against one or more kernel header trees and summarize.
#
#   tools/build-check.sh                      # running kernel
#   tools/build-check.sh /path/hdrs[:gcc-11] ... # explicit trees (+ optional CC)
#
# Set KERNWARNFLAGS= to triage without -Werror.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOD="$ROOT/modules"
[ $# -eq 0 ] && set -- "/lib/modules/$(uname -r)/build"
rc=0
for spec in "$@"; do
	kdir="${spec%%:*}"; cc=""; [ "$spec" != "$kdir" ] && cc="CC=${spec#*:}"
	log="$(mktemp -t vca-build.XXXX.log)"
	make -C "$kdir" M="$MOD" $cc VCA_CARD_ARCH=l1om \
		KERNWARNFLAGS="${KERNWARNFLAGS--Werror}" -j"$(nproc)" -k modules >"$log" 2>&1
	r=$?
	nerr=$(grep -c 'error:' "$log"); nwarn=$(grep -c 'warning:' "$log" | tr -d ' ')
	nwarn=$((nwarn - $(grep -c 'compiler differs' "$log")))
	nko=$(find "$MOD" -name '*.ko' | wc -l)
	echo "== $(basename "$kdir") $cc: exit=$r errors=$nerr warnings=$nwarn ko=$nko log=$log"
	grep -E 'error:|warning:|WARNING:' "$log" | grep -v 'compiler differs' | sed "s#$MOD/##" | sort -u | head -60
	[ $r -ne 0 ] && rc=1
	make -C "$kdir" M="$MOD" clean >/dev/null 2>&1 || true
done
exit $rc
