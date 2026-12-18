#!/usr/bin/env bash
# Check that `lye check --cache DIR ROOT` reports the same findings cold, warm and warm again.
#
#     tools/cache-parity.sh [--cache DIR] [--cold-output FILE] ROOT...
#
# With no ROOT the checker runs over this repository. The cache is fresh for each root, so the
# first run is cold and the two after it read every entry the first one wrote. `--cache` reuses a
# cache a CI step already made cold; `--cold-output` takes that run's output instead of running
# the cold pass again (both apply to the first root only). A sorted diff makes the comparison
# independent of the order files were reported in; exit status is 1 on any difference, on a Lua
# error, or on a missing-module finding inside this repository (a CI run without its dependency
# links must not pass vacuously).

set -uo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
LSP="$ROOT/packages/lye-lsp"
cacheDir=""
coldOutput=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		--cache) cacheDir=${2:-}; shift 2 ;;
		--cold-output) coldOutput=${2:-}; shift 2 ;;
		--) shift; break ;;
		-*) echo "cache-parity: unknown option $1" >&2; exit 2 ;;
		*) break ;;
	esac
done
if [ "$#" -eq 0 ]; then
	set -- "$ROOT"
	# The sibling lde checkout is a second real project (its packages and tests exercise the
	# cache paths lye itself does not). CI has no sibling and checks only this repository.
	sibling=$(cd -- "$ROOT/.." 2>/dev/null && pwd -P)/lde
	if [ -d "$sibling" ]; then set -- "$ROOT" "$sibling"; fi
fi

status=0
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A module this repository declares but the run did not find means its dependency links are
# missing: the parities below would be comparing a vacuously broken tree.
checkMissingModules() {
	local root=$1 out=$2
	local absolute
	absolute=$(cd -- "$root" 2>/dev/null && pwd -P) || absolute=$root
	case "$absolute/" in
		"$ROOT"/*) ;;
		*) return ;;
	esac
	local names name rel found
	names=$(grep -oE "module \`[^\`]+\` is not found" "$out" | sed -E 's/^module \`(.*)\` is not found$/\1/' | LC_ALL=C sort -u)
	for name in $names; do
		rel=${name//./\/}
		found=$(find "$ROOT/packages" -maxdepth 4 \( -path "*/src/$rel.lua" -o -path "*/src/$rel/init.lua" \
			-o -path "*/target/$rel.lua" -o -path "*/target/$rel/init.lua" \) -print -quit 2>/dev/null)
		if [ -z "$found" ]; then continue; fi
		local lines
		lines=$(grep -F "module \`$name\` is not found" "$out" | grep -v "/fixtures/" | grep -v "/corpus/" | head -3)
		if [ -n "$lines" ]; then
			echo "cache-parity: $root cannot resolve $name, which is in this tree:" >&2
			printf '%s\n' "$lines" >&2
			status=1
		fi
	done
}

# A run that crashed is a failure of its own, whoever else agrees with it.
checkCrash() {
	local out=$1
	if grep -qE "attempt to |stack traceback|^lye: .*cannot read" "$out"; then
		echo "cache-parity: a run crashed or could not read a file: $out" >&2
		grep -nE "attempt to |stack traceback" "$out" | head -5 >&2
		status=1
	fi
}

compare() {
	local root=$1 left=$2 right=$3
	if ! diff -q <(LC_ALL=C sort "$left") <(LC_ALL=C sort "$right") >/dev/null; then
		echo "cache-parity: $root: $left and $right differ" >&2
		diff -u <(LC_ALL=C sort "$left") <(LC_ALL=C sort "$right") | head -40 >&2
		status=1
	fi
}

for root in "$@"; do
	name=$(basename -- "$root")
	localCache=""
	if [ -n "$cacheDir" ]; then localCache=$cacheDir; cacheDir=""; fi
	cache=${localCache:-"$work/$name.cache"}
	mkdir -p -- "$cache"
	for run in cold warm warm-again; do
		out="$work/$name-$run.out"
		if [ "$run" = "cold" ] && [ -n "$coldOutput" ]; then
			cp -- "$coldOutput" "$out"
			coldOutput=""
		else
			lde run -C "$LSP" src/main.lua -- check --cache "$cache" "$root" >"$out" 2>&1
		fi
		checkCrash "$out"
		checkMissingModules "$root" "$out"
	done
	compare "$root" "$work/$name-cold.out" "$work/$name-warm.out"
	compare "$root" "$work/$name-warm.out" "$work/$name-warm-again.out"
	# The cache replays one order; the report must not depend on the order the bodies ran in.
	# Two cold runs, one process each and one per worker, are the same findings.
	for jobs in 1 8; do
		out="$work/$name-cold-j$jobs.out"
		rm -rf "$work/$name-j$jobs.cache"
		mkdir -p "$work/$name-j$jobs.cache"
		lde run -C "$LSP" src/main.lua -- check --jobs "$jobs" --cache "$work/$name-j$jobs.cache" "$root" >"$out" 2>&1
		checkCrash "$out"
		checkMissingModules "$root" "$out"
	done
	compare "$root" "$work/$name-cold-j1.out" "$work/$name-cold-j8.out"
done

if [ "$status" -eq 0 ]; then echo "cache-parity: identical"; fi
exit "$status"
