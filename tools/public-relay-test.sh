#!/bin/sh
# Sharing over the default public relays, between two test instances of
# teleportty on this machine. Nothing of a real workspace is touched.
#
# What leaves the machine: the layout of the two test instances (this
# machine's host name, session names tp2test-N, window names), encrypted to a
# key made from a UUID that is made here and thrown away at the end. At the
# end the windows are deleted, which replaces them on the relays by deletion
# marks.
#
#   tools/public-relay-test.sh
#
# Needs zig-out/bin/teleportty-wl (zig build -Doptimize=ReleaseSafe).

set -u
cd "$(dirname "$0")/.." || exit 1
T=$PWD/zig-out/bin/teleportty-wl
[ -x "$T" ] || { echo "build first: zig build -Doptimize=ReleaseSafe"; exit 1; }
D=$(mktemp -d) || exit 1

export TELEPORTTY_PREFIX=tp2test TELEPORTTY_FCITX5=off TELEPORTTY_CONFIG=/dev/null WLR_BACKENDS=headless
unset TELEPORTTY_RELAYS TELEPORTTY_SOCK

A() { TELEPORTTY_INSTANCE=relaytestA "$T" msg "$@"; }
B() { TELEPORTTY_INSTANCE="$BI" "$T" msg "$@"; }
BI=none
sessions() { "$@" dump | grep -o 'tp2test-[0-9]*' | sort -u | tr '\n' ' '; }
# wait until the dump of instance $1 names session $2; print the seconds
await() {
    i=0
    while [ $i -lt 60 ]; do
        "$1" dump | grep -q "$2\"" && { echo "$((i / 2)) s"; return 0; }
        sleep 0.5
        i=$((i + 1))
    done
    echo "NOT within 30 s"
    return 1
}
cleanup() {
    A quit >/dev/null 2>&1
    [ "$BI" != none ] && B quit >/dev/null 2>&1
    sleep 1.5
    for s in $(zmx ls --short 2>/dev/null | grep '^tp2test-'); do zmx kill "$s" >/dev/null 2>&1; done
    rm -f "$XDG_RUNTIME_DIR/teleportty-wl-relaytestA.sock" "$XDG_RUNTIME_DIR/teleportty-wl-$BI.sock"
    rm -rf "$D"
}
trap cleanup EXIT INT TERM

TELEPORTTY_INSTANCE=relaytestA TELEPORTTY_STATE=$D/a.json "$T" >"$D/a.log" 2>&1 &
sleep 2.5
A split right >/dev/null
sleep 1
A new-window >/dev/null
sleep 1

U=$(A share)
BI=ws-$(echo "$U" | cut -c1-8)
echo "1. A shares (waiting 12 s for the relays)"
sleep 12
A sharing | sed -n '3,4p' | sed 's/^/   /'

echo "2. B opens the workspace"
# (--window: without it B would show the list of windows and wait for a choice)
TELEPORTTY_STATE=$D/b.json "$T" --open "$U" --window "window 1" >"$D/b.log" 2>&1 &
sleep 12
B sharing | sed -n '3p' | sed 's/^/   /'
echo "   A has: $(sessions A)"
echo "   B has: $(sessions B)   (the rest is in its list:)"
B windows | sed 's/^/     /'

echo "3. a change on A reaches B"
A window 1 >/dev/null
A split down >/dev/null
sleep 1
new=$(sessions A | tr ' ' '\n' | sort -t- -k2 -n | tail -1)
echo "   $new on B after: $(await B "$new")"

echo "4. a change on B reaches A"
before=$(sessions A)
B new-tab >/dev/null
sleep 1
new=$(sessions B | tr ' ' '\n' | sort -t- -k2 -n | tail -1)
echo "   $new on A after: $(await A "$new")"

echo "5. relays, as each side saw them"
grep -h 'sharing' "$D/a.log" "$D/b.log" | sort | uniq -c | sed 's/^/   /'
C=$(pgrep -x teleportty-sync | head -1)
[ -n "$C" ] && echo "   one relay process: $(awk '/^Pss:/{print $2}' "/proc/$C/smaps_rollup") kB (PSS)"

echo "6. deleting the test windows (leaves deletion marks on the relays)"
A window 2 >/dev/null 2>&1 && A delete-window >/dev/null
sleep 2
A delete-window >/dev/null 2>&1
sleep 8
echo "   done; the UUID $U is not used again"
