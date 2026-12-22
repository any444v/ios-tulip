#!/bin/bash
# CI only: install the official ccache binary (Homebrew has no bottle for the Intel runners and would
# build it from source for minutes) and configure it through $GITHUB_ENV.
#   get-ccache.sh CACHE_DIR MAX_SIZE COMPILER_ID
set -euo pipefail
VERSION=4.14.4
SHA256=de1429cbcd37d761c5b01153aa99f6f7df7b9a6796d0bd6661bea72782954c72
DIR=$1 MAX=$2 COMPILER=$3
BIN=$RUNNER_TEMP/ccache-bin
mkdir -p "$BIN" "$DIR"
curl -sSL --fail --retry 3 -o "$RUNNER_TEMP/ccache.tar.gz" \
	"https://github.com/ccache/ccache/releases/download/v$VERSION/ccache-$VERSION-darwin.tar.gz"
echo "$SHA256  $RUNNER_TEMP/ccache.tar.gz" | shasum -a 256 -c -
tar xzf "$RUNNER_TEMP/ccache.tar.gz" -C "$BIN" --strip-components 1 "ccache-$VERSION-darwin/ccache"
"$BIN/ccache" --version | head -1
echo "$BIN" >> "$GITHUB_PATH"
{
	echo "CCACHE_DIR=$DIR"
	echo "CCACHE_MAXSIZE=$MAX"
	# the compiler is named by its build number: its mtime changes with every runner image
	echo "CCACHE_COMPILERCHECK=string:$COMPILER"
	# every file of a fresh checkout is "new"; nothing edits the sources during the build
	echo "CCACHE_SLOPPINESS=include_file_mtime,include_file_ctime"
	echo "CCACHE_BIN=$BIN/ccache"
} >> "$GITHUB_ENV"
