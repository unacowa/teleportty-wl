#!/bin/sh
# What a release carries besides the executable: latest.json (the version,
# where the executable is, its SHA-256) and latest.json.sig (an Ed25519
# signature of exactly those bytes, base64). The updater in the program
# (src/update.zig) takes nothing that this signature does not cover.
#
#   tools/release-files.sh VERSION EXECUTABLE KEY.pem OUTDIR [URL]
#
# KEY.pem: the release key (openssl genpkey -algorithm ed25519). URL: where
# the executable will be (default: the release vVERSION on GitHub).

set -eu
[ $# -ge 4 ] || { echo "usage: $0 VERSION EXECUTABLE KEY.pem OUTDIR [URL]" >&2; exit 2; }
version=$1 exe=$2 key=$3 out=$4
name=teleportty-wl-x86_64-linux
url=${5:-https://github.com/unacowa/teleportty-wl/releases/download/v$version/$name}
case $version in *[!0-9.]*|"") echo "VERSION is digits and dots" >&2; exit 2;; esac

mkdir -p "$out"
cp "$exe" "$out/$name"
sum=$(sha256sum "$out/$name" | cut -d' ' -f1)
printf '{"version":"%s","url":"%s","sha256":"%s"}\n' "$version" "$url" "$sum" > "$out/latest.json"
openssl pkeyutl -sign -inkey "$key" -rawin -in "$out/latest.json" -out "$out/latest.json.sig.bin"
base64 -w0 "$out/latest.json.sig.bin" > "$out/latest.json.sig"
rm -f "$out/latest.json.sig.bin"
echo "$out: $name latest.json latest.json.sig"
