#!/usr/bin/env bash
# Picks findings at random from zigdep's run over code nobody here wrote,
# and prints each with the lines above it, to be read by hand and marked
# right or wrong: right only if the name it reports really is the
# deprecated declaration std names, and what it says to write is so.
#
#   scripts/read-sample.sh [--exact N] [--inferred N] [--seed S] [--zigdep BIN] [<dir>...]
#
# The directories default to scripts/wild-corpus.sh's clones. It picks 35
# exact findings and 15 inferred: an inferred finding, whose value's type
# was worked out, is the likelier to be wrong and is a few in a hundred,
# so it is read more often than chance would pick it. No project gives
# more than a tenth of the sample (or its share, with fewer than ten
# directories), nor one name more than three, so a project written for
# an old Zig does not fill it with one rename. The
# same seed picks the same findings on this machine; another awk may pick
# others. zigdep is built from the working tree, ReleaseSafe, unless
# --zigdep names one. Parse errors are not picked: they are the parser's.
#
# Exit status: 0 when the sample is printed, 2 on a usage error or a
# zigdep that does not build. Needs jq.
set -euo pipefail

usage() {
	echo "usage: scripts/read-sample.sh [--exact N] [--inferred N] [--seed S] [--zigdep BIN] [<dir>...]" >&2
	exit 2
}

root=$(git rev-parse --show-toplevel)
exact=35
inferred=15
seed=1
zigdep=
dirs=()
while [ $# -gt 0 ]; do
	case $1 in
	--exact | --inferred | --seed | --zigdep)
		[ $# -ge 2 ] || usage
		case $1 in
		--exact) exact=$2 ;;
		--inferred) inferred=$2 ;;
		--seed) seed=$2 ;;
		--zigdep) zigdep=$2 ;;
		esac
		shift 2
		;;
	-h | --help) usage ;;
	-*) echo "read-sample: unknown option $1" >&2 && usage ;;
	*)
		dirs+=("$1")
		shift
		;;
	esac
done
command -v jq >/dev/null || {
	echo "read-sample: needs jq on the PATH" >&2
	exit 2
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [ ${#dirs[@]} -eq 0 ]; then
	"$root/scripts/wild-corpus.sh" >"$tmp/dirs"
	while IFS= read -r dir; do dirs+=("$dir"); done <"$tmp/dirs"
fi
if [ -z "$zigdep" ]; then
	"$root/tools/cache_trim.sh" >&2 || exit 2
	(cd "$root" && zig build -Doptimize=ReleaseSafe --prefix "$tmp/zigdep") >&2 || {
		echo "read-sample: the working tree does not build" >&2
		exit 2
	}
	zigdep=$tmp/zigdep/bin/zigdep
fi

# A line a finding: confidence, project, directory, path, line, column,
# name, message.
: >"$tmp/all.tsv"
for dir in "${dirs[@]}"; do
	dir=$(cd "$dir" && pwd)
	{ (cd "$dir" && "$zigdep" --format json . 2>/dev/null) || true; } |
		jq -r --arg p "$(basename "$dir")" --arg d "$dir" \
			'.[] | select(.rule == "deprecated" or .rule == "removed") | [.confidence, $p, $d, .path, .line, .column, .item, .message] | @tsv' \
			>>"$tmp/all.tsv"
done

# A tenth of the sample, or each directory's share when there are fewer
# than ten.
total=$((exact + inferred))
cap=$(((total + 9) / 10))
share=$(((total + ${#dirs[@]} - 1) / ${#dirs[@]}))
[ "$share" -le "$cap" ] || cap=$share
awk -F'\t' -v seed="$seed" 'BEGIN { srand(seed) } { print rand() "\t" $0 }' "$tmp/all.tsv" |
	LC_ALL=C sort -n | cut -f2- |
	awk -F'\t' -v exact="$exact" -v inferred="$inferred" -v cap="$cap" '
		{
			want = ($1 == "exact") ? exact : inferred
			if (taken[$1] >= want || project[$2] >= cap || name[$7] >= 3) next
			taken[$1]++; project[$2]++; name[$7]++
			print
		}' >"$tmp/sample.tsv"

n=0
while IFS=$'\t' read -r confidence project dir path line column name message; do
	n=$((n + 1))
	printf '\n#%d %s  %s/%s:%s:%s\n    %s\n' "$n" "$confidence" "$project" "$path" "$line" "$column" "$message"
	awk -v from=$((line > 4 ? line - 4 : 1)) -v at="$line" \
		'NR >= from && NR <= at + 1 { printf "%s %5d | %s\n", (NR == at ? ">" : " "), NR, $0 } NR > at + 1 { exit }' \
		"$dir/$path"
done <"$tmp/sample.tsv"

count() { awk -F'\t' -v c="$1" '$1 == c' "$2" | wc -l | tr -d ' '; }
printf '\npicked %s exact of %s and %s inferred of %s, from %s directories, seed %s\n' \
	"$(count exact "$tmp/sample.tsv")" "$(count exact "$tmp/all.tsv")" \
	"$(count inferred "$tmp/sample.tsv")" "$(count inferred "$tmp/all.tsv")" "${#dirs[@]}" "$seed"
