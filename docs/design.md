# Design

## Build and run

```sh
zig build -Doptimize=ReleaseSafe       # add -Drelease=true for the version name of a release
./zig-out/bin/teleportty-wl            # opens as one window on the desktop
```

Menu entry and icon: `tools/install-desktop.sh` (puts the menu entry and the
icon under `~/.local/share`; `--bin` also puts the executable in
`~/.local/bin`; `--remove` takes them away). A desktop takes a window's icon
from the menu entry named like the window's app id `teleportty-wl`, so the icon
appears only after this. The icon's source is `assets/teleportty-wl.svg`.

Building also needs cargo (the crypto of sharing, `nostr/`, is Rust). There is
one executable.

Needed: `wlroots0.20`, `foot` (with fcft), `zmx`; to build, `wayland-protocols`.

## Trying it without a screen

```sh
export TELEPORTTY_INSTANCE=test TELEPORTTY_PREFIX=tp2test TELEPORTTY_STATE=/tmp/tp2.json TELEPORTTY_CONFIG=/dev/null
WLR_BACKENDS=headless ./zig-out/bin/teleportty-wl &
teleportty-wl msg split right
WAYLAND_DISPLAY=wayland-N wtype 'echo hi' -k Return   # key input (N is printed at start)
WAYLAND_DISPLAY=wayland-N grim shot.png
```

## Source

| File | Content |
|---|---|
| `src/main.zig` | the compositor, tabs and splits, keys, control socket, saving and restoring |
| `src/text.zig` | drawing the tab bar (fcft + pixman) |
| `src/ime.zig` | relaying the input method (input-method-v2 ↔ text-input-v3) |
| `src/clip.zig` | sharing clipboard and primary selection with the outside |
| `src/hostscale.zig` | the outer desktop's scale, which window has the keyboard, the candidate popup, the windows' places on the desktop |
| `src/config.zig` | reading the settings file and themes in Ghostty's format |
| `src/palette.zig` | the palette `teleportty-wl palette` (runs in a terminal; writes escape sequences itself) |
| `src/tty.zig` | the thread that reads a terminal's output on its way, and `teleportty-wl pane` for it (takes out the program status notes) |
| `src/sync.zig` | starting the sharing child, and the pipe to it (compositor side) |
| `src/relay.zig` | the sharing child `teleportty-wl sync UUID`: WebSocket to the relays (libcurl) |
| `src/update.zig` | looking for and applying updates |
| `nostr/` | only the crypto of sharing (Rust, the nostr crate): four functions linked as a static library |

### Boundary rules

The main axis is Zig. Adding another language, process or thread is decided by
these three rules.

**1. Foreign code linked into the compositor process may only compute.**
No I/O, no threads or async runtime, no state; failure is a return value (data
from outside must not crash it); memory it allocates goes back through its own
free function. At present that is `tn_keys`, `tn_pubkey`, `tn_seal`, `tn_open`
of `nostr/` (and `tn_free`, `tn_keys_free`).

**2. What waits for the outside world (network, DNS, TLS), what has threads of
its own, and what handles untrusted input with a large library goes into a
child process.** The contract with a child:

- Only stdin/stdout pipes connect them. JSON, one line each (the format is at
  the top of `src/relay.zig`).
- The child ends when the pipe closes. It does not daemonize. No sockets, no
  PID files.
- The child holds no state and no files. Only the compositor saves.
- The compositor does not wait for the child. If it dies it is started again
  after a pause.
- The child is another way of starting the same executable (versions cannot
  drift, nothing to locate).
- The unit of exchange is a "document". Which one to adopt is the compositor's
  decision; the knowledge of the network is the child's.

**3. A thread inside the compositor only carries bytes and cuts fixed shapes
out of them.** At present that is the one in `src/tty.zig` (between a pane's
terminal and its program). The contract:

- Zig only. It calls no library. What it cut out is interpreted by the main
  thread.
- Nothing that grows: buffers, the number of pairs and the queue to the main
  thread are fixed in size; a note that does not fit is dropped, and terminal
  data waits in the kernel.
- What is shared with the main thread is in that file only (one lock). The
  signal is one eventfd.
- No more processes: `teleportty-wl pane`, right after foot starts it, puts
  itself between the terminal and becomes `zmx attach` (or ssh) itself. If it
  cannot, things run as they are (only the notes cannot be read).
