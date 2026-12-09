#!/usr/bin/env bash
# Puts zigvet (github.com/kmoneil/zigvet) on a GitHub Actions runner's PATH,
# for the lint `zig build test` runs. One release, pinned with the checksum
# of each binary a runner here uses, so a new zigvet release cannot fail an
# unchanged commit: moving to one means changing the version and the sums
# here, and fixing what the new release finds. Locally, install zigvet from
# its release or `brew install kmoneil/tap/zigvet`.
#
#   scripts/install-zigvet.sh
#
# Reads RUNNER_OS, RUNNER_ARCH, RUNNER_TEMP and GITHUB_PATH, which every
# runner sets. Exit status: 0 when zigvet is installed and runs, 1 when the
# download does not match its checksum or does not run, 2 on a runner with
# no binary pinned here.
set -euo pipefail

version=v0.56.0

case "${RUNNER_OS}-${RUNNER_ARCH}" in
Linux-X64)
	asset=zigvet-linux-amd64
	sum=03d158c092916244183665d1f1a8c343a7cb6698c48c9a73498926fd97416de6
	;;
macOS-ARM64)
	asset=zigvet-darwin-arm64
	sum=ce200397334cf10dd316db93bcb4b37c10133760ba2d60e5c94a58855c7e7c4e
	;;
Windows-X64)
	asset=zigvet-windows-amd64.exe
	sum=2f244e631f9f50b13a65340d3970ce0c0cebf49b849569018cf48a08dc392764
	;;
*)
	echo "install-zigvet: no zigvet binary pinned for ${RUNNER_OS}-${RUNNER_ARCH}" >&2
	exit 2
	;;
esac

# Its own directory, so nothing else in RUNNER_TEMP lands on the PATH.
dir="${RUNNER_TEMP}/zigvet"
mkdir -p "$dir"
bin="$dir/zigvet"
if [ "$RUNNER_OS" = Windows ]; then bin="$bin.exe"; fi

curl -fsSL -o "$bin" "https://github.com/kmoneil/zigvet/releases/download/${version}/${asset}"
# Hashed from stdin: given a path with a backslash in it, as RUNNER_TEMP is
# on Windows, sha256sum escapes the name and starts its line with a `\`.
if command -v sha256sum >/dev/null; then
	got=$(sha256sum <"$bin")
else
	got=$(shasum -a 256 <"$bin")
fi
got=${got%% *}
if [ "$got" != "$sum" ]; then
	echo "install-zigvet: $asset $version has checksum $got, not $sum" >&2
	exit 1
fi
chmod +x "$bin"
"$bin" --version
echo "$dir" >>"$GITHUB_PATH"
