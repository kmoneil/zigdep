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

version=v0.44.0

case "${RUNNER_OS}-${RUNNER_ARCH}" in
Linux-X64)
	asset=zigvet-linux-amd64
	sum=432889d67de9daa8e97ca658627ffbde047eb2b840a39b70d6a34292f53c7caf
	;;
macOS-ARM64)
	asset=zigvet-darwin-arm64
	sum=512e162f66bf759ebb146799a64bb1c6db1cfedf5a13cec956db77686244da42
	;;
Windows-X64)
	asset=zigvet-windows-amd64.exe
	sum=6e3685f1669ae0c9284e56d229645e0bde217899150914c3551a06e6b6f1e7ce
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
