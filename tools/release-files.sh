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
#
# A VERSION like 1.2.3-dev.45 is a development build: its files are dev.json
# and dev.json.sig, and its place is the release named dev. The program
# takes those only when asked for them (msg update apply --dev), and what
# looks for releases refuses such a version.

set -eu
[ $# -ge 4 ] || { echo "usage: $0 VERSION EXECUTABLE KEY.pem OUTDIR [URL]" >&2; exit 2; }
version=$1 exe=$2 key=$3 out=$4
name=teleportty-wl-x86_64-linux
doc=latest tag=v$version
case $version in
  *-dev.*)
    core=${version%%-dev.*} n=${version##*-dev.}
    case $n in *[!0-9]*|"") echo "VERSION: 1.2.3-dev.N, N a number" >&2; exit 2;; esac
    doc=dev tag=dev;;
  *) core=$version;;
esac
case $core in *[!0-9.]*|"") echo "VERSION is digits and dots (or 1.2.3-dev.N)" >&2; exit 2;; esac
url=${5:-https://github.com/unacowa/teleportty-wl/releases/download/$tag/$name}

mkdir -p "$out"
cp "$exe" "$out/$name"
sum=$(sha256sum "$out/$name" | cut -d' ' -f1)
printf '{"version":"%s","url":"%s","sha256":"%s"}\n' "$version" "$url" "$sum" > "$out/$doc.json"
openssl pkeyutl -sign -inkey "$key" -rawin -in "$out/$doc.json" -out "$out/$doc.json.sig.bin"
base64 -w0 "$out/$doc.json.sig.bin" > "$out/$doc.json.sig"
rm -f "$out/$doc.json.sig.bin"
echo "$out: $name $doc.json $doc.json.sig"
