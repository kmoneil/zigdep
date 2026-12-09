#!/usr/bin/env bash
# `--zig X` judges code by the history zigdep embeds, reading the std of
# the zig on the PATH; `--zig-lib-dir _std/X` reads X's own std. On code
# that X compiles the two must agree: where they do not, one of them is
# wrong, as when the history kept a deprecation std took back (t54).
# This runs both over each release's own std, which that release
# compiles, and holds the findings that differ to the list committed in
# test/zig-vs-libdir.txt: a difference the list does not have, or one it
# has that is gone, fails.
#
#   scripts/zig-vs-libdir.sh [--update] [<version>...]
#
# The releases are the arguments, or each of tools/zig-versions.zon that
# tools/fetch-std put in _std/. --update rewrites the list (for the
# releases run) to what was found: read its diff before committing it.
#
# Compared: findings whose confidence is "exact", outside the `builtin`
# module. The two are made to differ in the rest:
# - an inferred finding reads a value's type from the std read, which is
#   the zig's in one and X's in the other;
# - --zig-lib-dir has no zig to write the builtin module.
#
# What the list holds, and why (each line is the release, `<` for --zig
# only or `>` for --zig-lib-dir only, and the finding):
# - io.Reader and io.fixedBufferStream, where `io` is bound to std.io,
#   --zig-lib-dir only: a name bound to a path the std read does not
#   have is not followed under --zig, as docs/zig-versions.md says
#   (decided in t65).
# - default initialization as a field's default in std's own source
#   (std/zig/AstRlAnnotate.zig, std/Build/Cache.zig), --zig-lib-dir only,
#   for 0.14.0 to 0.16.0: those releases mark it, and --zig-lib-dir is
#   right. --zig X says nothing of it for a release before 0.17, as the
#   overlay's usage entries are 0.17's (t79, which takes these lines out).
#
# Needs zig (the one that builds zigdep, whose std --zig reads), jq and
# _std/. Exit 0 when every release gives what the list holds, 1 when one
# does not, 2 when something needed is missing.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
list="$root/test/zig-vs-libdir.txt"
update=0
versions=()
for arg in "$@"; do
	case "$arg" in
	--update) update=1 ;;
	-*)
		echo "usage: scripts/zig-vs-libdir.sh [--update] [<version>...]" >&2
		exit 2
		;;
	*) versions+=("$arg") ;;
	esac
done

for tool in zig jq; do
	if ! command -v "$tool" >/dev/null; then
		echo "zig-vs-libdir: $tool is not on the PATH" >&2
		exit 2
	fi
done
if [ ${#versions[@]} -eq 0 ]; then
	while IFS= read -r version; do
		[ -d "$root/_std/$version/std" ] && versions+=("$version")
	done < <(sed -n 's/.*\.version = "\([^"]*\)".*/\1/p' "$root/tools/zig-versions.zon")
fi
if [ ${#versions[@]} -eq 0 ]; then
	echo "zig-vs-libdir: no release's std in _std/: tools/fetch-std fetches them" >&2
	exit 2
fi

# Built safe, as released, where the build cache keeps it: a cache that
# tools/cache_trim.sh empties first when it is over its cap.
"$root/tools/cache_trim.sh" >&2 || exit 2
prefix="$root/.zig-cache/zig-vs-libdir"
(cd "$root" && zig build -Doptimize=safe --prefix "$prefix")
zigdep="$prefix/bin/zigdep"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
exact='.[] | select(.confidence == "exact" and ((.item // "") | startswith("builtin") | not)) | "\(.path):\(.line):\(.column): \(.rule): \(.item)"'

# The findings one way, sorted. zigdep exits 1 when it reports; what it
# says on stderr (which release it judges against) is shown only when it
# fails.
findings() {
	local version="$1"
	shift
	local status=0
	(cd "$root/_std/$version" && "$zigdep" --format json "$@" std) >"$work/out.json" 2>"$work/err" || status=$?
	if [ "$status" -gt 1 ]; then
		echo "zig-vs-libdir: zigdep $* over _std/$version/std exited $status:" >&2
		cat "$work/err" >&2
		exit 2
	fi
	jq -r "$exact" "$work/out.json" | LC_ALL=C sort
}

for version in "${versions[@]}"; do
	if [ ! -d "$root/_std/$version/std" ]; then
		echo "zig-vs-libdir: _std/$version has no std: tools/fetch-std fetches it" >&2
		exit 2
	fi
	findings "$version" --zig "$version" >"$work/zig"
	findings "$version" --zig-lib-dir . >"$work/lib"
	# Each finding one side has and the other does not, with its release.
	{ LC_ALL=C diff "$work/zig" "$work/lib" || true; } | sed -n "s/^\([<>]\) /$version \1 /p" >>"$work/found"
	echo "$version: --zig $(wc -l <"$work/zig" | tr -d ' '), --zig-lib-dir $(wc -l <"$work/lib" | tr -d ' ') exact findings"
done
touch "$work/found"

# What the list holds of the releases run.
held="$work/held"
: >"$held"
run=" ${versions[*]} "
[ -f "$list" ] && awk -v run="$run" 'index(run, " " $1 " ")' "$list" >"$held"

if [ "$update" -eq 1 ]; then
	{
		[ -f "$list" ] && awk -v run="$run" '!index(run, " " $1 " ")' "$list"
		cat "$work/found"
	} | LC_ALL=C sort -u >"$work/next"
	mv "$work/next" "$list"
	echo "zig-vs-libdir: wrote test/zig-vs-libdir.txt: $(wc -l <"$work/found" | tr -d ' ') differences in ${#versions[@]} releases"
	exit 0
fi

if LC_ALL=C diff <(LC_ALL=C sort "$held") <(LC_ALL=C sort "$work/found") >"$work/changed"; then
	echo "zig-vs-libdir: $(wc -l <"$work/found" | tr -d ' ') differences, each one test/zig-vs-libdir.txt holds"
	exit 0
fi
echo "zig-vs-libdir: what --zig and --zig-lib-dir disagree on is not what test/zig-vs-libdir.txt holds" >&2
echo "('-' it holds and was not found, '+' found and it does not hold):" >&2
sed -n 's/^< /- /p; s/^> /+ /p' "$work/changed" >&2
echo "A new difference is a finding one way is wrong about; one gone, a fix to take out of the list (--update)." >&2
exit 1
