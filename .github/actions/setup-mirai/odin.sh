#!/usr/bin/env bash
set -eo pipefail
RUNNER_TEMP=${RUNNER_TEMP:-/tmp}
ODIN_RELEASE=dev-2026-12a
case "${RUNNER_OS:-Linux}" in
  Windows)
    name="odin-windows-amd64-$ODIN_RELEASE-christmas.zip"
    sha256=d5553b2200d810cdaf8b0a5bb9926a9b69d5626e7d857640327395a8045400d3 ;;
  Linux)
    name="odin-linux-amd64-$ODIN_RELEASE-christmas.tar.gz"
    sha256=891edd28dd430925b1d22de0d73e731eb9a74d049bf16ee50244e970b94c00c3 ;;
  macOS)
    name="odin-macos-arm64-$ODIN_RELEASE-christmas.tar.gz"
    sha256=01f5c5149b86472ada5637d78bd8f21d65ff33c50039516bcc6358f321c138a1 ;;
  *) exit 1 ;;
esac
archive="$RUNNER_TEMP/$name"
curl -fsSL -o "$archive" "https://github.com/odin-lang/Odin/releases/download/$ODIN_RELEASE/$name"
sum=$(command -v sha256sum || echo "shasum -a 256")
(cd "$RUNNER_TEMP" && echo "$sha256  $name" | $sum -c -)
mkdir -p "$RUNNER_TEMP/odin" .deps/odin
if [ "${RUNNER_OS:-Linux}" = Windows ]; then
  7z x -bd -o"$RUNNER_TEMP/odin" "$archive" > /dev/null
else
  tar -xzf "$archive" -C "$RUNNER_TEMP/odin"
fi
compiler=$(find "$RUNNER_TEMP/odin" -maxdepth 3 -type f \( -name odin -o -name odin.exe \) | head -n 1)
mv "$(dirname "$compiler")" .deps/odin/dist
.deps/odin/dist/odin version
