#!/usr/bin/env bash
# Refresh every packages/*/target/<dep> that vendored a workspace package.
#
# lde links a path dependency's src/ into target/<alias> when it has no build.lua,
# and materializes a copy of the dependency's build output when it does. Those
# copies are not refreshed by `lde run` when the dependency's src/ moves on, and
# a copy left behind in a package lde does not manage (no lde.json) never gets
# refreshed at all. This tool makes every target entry current:
#
#   * a symlink already pointing at packages/<dep>/src is left alone;
#   * a wrong symlink is repointed at packages/<dep>/src;
#   * a plain copy is re-copied from packages/<dep>/src;
#   * a build.lua dependency is rebuilt through lde in its own package, then its
#     output (defs.lua / prelude.lua plus the build stamp) is copied into the
#     consumer's target. lye-prelude's snapshot is also rebuilt when the built
#     lye-defs output or any lye-signature source is newer than it, because lde's
#     stamp does not track those inputs.
#
# Only target/ directories are written. --check reports drift without writing
# anything and exits 1 if there is any.
#
#     tools/sync-targets.sh [--check]

set -uo pipefail
shopt -s nullglob

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd -- "$ROOT" || exit 1

MODE=sync
case "${1:-}" in
	"") ;;
	--check) MODE=check ;;
	--help | -h)
		sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	*)
		printf 'usage: %s [--check]\n' "$0" >&2
		exit 2
		;;
esac

declare -A IS_PACKAGE=()
for dir in packages/*/; do
	name=${dir#packages/}
	IS_PACKAGE[${name%/}]=1
done

fail=0
actions=0

warn() { printf 'sync-targets: %s\n' "$*" >&2; }

# Canonical absolute path of a package's src (the target lde links to).
src_abs() {
	local dir=packages/$1/src
	if [ -d "$dir" ]; then (cd -- "$dir" && pwd -P); else printf '%s' "$ROOT/$dir"; fi
}

# Whether a build.lua package's output dir matches its current inputs, using the
# same size/mtime comparison lde's build stamp performs first (a metadata
# difference only makes this conservative: lde re-hashes content and may noop).
stamp_current() {
	local dest=$1 dep=$2 stamp=$1/.lde-build-stamp
	[ -f "$stamp" ] || return 1
	[ "$(jq -r '.version // empty' "$stamp" 2>/dev/null)" = 2 ] || return 1
	[ "$(jq -r '.target // ""' "$stamp" 2>/dev/null)" = "" ] || return 1

	local expected actual
	expected=$(
		cd -- "packages/$dep" || exit 1
		{
			find src -type f -print
			printf '%s\n' lde.json build.lua
		} | sort
	) || return 1
	actual=$(jq -r '.files | keys[]' "$stamp" 2>/dev/null | sort) || return 1
	[ "$expected" = "$actual" ] || return 1

	local rel size mtime stored
	while IFS= read -r rel; do
		[ -f "packages/$dep/$rel" ] || return 1
		size=$(stat -c '%s' -- "packages/$dep/$rel") || return 1
		mtime=$(stat -c '%Y' -- "packages/$dep/$rel") || return 1
		stored=$(jq -r --arg k "$rel" '.files[$k] | "\(.size) \(.mtime | floor)"' "$stamp") || return 1
		[ "$stored" = "$size $mtime" ] || return 1
	done <<<"$expected"
	return 0
}

build_output() {
	case "$1" in
		lye-defs) printf 'defs.lua' ;;
		lye-prelude) printf 'prelude.lua' ;;
		*) printf '' ;;
	esac
}

canonical_current() {
	local dep=$1 output
	local dest=packages/$dep/target/$dep
	[ -d "$dest" ] && [ ! -L "$dest" ] || return 1
	output=$(build_output "$dep")
	if [ -n "$output" ] && [ ! -f "$dest/$output" ]; then return 1; fi
	stamp_current "$dest" "$dep"
}

# Rebuild packages/<dep>/target/<dep> through lde when its stamp is stale or the
# output is missing. force=1 removes the stamp first so the build always runs.
ensure_canonical() {
	local dep=$1 force=${2:-0}
	local dest=packages/$dep/target/$dep
	[ -f "packages/$dep/build.lua" ] || return 0
	if [ "$force" = 0 ] && canonical_current "$dep"; then return 0; fi
	if [ "$MODE" = check ]; then
		printf 'stale: %s (build output)\n' "$dest"
		fail=1
		return 0
	fi
	if [ ! -f "packages/$dep/lde.json" ]; then
		warn "cannot rebuild $dest: packages/$dep has no lde.json"
		fail=1
		return 0
	fi
	# Drop the stamp so lde always runs the build. A metadata-only mismatch (a
	# touched but unchanged file) would otherwise re-hash, noop, and leave the
	# stale stamp in place, making this tool report the same drift every run.
	rm -f -- "$dest/.lde-build-stamp"
	printf 'rebuilding: %s (lde sync --locked)\n' "$dest"
	local output
	if ! output=$(cd -- "packages/$dep" && lde sync --locked 2>&1); then
		printf '%s\n' "$output" >&2
		warn "lde sync failed in packages/$dep"
		fail=1
		return 0
	fi
	actions=$((actions + 1))
	if ! canonical_current "$dep"; then
		warn "$dest is still stale after lde sync"
		fail=1
	fi
}

# True when lye-prelude's generated snapshot predates an input lde's stamp does
# not watch: the built lye-defs text, or any lye-signature source the snapshot
# builder loads.
prelude_needs_regen() {
	local out=packages/lye-prelude/target/lye-prelude/prelude.lua
	[ -f "$out" ] || return 0
	[ packages/lye-defs/target/lye-defs/defs.lua -nt "$out" ] && return 0
	if [ -d packages/lye-signature/src ] &&
		[ -n "$(find packages/lye-signature/src -type f -newer "$out" -print -quit)" ]; then
		return 0
	fi
	return 1
}

# Make dest an exact mirror of src. Leaves dest untouched when already equal.
mirror_tree() {
	local src=$1 dest=$2 label=$3
	if [ -d "$dest" ] && [ ! -L "$dest" ] && diff -qr -- "$src" "$dest" >/dev/null 2>&1; then
		return 0
	fi
	if [ "$MODE" = check ]; then
		printf 'stale: %s (differs from %s)\n' "$label" "${src#"$ROOT"/}"
		fail=1
		return 0
	fi
	if [ -L "$dest" ] || [ -f "$dest" ]; then rm -f -- "$dest"; fi
	mkdir -p -- "$dest"
	rsync -a --delete -- "$src/" "$dest/"
	printf 'refreshed: %s (from %s)\n' "$label" "${src#"$ROOT"/}"
	actions=$((actions + 1))
}

# Point dest at want, replacing a wrong or dangling link atomically.
ensure_link() {
	local want=$1 dest=$2 label=$3
	if [ -L "$dest" ] && [ "$(readlink -f -- "$dest" 2>/dev/null || true)" = "$want" ]; then
		return 0
	fi
	if [ "$MODE" = check ]; then
		printf 'stale: %s (not a link to %s)\n' "$label" "${want#"$ROOT"/}"
		fail=1
		return 0
	fi
	local tmp=${dest}.sync.$$
	rm -f -- "$tmp"
	ln -s -- "$want" "$tmp"
	mv -Tf -- "$tmp" "$dest"
	printf 'relinked: %s -> %s\n' "$label" "${want#"$ROOT"/}"
	actions=$((actions + 1))
}

# Make one target/<dep> entry current. Build.lua deps mirror their canonical
# build output; everything else mirrors src (or stays a link to it).
sync_entry() {
	local dest=$1 dep=$2
	local label=${dest#"$ROOT"/}
	if [ -f "packages/$dep/build.lua" ]; then
		local canon=$ROOT/packages/$dep/target/$dep
		if [ ! -e "$canon" ]; then
			warn "no build output at packages/$dep/target/$dep"
			fail=1
			return 0
		fi
		mirror_tree "$canon" "$dest" "$label"
	elif [ -L "$dest" ]; then
		ensure_link "$(src_abs "$dep")" "$dest" "$label"
	else
		mirror_tree "$ROOT/packages/$dep/src" "$dest" "$label"
	fi
}

# Build outputs first: lye-defs feeds lye-prelude, and the prelude snapshot feeds
# every package that depends on it.
ensure_canonical lye-defs

if [ "$MODE" = sync ] && [ -d packages/lye-prelude/target ]; then
	for dep in lye-defs lye-signature; do
		dest=packages/lye-prelude/target/$dep
		if [ -e "$dest" ] || [ -L "$dest" ]; then
			sync_entry "$ROOT/$dest" "$dep"
		fi
	done
fi

regen=0
if prelude_needs_regen; then regen=1; fi
ensure_canonical lye-prelude "$regen"
# A prelude regen also covers a canonical copy that only looks current by stamp.
if [ "$MODE" = check ] && [ "$regen" = 1 ] && canonical_current lye-prelude; then
	printf 'stale: packages/lye-prelude/target/lye-prelude (snapshot predates its inputs)\n'
	fail=1
fi

# Everything else, including copies in packages lde does not manage.
for tgt in packages/*/target; do
	[ -d "$tgt" ] || continue
	for dest in "$tgt"/*; do
		[ -e "$dest" ] || [ -L "$dest" ] || continue
		dep=${dest##*/}
		[ "${IS_PACKAGE[$dep]:-}" = 1 ] || continue
		sync_entry "$ROOT/$dest" "$dep"
	done
done

if [ "$MODE" = check ]; then
	if [ "$fail" != 0 ]; then
		printf 'sync-targets: drift found\n' >&2
		exit 1
	fi
	printf 'sync-targets: all workspace dependency targets are current\n'
else
	if [ "$actions" = 0 ]; then
		printf 'sync-targets: nothing to refresh\n'
	fi
	if [ "$fail" != 0 ]; then
		printf 'sync-targets: finished with errors\n' >&2
		exit 1
	fi
fi
