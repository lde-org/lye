#!/bin/sh
# Compile lye-lsp from a snapshot of this checkout, not from the checkout itself.
#
# `lde compile -C packages/lye-lsp` walks the package's source, and a checkout that
# has run the test suite has generated fixtures under packages/lye-lsp/target/ that
# are not valid sources. This copies the tracked working tree (local edits and new
# files included, ignored build output excluded) to a temporary directory and
# compiles there, leaving the caller's target/ untouched.

set -eu

usage() {
	cat <<'EOF'
usage: tools/compile.sh [--target <target>] [--outfile <path>] [--ensure-mingw] [--allow-no-threading]

  --target <target>   cross-compile for an lde release target
  --outfile <path>    where to write the binary (default: packages/lye-lsp/lye-lsp)
  --ensure-mingw      ask lde to install its Windows toolchain too
  --allow-no-threading  build even when the lde cannot export lde_preload

Run from anywhere in the repository. Local edits are compiled, but ignored files
such as target/ and .lye/ are not.
EOF
}

target=""
outfile=""
ensure_mingw=0
allow_no_threading=${LYE_ALLOW_NO_THREADING:-0}

while [ $# -gt 0 ]; do
	case "$1" in
		--target)
			[ $# -ge 2 ] || { echo "compile.sh: --target needs a value" >&2; exit 2; }
			target=$2
			shift 2
			;;
		--outfile)
			[ $# -ge 2 ] || { echo "compile.sh: --outfile needs a value" >&2; exit 2; }
			outfile=$2
			shift 2
			;;
		--ensure-mingw)
			ensure_mingw=1
			shift
			;;
		--allow-no-threading)
			allow_no_threading=1
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "compile.sh: unknown option: $1" >&2
			usage >&2
			exit 2
			;;
	esac
done

command -v lde >/dev/null 2>&1 || {
	echo "compile.sh: lde is not on PATH (https://lde.sh/docs/general/getting-started/installation)" >&2
	exit 1
}
command -v git >/dev/null 2>&1 || {
	echo "compile.sh: git is not on PATH" >&2
	exit 1
}

root=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "compile.sh: not inside a git checkout" >&2
	exit 1
}

if [ -z "$outfile" ]; then
	outfile=$root/packages/lye-lsp/lye-lsp
else
	case "$outfile" in
		/* | [A-Za-z]:*) ;;
		*) outfile=$PWD/$outfile ;;
	esac
fi
mkdir -p "$(dirname "$outfile")"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lye-compile.XXXXXX") || {
	echo "compile.sh: cannot create a temporary copy" >&2
	exit 1
}
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# GNU tar can ignore index entries deleted from the working tree; bsdtar (macOS)
# has no such option, but still archives the files that exist.
tar_ignore=
if tar --ignore-failed-read -cf /dev/null -T /dev/null 2>/dev/null; then
	tar_ignore=--ignore-failed-read
fi

(
	cd "$root"
	git ls-files -z --cached --others --exclude-standard |
		tar --null $tar_ignore -cf - -T - |
		tar -xf - -C "$tmp"
) || {
	echo "compile.sh: could not snapshot the working tree" >&2
	exit 1
}

# The copy is in TMPDIR, so relative path dependencies are rewritten against their original
# directories before lde reads them.
(
	cd "$root/packages/lye-lsp"
	lde run ../../tools/rewrite-paths.lua "$tmp" "$root"
)

# `--ensure-mingw` is a command of its own: lde installs the toolchain and
# returns, ignoring the rest of the line, so it cannot prefix `compile`.
if [ "$ensure_mingw" = 1 ]; then
	lde --ensure-mingw
fi

# A binary with no `lde_preload` export never starts the threading runtime: the lde that linked it
# did not write the sea export, so the result looks fine until a thread is used. Only ELF targets
# can be asked with `nm -D`, and a cross-compiled Windows, macOS or Android binary is not this
# script's to inspect.
check_preload() {
	case "${target:-host}" in
		windows-* | macos-* | android-*) return 0 ;;
	esac
	if [ -z "$target" ]; then
		case "$(uname -s)" in
			Linux | FreeBSD) ;;
			*) return 0 ;;
		esac
	fi
	if ! command -v nm >/dev/null 2>&1; then
		echo "compile.sh: nm is not on PATH, so the build cannot be checked for lde_preload" >&2
		return 1
	fi
	if ! nm -D "$1" 2>/dev/null | grep -q ' lde_preload$'; then
		if [ "$allow_no_threading" = 1 ]; then
			echo "compile.sh: warning: the binary does not export lde_preload; threading is off." >&2
			return 0
		fi
		echo "compile.sh: the built binary does not export lde_preload, so it has no threading" >&2
		echo "compile.sh: runtime. Install an lde with the sea export fix, or pass" >&2
		echo "compile.sh: --allow-no-threading to build without it." >&2
		return 1
	fi
}

(
	# lde does not treat a Windows drive path as absolute: it prepends its
	# working directory to both -C and --outfile. Work from the snapshot with
	# relative paths, then move the result to the caller's path.
	cd "$tmp"
	set -- compile -C packages/lye-lsp --outfile ../../lye-lsp
	[ -n "$target" ] && set -- "$@" --target "$target"

	lde "$@"
)

# The check runs before the move: a binary that failed it is thrown away with the snapshot rather
# than left where a caller would run it.
check_preload "$tmp/lye-lsp" || exit 1
mv "$tmp/lye-lsp" "$outfile"
