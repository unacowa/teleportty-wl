# teleportty-wl

A terminal workspace. Panes are foot windows attached to zmx sessions, and this
process is a small nested Wayland compositor that arranges them as tabs and
splits inside one window.

- Predecessors: `teleportty` (Tauri + xterm.js; the WebView was heavy) and
  `wm-term` (nested river + Gliver).
- Approach: Linux (Wayland) only. wlroots 0.20 + Zig 0.17. Drawing is pixman
  (no GL context). The terminal is one `foot --server` plus a `footclient` per
  pane. No web panes for now.

## Install

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://github.com/unacowa/teleportty-wl/releases/latest/download/install.sh | sh
```

No root. Three files are placed: the executable `~/.local/bin/teleportty-wl`,
the menu entry `~/.local/share/applications/teleportty-wl.desktop`, and the icon
`~/.local/share/icons/hicolor/scalable/apps/teleportty-wl.svg` (`PREFIX` and
`XDG_DATA_HOME` change the places). If something is missing (wlroots 0.20, foot,
zmx), it says so and how to install it. `sh install.sh --uninstall` removes the
three files (settings, state and sessions stay).

The released executable is built on Arch Linux and uses the system's wlroots
0.20. It runs on distributions about as recent. Elsewhere, build from source
(below).

This first download is protected by HTTPS only. Later updates check a signature
("Updates").

## Updates

A few seconds after start, and once a day after that, the latest release's
`latest.json` on GitHub is looked at. If there is a newer version, the right of
the tab bar says `Update vX.Y.Z` and the palette gains `Update to vX.Y.Z`.
Nothing is downloaded until you run that. The note in the tab bar can be
clicked: `Update ...` runs the update, `Restart to apply ...` restarts.

Running it fetches the new executable and replaces the installed file.
`latest.json` holds the version and the file's SHA-256, and is signed with the
release key (Ed25519). The signature is checked against the public key built
into the program, and the file is replaced only when it matches that SHA-256.
The running program stays the old one and the tab bar turns to
`Restart to apply vX.Y.Z`. The palette's `Restart to apply ...`, or quitting and
starting again, gives the new version (sessions keep running, and a restart
from the palette brings back the windows that were open). It never restarts by
itself.

```sh
teleportty-wl msg update          # this version, and the update known of
teleportty-wl msg update check    # look now
teleportty-wl msg update apply    # fetch and replace
teleportty-wl msg restart         # start again
```

`[update] check = false` stops the looking. It also does not look when the
directory of the executable cannot be written (installed by a package), or when
built without `-Drelease=true` (the version is `X.Y.Z-dev`). The network is
used by a child process (`teleportty-wl update check|apply`) through curl.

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

## Starting, and workspaces

```sh
teleportty-wl                 # the workspace used last: the list of its windows
teleportty-wl --window NAME   # open that window without the list
teleportty-wl --new           # start a new workspace
teleportty-wl --share         # make the workspace shared; prints the UUID
teleportty-wl --open UUID     # open a shared workspace by its UUID
teleportty-wl --open NAME     # open a workspace of this machine (a name --list shows)
teleportty-wl --list          # the workspaces of this machine, and their windows
```

- **The list of windows**: at start, the list of the workspace's windows is
  shown first. `New window...` is at the top (asks for a name; empty gives
  `window N`), then one line per window. Typing narrows it, Up/Down chooses,
  Enter opens. The chosen window opens in the window that showed the list. Esc
  closes the list and that window with it (and quits if there is no other
  window). With no saved window, no list is shown and a new window opens.
- Running `teleportty-wl` again while it runs makes no new process: the running
  one shows one more window with the list. Choosing a window that is already
  open brings it forward (as far as the desktop allows).
- `--window NAME` may also follow `--new`, `--share`, `--open`. If there is no
  window of that name the list is shown (in an empty workspace the window is
  made). While running, it opens that window or brings it forward.
- With `[start] windows = "restore"` in the settings, the windows that were
  open last time come back instead of the list (a second run then adds one new
  window).
- **Workspaces**: one workspace is one process, each with its state in
  `~/.local/state/teleportty-wl/` (`main.json`; for `--new` and `--open UUID`,
  `ws-<first 8 digits of the UUID>.json`). Starting without arguments and
  `teleportty-wl msg` address the one started last (`current` in the same
  place). The NAME of `--open NAME` may be the name at the left of `--list`,
  the start of the UUID, or the name given to the workspace. Different
  workspaces can run at the same time.

## Keys (Ghostty's Linux defaults)

| Key | Action |
|---|---|
| Ctrl+Shift+T / W | new tab / close the tab (ends its sessions) |
| Ctrl+PgDn, Ctrl+Tab / Ctrl+PgUp, Ctrl+Shift+Tab | next / previous tab |
| Alt+1..8 / Alt+9 | tab N / last tab |
| Ctrl+Shift+O / E | split right / down (a new session on the same host) |
| Ctrl+Alt+arrows | move between splits |
| Ctrl+Shift+Enter | zoom the split |
| Ctrl+Shift+N | new window (asks for a name; Enter on empty gives `window N`) |
| Ctrl+Alt+W, Alt+F4, the window's close button | close the window (sessions stay; the window can be opened again from the list) |
| Ctrl+Shift+L | the list of closed windows (Up/Down, Enter opens) |
| Ctrl+Shift+P | the palette (below) |
| Ctrl+Shift+Q | quit (windows and sessions stay, and are in the list at the next start) |

## Control from outside

The control socket is `$XDG_RUNTIME_DIR/teleportty-wl-main.sock`. What runs
inside the window is also given `TELEPORTTY_SOCK`. The `main` in the socket's
name differs per workspace ("Starting, and workspaces").

```sh
teleportty-wl msg dump                 # the layout as JSON
teleportty-wl msg new-tab | close-tab | next-tab | prev-tab | goto-tab N | last-tab
teleportty-wl msg split right|down
teleportty-wl msg focus left|right|up|down
teleportty-wl msg zoom | quit
teleportty-wl msg new-window [NAME] | close-window | window N   # add a window (with a name) / close / make window N the target
teleportty-wl msg show-window NAME|ID                    # open that window, or bring it forward
teleportty-wl msg list-window                            # show the list of windows in a new window (as at start)
teleportty-wl msg windows                                # the windows (open / closed, id, name, sessions)
teleportty-wl msg open-window NAME|ID                    # open a closed window
teleportty-wl msg rename-window NAME                     # name of this window (shown at the right of the tab bar)
teleportty-wl msg rename-tab [NAME]                      # name of this tab (without NAME: back to automatic)
teleportty-wl msg forget-window NAME|ID                  # drop the record of a closed window (sessions stay)
teleportty-wl msg delete-closed NAME|ID                  # delete a closed window with its sessions
teleportty-wl msg delete-window                          # delete this window with its sessions
teleportty-wl msg move-tab new|N                         # move this tab to a new window / to window N
teleportty-wl msg move-window up|down                    # this window's place in the list (the order is shared)
teleportty-wl msg order                                  # every window, in that order
teleportty-wl msg reconnect                              # try waiting connections now
teleportty-wl --list-themes                              # the names `[theme] name` takes
teleportty-wl --version
teleportty-wl msg rename-workspace NAME                  # name of the workspace (in the title of the desktop's window)
teleportty-wl msg window-list                            # show the list on screen
teleportty-wl msg open HOST SESSION    # through ssh unless HOST is local
teleportty-wl msg orphans SESSION...   # these sessions of this machine, a tab each, in the window "orphans"
teleportty-wl msg connect HOST         # a new session on HOST; adds HOST to the workspace's machines
teleportty-wl msg machines             # the workspace's machines
teleportty-wl msg forget-machine HOST  # take it off the list
```

## Palette

Ctrl+Shift+P, or the three-line button at the right of the tab bar, opens it in
the middle of the window. Typing narrows the list (letters need not be
adjacent; words separated by spaces must all match), Up/Down or Tab / Ctrl+N /
Ctrl+P chooses, Enter runs, Esc or a click outside closes. The mouse works too.
A middle click pastes the primary selection into the field.

- **Actions**: new tab, split, zoom, close a tab or window, rename the window or
  the tab (asks for the name), move the tab to a new or another window, delete
  the window (ends its sessions; asks first), start sharing (puts the UUID on
  the clipboard and shows it) and stop it, rename the workspace, quit. The
  assigned key is at the right.
- **Waiting for you**: the sessions that rang the bell and wait, at the top;
  choosing one goes there.
- **Windows**: go to another open window, open a closed one, delete a closed
  one with its sessions (asks first). Typing the name of a session finds the
  window that holds it.
- **orphans**: when this machine has sessions that no window holds, open or
  closed (made by other means, or left behind), the windows have one more,
  `orphans`. Choosing it opens a window of that name with a tab for each of
  them; a window named `orphans` that is there already takes them instead.
- **Last viewed**: at the right of a window's line is when one of its sessions
  was last looked at (`viewed now`, `viewed 5 min ago`, `viewed 3 h ago`,
  `viewed 4 d ago`, a date after 30 days). A session counts as looked at while its pane has the keyboard and
  this window has the desktop's focus. teleportty-wl keeps these times itself
  (in the workspace's state file); the session tool is neither asked nor told,
  so attaching to a session by other means does not count. Sessions that were
  never looked at since this was introduced show nothing. The 300 most recent
  are kept, for 400 days.
- **Machines**: this machine, machines that have panes, the machines of the
  workspace's list, and machines named in `~/.ssh/config`. Choosing one starts
  a new session there. `Connect to machine...` takes a name (an ssh host alias,
  or `user@host`), opens it, and adds the name to the workspace's list of
  machines. The list holds names only and is shared with the workspace. How a
  name is reached is for each device's ssh settings to say (`Host name` in
  `~/.ssh/config`). `Forget machine ...` takes a name off the list (panes
  stay). Typing `machine session` gives a session of that name.

Inside, it is `teleportty-wl palette`: the same executable running in a
terminal (foot) of its own. So input methods and fonts work as in a terminal.
It starts each time it is opened and ends when something is chosen (nothing
stays running). What it knows is what `teleportty-wl msg palette-data` prints;
what it does is `teleportty-wl msg ...`.

## Sharing (the same workspace on another machine)

Only the layout of windows, tabs and splits (which session of which machine is
where) is put, encrypted, on Nostr relays. The terminals themselves come
through ssh. The format is the predecessor's (`teleportty/v2/index` and
`teleportty/v2/window/<id>`), with one document more that the predecessor
ignores (`teleportty/v2/viewed`, below).

```sh
teleportty-wl msg share          # make this workspace shared; prints the UUID
teleportty-wl --open UUID        # on another machine, open the workspace of that UUID
teleportty-wl msg sharing        # state (shared or not, the helper, how many relays took the last publish)
teleportty-wl msg unshare        # stop sharing on this machine (what is on the relays stays)
```

- **Whoever knows the UUID can read and rewrite the workspace.** Treat it as a
  secret.
- `--open UUID` runs as a separate process for that UUID (its own state file
  and control socket, never mixed with the local workspace). To address it:
  `TELEPORTTY_INSTANCE=ws-<first 8 digits of the UUID> teleportty-wl msg ...`.
  On the first open, one of the windows found on the relays becomes the first
  window, and the rest go to the list (Ctrl+Shift+L).
- One document per window, each "the higher revision wins". Changing different
  windows on different machines keeps both. Changing the same window at the
  same time keeps the one that arrives later.
- Closing a window concerns that machine only (it stays open elsewhere). When a
  window's last session ends, or with `forget-window` / `delete-window` /
  `delete-closed`, the window leaves the workspace (on every machine; cannot be
  undone). The mark of a deletion is remembered for half a year (so that an old
  copy left on a relay does not bring the window back).
- The workspace's name, its list of machines and the order of windows are
  shared too.
- When each session was last looked at ("Palette") is shared as one document:
  every machine keeps the later time of each session, so looking at a session
  anywhere counts everywhere. It is sent at most once a minute, and every five
  minutes while a pane keeps the keyboard. The clocks of the machines are
  trusted (a time more than ten minutes ahead is not taken).
- Not shared: which windows are open, the current tab, focus, window sizes.
- The relays are talked to by a separate process (the same executable started
  as `teleportty-wl sync UUID`; `teleportty-sync` in `ps`). It ends with
  teleportty-wl, however that ends. If it dies it is started again after a
  pause. It is not started when nothing is shared. Only this child loads
  libcurl (8.11 or later, with WebSocket) at run time. A relay that cannot be
  reached is tried again after a pause, and gets the latest content when it
  connects.
- The relays can be set with `[share] relays = ["wss://...", "wss://..."]`.
  That **replaces** the built-in list (it is not added to it). Machines that
  open the same workspace must have at least one relay in common, so write the
  same list on all of them. Restart after changing it. `msg sharing` says where
  the list in use comes from (the `relays` line). The environment variable
  `TELEPORTTY_RELAYS` (comma separated) goes first if set (for tests).
- Web page panes of the predecessor cannot be shown here. A window that has one
  does not take updates while it is open.

## Tab bar

Click a tab to switch. The x at a tab's right, or a middle click on the tab,
closes it (and ends its sessions). The + after the last tab makes a new tab.
The three lines at the right open the palette.

A tab shows the name given by hand (`Rename this tab...`), else the title its
program set, else the session's name.

## Panes on other machines

They run `zmx attach` through `ssh`. When the connection is lost it is tried
again after 1, 2, 4, 8, 15 seconds and then every 30 seconds. Enter in a
waiting pane, `teleportty-wl msg reconnect` (action `reconnect`), and this
machine waking from sleep try at once. So that a lost connection is noticed
within about 10 seconds, ssh is given
`-o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o ConnectTimeout=10`.
Ctrl+C in a waiting pane closes it. When the session itself has ended, the
pane closes.

## Program status (which pane is waiting)

Status notes that programs write to the terminal are read and shown per pane,
for panes of this machine and of other machines alike.

- **OSC 7501** (Program Status Protocol): `state` is `idle`, `working`,
  `blocked` (`kind`: `permission`, `question`, `auth`), `done`, `error`,
  `clear`. `progress` is 0..100, `msg` one line in base64. (Several records
  told apart by `id` are not followed: the last one per pane counts.)
- **OSC 9;4** (ConEmu progress): 1 and 3 are working, 2 is error, 4 is paused,
  0 clears. Once a pane has sent OSC 7501, its OSC 9;4 is no longer read.

```sh
printf '\033]7501;state=working:progress=40\033\\'
printf '\033]7501;state=blocked:kind=permission:msg=%s\033\\' "$(printf 'Overwrite config.toml?' | base64 -w0)"
printf '\033]7501;state=done\033\\'
printf '\033]7501;state=clear\033\\'
```

- In a tab with several panes, each pane has a line above it (host and
  session, the word of the state, the program's text). A tab with one pane has
  none (the name is on the tab).
- The tab's mark is drawn, not taken from a font: a yellow disc with a question
  mark = blocked, a red disc with a cross = error, a green disc with a check =
  a done not yet seen, a yellow bell = the bell, a grey ring = working /
  reconnecting. The colours are the terminal's own (foot's bright yellow, red
  and green).
  It goes by the bar's letters: about a capital and a quarter high, its middle
  at the middle of the capitals.
- A mark that calls fades out and in three times when it comes (1.2 seconds
  each, down to 30 %, never off). The mark of a blocked pane goes on fading
  until it is answered or its tab is the one before you.
  `[attention] blink = false` keeps every mark still.
- When a pane that is not being looked at becomes blocked / error / done, it is
  told once (at most once per 2 seconds per pane): in the window before you,
  by a callout under its tab; in any other, by `notify-send`.
- The callout says what the mark means, since when, the program's text (up to
  three lines) and the session; for a tab with several panes, each pane that
  has something to tell. One that came by itself stays 5 seconds and goes at
  once when you go to its tab. Resting the pointer on a tab that has a mark
  for 0.4 seconds shows it too, for as long as the pointer is on the tab or on
  the callout. A click on it goes to that pane. It never takes a key: every
  key goes to the terminal (and puts away a callout the pointer brought).
  `[attention] callout = false`: it comes only for the pointer.
- Ctrl+Shift+A (`next_attention`, `teleportty-wl msg next-attention`) goes to
  the next pane that calls: blocked, error, done not yet seen, bell, in that
  order, in any tab of any window. They are at the top of the palette too.
  with the program's text.
- It goes away when the program sends `clear` or another state, when the
  terminal is reset, and when the connection is lost. A new prompt (OSC 133;A)
  clears working and blocked; typing into the pane clears done and error.
- The content of a note is not trusted: too long ones and texts with control
  characters are dropped. A text is at most 200 bytes and is only shown as
  characters.
- Nothing of it is saved or shared. A state given before the pane was attached
  is not known (zmx does not repeat it).
- `[attention] program_status = false` stops the reading (the terminal's output
  then does not pass through the compositor).

How it works: rule 3 of "Boundary rules".

## Settings

`~/.config/teleportty/config.toml` (`TELEPORTTY_CONFIG` for another place). It
is the predecessor's file, and only the entries that mean something here are
read. A line that cannot be used is skipped, with the reason on standard error.

| Entry | Meaning |
|---|---|
| `[ui.font] family / size` | the text of the tab bar and of the panes' lines |
| `[theme] name` | a theme in Ghostty's format; an absolute path names the file (`~/.config/teleportty/themes`, `~/.config/ghostty/themes`, `$XDG_DATA_DIRS/ghostty/themes`). Used for the tab bar, the panes' lines, the dividers and the palette (not for the terminals) |
| `[theme] background / foreground / accent` | override the theme. The tab bar's colours are made from these |
| `[theme] inactive_opacity` | how strong a pane without focus stays (0.5..1.0) |
| `[theme] blur = true` | ask the desktop to blur what is behind the window (where it has `ext-background-effect-v1`, such as KDE Plasma 6). For terminals made translucent with `alpha` in `foot.ini`. The desktop does the blurring; no GPU is used here |
| `[terminal] command` | what a new session runs first (also given to sessions on other machines) |
| `[keys] "key" = "action"` | on top of the defaults; `"none"` removes. Actions: `new_tab` `close_tab` `next_tab` `previous_tab` `last_tab` `goto_tab N` `new_split right|down` `palette` `goto_split left|right|up|down` `toggle_split_zoom` `new_window` `close_window` `window_list` `rename_window` `delete_window` `move_tab` `move_tab new` `reconnect` `next_attention` `quit` |
| `[attention] program_status = false` | do not read program status |
| `[attention] blink = false` | the marks of the tabs do not fade in and out |
| `[attention] callout = false` | no callout under a tab by itself (the pointer still shows it) |
| `[share] relays = ["wss://…"]` | the relays for sharing (instead of the built-in list) |
| `[session] attach = "zmx attach {name}"` | the command that attaches to a session ("The session tool" below) |
| `[session] kill = "zmx kill {name}"` | the command that ends a session; `""` does nothing |
| `[session] list = "zmx ls --short"` | the command that prints this machine's session names, one per line; `""` for none |
| `[update] check = false` | do not look for new versions |
| `[start] windows = "restore"` | at start, bring back the windows open last time instead of the list |
| `[ssh] reconnect = false` | when a pane on another machine is cut off, wait for Enter instead of reconnecting |
| `[ssh] keepalive = false` | do not give ssh `ServerAliveInterval=5` and the like (leave it to the ssh settings) |
| `[keyboard] layout / variant / options / model` | key layout (xkb); the system default without it |
| `[ui] scale` | fix the scale (otherwise the outer desktop's) |
| `[input] fcitx5 = false` | do not connect to fcitx5 |

### The terminals' fonts and colours are in foot.ini

The terminal's (foot's) settings are left alone. Fonts, colours, translucency
(`alpha`), padding, scrollback lines and so on are written in foot's own
`~/.config/foot/foot.ini` (`man foot.ini`; a file of colours can be read in
with a line like `include=/usr/share/foot/themes/nord`). Nothing is laid under
a pane, so with `alpha` the desktop behind shows through. `[theme]` colours
only what is drawn here (tab bar, the panes' lines, dividers, palette); to
match the terminals, write both. `[font]` and `[theme] opacity` of the
predecessor's `config.toml` are skipped here.

The only thing foot is told is `bell.urgent=yes` (so that the bell of a
terminal nobody is looking at arrives as a call for attention). The palette is
a part of this program, so it is given its colours and padding.

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `TELEPORTTY_INSTANCE` | main | the name of a copy that runs separately (its own socket and state file) |
| `TELEPORTTY_CONFIG` | `~/.config/teleportty/config.toml` | the settings file |
| `TELEPORTTY_STATE` | `~/.local/state/teleportty-wl/<instance>.json` | where the layout is saved |
| `TELEPORTTY_PREFIX` | teleportty | new sessions are named `PREFIX-N` |
| `TELEPORTTY_SCALE` | (the outer desktop's) | fix the scale |
| `TELEPORTTY_FONT` | (from the settings) | the tab bar's font (fontconfig syntax) |
| `TELEPORTTY_FCITX5` | (connect) | `off`: do not connect to fcitx5 |

## Trying it without a screen

```sh
export TELEPORTTY_INSTANCE=test TELEPORTTY_PREFIX=tp2test TELEPORTTY_STATE=/tmp/tp2.json TELEPORTTY_CONFIG=/dev/null
WLR_BACKENDS=headless ./zig-out/bin/teleportty-wl &
teleportty-wl msg split right
WAYLAND_DISPLAY=wayland-N wtype 'echo hi' -k Return   # key input (N is printed at start)
WAYLAND_DISPLAY=wayland-N grim shot.png
```

## Input methods, clipboard, restoring

- **Input methods**: at start, a running fcitx5 is asked over D-Bus
  (`OpenWaylandConnection`) to connect to this window. The text being composed
  is shown in the terminal and the candidates below the cursor.
  `TELEPORTTY_FCITX5=off` disables it. The candidate panel is shown as a popup
  of the desktop (xdg_popup) and the desktop decides its place (it may reach
  outside the window; at a screen edge it flips above or slides sideways). The
  panel takes no clicks (choose candidates with keys). wlroots does not hand
  out the `xdg_surface` of the window that must be the popup's parent, so it is
  read from the layout of a wlroots 0.20 internal structure; if the checks do
  not match, the panel is drawn inside the window (above the cursor when there
  is no room below).
- **Clipboard**: shared both ways with the outer desktop (ext-data-control-v1).
  Content flows only when something is pasted. The primary selection (select
  with the mouse, paste with a middle click) is shared the same way. Without
  ext-data-control-v1 outside, middle-click paste between panes still works.
- **Restoring**: tabs, splits, focus and window size are saved in the
  workspace's state file (`~/.local/state/teleportty-wl/main.json` and so on),
  and opening a window attaches to the same sessions again. Each window has an
  id and a name, and closed windows stay on record. At start you choose from
  the list (with `[start] windows = "restore"` the windows open at the last
  quit come back). While running, closed windows are opened from the list
  (Ctrl+Shift+L) or the palette. State is kept on Ctrl+Shift+Q and SIGTERM. A
  window whose sessions have all ended leaves the record. One window's format
  is the predecessor's window record (`pane` / `split` in `tabs[].layout`).
- **Bell**: when a terminal that is not being looked at rings the bell, its tab
  gets a mark (gone on focus). When the whole window is not being looked at,
  the outer desktop is asked for attention too (a highlighted task bar entry,
  for example). This uses foot's `bell.urgent`. OSC 777 / 99 notifications are
  turned into desktop notifications by foot itself.
- **Window title**: the current terminal's title (or the session's name)
  becomes the outer window's title.
- **Dragging dividers**: the border between panes can be dragged to change the
  ratio.
- **Key layout**: the outer desktop's layout is used as it is (or
  `[keyboard] layout` if written).
- **Key repeat**: rate and delay follow the outer desktop's setting (and follow
  a change at once). Where the desktop does not say: 25 per second / 600 ms.
- **Scale**: drawn at the scale the outer desktop wants for the window
  (fractional-scale-v1), with viewporter keeping the window's apparent size.
  Changes are followed.

## Source

| File | Content |
|---|---|
| `src/main.zig` | the compositor, tabs and splits, keys, control socket, saving and restoring |
| `src/text.zig` | drawing the tab bar (fcft + pixman) |
| `src/ime.zig` | relaying the input method (input-method-v2 ↔ text-input-v3) |
| `src/clip.zig` | sharing clipboard and primary selection with the outside |
| `src/hostscale.zig` | the outer desktop's scale, which window has the keyboard, the candidate popup |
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

## The session tool

Sessions are kept by zmx, but how it is called is in the settings. All three
are shell command lines in which `{name}` is replaced by the session's name
(names are letters, digits and `-` `_` `.` only).

```toml
[session]
attach = "zmx attach {name}"     # for a new session, the words of [terminal] command follow
kill   = "zmx kill {name}"       # when a tab is closed or a window deleted
list   = "zmx ls --short"        # for choosing a new name, and the palette's "orphans"
```

For tmux: `attach = "tmux new-session -A -s {name}"`,
`kill = "tmux kill-session -t {name}"`, `list = "tmux ls -F '#S'"`. What is
asked of another tool:

- Attaching again under the same name returns to the same session (restoring,
  sharing and ssh reconnection rely on it).
- The attach command ends when the session ends. The pane closes then (with a
  tool that ends on detaching, the pane closes there).
- For panes on other machines the same command line runs at the far end of ssh.
  Every machine needs the same tool.
- Only machine names and session names are shared. Whoever shares the workspace
  sets up the same tool (the predecessor is fixed to zmx).

## Not there yet

A check with the predecessor's application open on the same workspace (reading
and writing the documents is compatible), and a check between two real
machines.

Sharing through the public relays can be checked with
`tools/public-relay-test.sh` (two test instances and a throw-away UUID).
