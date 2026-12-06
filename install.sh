#!/bin/sh
# teleportty-wl: first install on Linux x86_64. No root, no package manager.
#
#   sh install.sh               install (or reinstall) the latest release
#   sh install.sh --uninstall   remove what this script installed
#
# What it does:
#   1. checks the machine: x86_64, wlroots 0.20, foot, zmx; says what is missing
#   2. downloads the executable to  $PREFIX/bin/teleportty-wl     (PREFIX: default ~/.local)
#   3. writes the menu entry        $XDG_DATA_HOME/applications/teleportty-wl.desktop
#      and its icon                 $XDG_DATA_HOME/icons/hicolor/scalable/apps/teleportty-wl.svg
#                                                                 (XDG_DATA_HOME: default ~/.local/share)
# --uninstall removes exactly these three files. Settings (~/.config/teleportty)
# and state (~/.local/state/teleportty-wl) are never touched.
#
# Trust: this first download is protected by HTTPS only (you trust GitHub and
# this repository). Later updates are done by teleportty-wl itself, and it
# only accepts a release signed with the release key whose public half is
# built into the program.
#
# The published executable is built on Arch Linux and uses the system's
# wlroots 0.20: it runs on distributions that are as new. Elsewhere, build
# from source (README).
#
# For testing, files on this machine can be used instead of the downloads:
#   TELEPORTTY_BINARY=/path/to/teleportty-wl-x86_64-linux  TELEPORTTY_ICON=/path/to/teleportty-wl.svg

set -eu

# The one place that names where releases come from.
REPO="unacowa/teleportty-wl"
BINARY_URL="https://github.com/$REPO/releases/latest/download/teleportty-wl-x86_64-linux"
ICON_URL="https://raw.githubusercontent.com/$REPO/main/assets/teleportty-wl.svg"
ZMX_URL="https://zmx.sh"

PREFIX="${PREFIX:-$HOME/.local}"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
BIN_DIR="$PREFIX/bin"
BIN="$BIN_DIR/teleportty-wl"
DESKTOP="$DATA/applications/teleportty-wl.desktop"
ICON="$DATA/icons/hicolor/scalable/apps/teleportty-wl.svg"

say() { printf '%s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

if [ "${1:-}" = "--uninstall" ]; then
    for f in "$BIN" "$DESKTOP" "$ICON"; do
        if [ -e "$f" ] || [ -L "$f" ]; then
            rm -f -- "$f"
            say "removed $f"
        fi
    done
    say "Settings and state were left alone (~/.config/teleportty, ~/.local/state/teleportty-wl)."
    say "The sessions keep running; end them with: zmx kill NAME"
    exit 0
fi
[ $# -eq 0 ] || die "usage: install.sh [--uninstall]"

# ---- 1. the machine

[ "$(uname -s)" = "Linux" ] || die "only Linux is supported (this is $(uname -s))"
[ "$(uname -m)" = "x86_64" ] || die "only x86_64 is published (this is $(uname -m)); build from source instead"

missing=""

has_lib() {
    if command -v ldconfig >/dev/null 2>&1 && ldconfig -p 2>/dev/null | grep -qF "$1"; then
        return 0
    fi
    for d in /usr/lib /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/local/lib; do
        [ -e "$d/$1" ] && return 0
    done
    return 1
}

if ! has_lib libwlroots-0.20.so; then
    missing="$missing wlroots"
    say "MISSING (required): wlroots 0.20 (libwlroots-0.20.so)"
    say "    Arch:  sudo pacman -S wlroots0.20"
fi
if ! command -v foot >/dev/null 2>&1 || ! command -v footclient >/dev/null 2>&1 || ! has_lib libfcft.so.4; then
    missing="$missing foot"
    say "MISSING (required): foot (the terminal every pane is; with footclient and fcft)"
    say "    Arch:  sudo pacman -S foot"
fi
if ! command -v zmx >/dev/null 2>&1; then
    missing="$missing zmx"
    say "MISSING (required unless [session] in the settings names something else): zmx"
    say "    $ZMX_URL"
    say "    It must be on the PATH of the session teleportty-wl is started from."
fi
if ! command -v ssh >/dev/null 2>&1; then
    say "not found (optional): ssh, needed only for sessions on other machines"
fi
if ! command -v notify-send >/dev/null 2>&1; then
    say "not found (optional): notify-send (libnotify), needed only for desktop notifications"
fi
if ! command -v curl >/dev/null 2>&1; then
    say "not found (optional): curl, needed for updates and for sharing a workspace"
fi

# ---- 2. the executable

# fetch URL FILE
fetch() {
    if command -v curl >/dev/null 2>&1; then
        curl --proto '=https' --tlsv1.2 -fL --progress-bar -o "$2" "$1"
    elif command -v wget >/dev/null 2>&1; then
        wget --https-only -O "$2" "$1"
    else
        die "curl or wget is needed to download"
    fi
}

mkdir -p "$BIN_DIR"
# next to the destination, then renamed: a download that stops half way
# leaves the installed file as it was
tmp="$BIN_DIR/.teleportty-wl.download.$$"
trap 'rm -f -- "$tmp"' EXIT
if [ -n "${TELEPORTTY_BINARY:-}" ]; then
    cp -- "$TELEPORTTY_BINARY" "$tmp"
else
    say "downloading $BINARY_URL"
    fetch "$BINARY_URL" "$tmp"
fi
# an ELF file, not an error page
[ "$(head -c 4 "$tmp" | od -An -c | tr -d ' \n')" = "177ELF" ] || die "what was downloaded is not an executable"
chmod 755 "$tmp"
mv -f -- "$tmp" "$BIN"
trap - EXIT
say "installed $BIN"

# ---- 3. the menu entry (the desktop takes the window's icon from it)

mkdir -p "$(dirname "$DESKTOP")" "$(dirname "$ICON")"
if [ -n "${TELEPORTTY_ICON:-}" ]; then
    cp -- "$TELEPORTTY_ICON" "$ICON"
    say "installed $ICON"
elif fetch "$ICON_URL" "$ICON.tmp" 2>/dev/null; then
    mv -f -- "$ICON.tmp" "$ICON"
    say "installed $ICON"
else
    rm -f -- "$ICON.tmp"
    say "could not download the icon (the menu entry will have none)"
fi
cat > "$DESKTOP" <<EOF2
[Desktop Entry]
Type=Application
Name=teleportty-wl
Comment=Terminal workspace: zmx sessions in tabs and splits
Exec=$BIN
Icon=teleportty-wl
Terminal=false
Categories=System;TerminalEmulator;
StartupNotify=false
EOF2
say "installed $DESKTOP"

# ---- done

case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) say "NOTE: $BIN_DIR is not on your PATH. Add it, or start teleportty-wl as $BIN" ;;
esac

if [ -n "$missing" ]; then
    say "teleportty-wl is installed but will not work until the MISSING items above are installed."
elif version=$("$BIN" --version 2>&1); then
    say "ready: $version"
else
    say "installed, but the executable does not start on this machine:"
    say "    $version"
fi
say "Updates: teleportty-wl checks for a newer release itself and replaces $BIN when you ask it to."
