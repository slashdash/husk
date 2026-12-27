#!/bin/sh
# Build a statically linked husk from Blood LLVM IR shards.
# Clang only compiles Blood's generated IR and links the result.
set -eu
cd "$(dirname "$0")/.."

if ! command -v blood >/dev/null 2>&1; then
    echo "blood not found in PATH" >&2
    exit 1
fi
CC="${CC:-${BLOOD_CC:-clang}}"
JOBS="${JOBS:-8}"
mkdir -p target
work=$(mktemp -d target/build.XXXXXX)
trap 'rm -rf "$work"' EXIT

blood build husk.main --release --emit ir -o "$work/ir"
flags=$(sed -n 's/^cflags: //p' "$work/ir/MANIFEST.txt")
if [ -z "$flags" ]; then
    echo "missing cflags in IR manifest" >&2
    exit 1
fi
export flags
mkdir -p "$work/ir/.obj"
sed -n 's/^\([0-9][0-9][0-9][0-9]-[^ ]*\.ll\) [0-9].*/\1/p' "$work/ir/MANIFEST.txt" |
    xargs -P "$JOBS" -I{} sh -c 'exec "$0" $flags -c "$2/$1" -o "$2/.obj/$1.o"' "$CC" {} "$work/ir"
"$CC" -static -Wl,--gc-sections -s "$work"/ir/.obj/*.o -lm -o "$work/husk"
mv "$work/husk" target/husk
echo "built target/husk ($(wc -c < target/husk) bytes)"
