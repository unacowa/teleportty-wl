#!/bin/sh
# Put teleportty-wl in the desktop's menus, with its icon. The desktop finds
# the icon of a running window by the name of this entry (teleportty-wl is
# also the window's app id), so the entry is what gives the window its icon.
#
#   tools/install-desktop.sh            the entry starts zig-out/bin/teleportty-wl of this directory
#   tools/install-desktop.sh --bin      also copies the program to ~/.local/bin, and the entry starts that
#   tools/install-desktop.sh --remove   takes away what this script put there
#
# Nothing outside ~/.local (or $XDG_DATA_HOME, $PREFIX) is touched.

set -eu
cd "$(dirname "$0")/.."
data=${XDG_DATA_HOME:-$HOME/.local/share}
prefix=${PREFIX:-$HOME/.local}
entry=$data/applications/teleportty-wl.desktop
svg=$data/icons/hicolor/scalable/apps/teleportty-wl.svg
sizes="48 64 128 256"

if [ "${1:-}" = --remove ]; then
    rm -f "$entry" "$svg"
    for n in $sizes; do rm -f "$data/icons/hicolor/${n}x${n}/apps/teleportty-wl.png"; done
    echo "removed the menu entry and the icons ($prefix/bin/teleportty-wl, if there, is left)"
    exit 0
fi

bin=$PWD/zig-out/bin/teleportty-wl
[ -x "$bin" ] || { echo "build first: zig build -Doptimize=ReleaseSafe"; exit 1; }
if [ "${1:-}" = --bin ]; then
    mkdir -p "$prefix/bin"
    cp "$bin" "$prefix/bin/teleportty-wl.new"
    mv "$prefix/bin/teleportty-wl.new" "$prefix/bin/teleportty-wl"
    bin=$prefix/bin/teleportty-wl
fi

mkdir -p "$(dirname "$entry")" "$(dirname "$svg")"
cp assets/teleportty-wl.svg "$svg"
if command -v rsvg-convert >/dev/null 2>&1; then
    for n in $sizes; do
        mkdir -p "$data/icons/hicolor/${n}x${n}/apps"
        rsvg-convert -w "$n" -h "$n" assets/teleportty-wl.svg -o "$data/icons/hicolor/${n}x${n}/apps/teleportty-wl.png"
    done
fi
sed "s|@BIN@|$bin|" assets/teleportty-wl.desktop > "$entry"
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$data/applications" >/dev/null 2>&1 || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q "$data/icons/hicolor" >/dev/null 2>&1 || true
echo "installed: $entry (starts $bin)"
