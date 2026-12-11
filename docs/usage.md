# Usage

## Starting, and workspaces

```sh
teleportty-wl                 # the workspace used last: the list of its windows
teleportty-wl --window NAME   # open that window without the list
teleportty-wl --once          # a one-time window: a terminal with no session behind it
teleportty-wl --new           # start a new workspace
teleportty-wl --share         # make the workspace shared; prints the UUID
teleportty-wl --open UUID     # open a shared workspace by its UUID
teleportty-wl --open NAME     # open a workspace of this machine (a name --list shows)
teleportty-wl --list          # the workspaces of this machine, and their windows
```

- **The list of windows**: at start, the list of the workspace's windows is
  shown first. `New window...` is at the top (asks for a name; empty gives
  `window N`), then `New one-time window` ([below](#one-time-windows)), then
  one line per window. Typing narrows it, Up/Down chooses,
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

## One-time windows

A one-time window is for work that need not outlive its window. Its terminals
run the shell (or `[terminal] command`) directly, with no session behind
them: the session tool is not used.

```sh
teleportty-wl --once                       # one more window, in the workspace that runs
teleportty-wl msg new-window --once [NAME]
```

The palette has `New one-time window...`, and the list of windows at start
has `New one-time window` as its second line: chosen there, the window of the
list becomes the one-time window, with no question. A key can be given to the
action `new_once_window`. A one-time window has a name only if one is given
(`Rename this window...`, or NAME above); without one the tab bar shows the
`once` box alone. Started while nothing runs, `--once` shows no list: only
that window (with `[start] windows = "restore"`, the windows of last time
come back beside it).

- **Tabs and splits** of a one-time window are one-time too. On another
  machine (choose the machine in the palette) it is a plain `ssh` to it:
  nothing reconnects, and when the connection is gone, so is what ran there.
- **Nothing of it is kept**: not in the state file, not among the closed
  windows, not shared, no last-viewed time, no place on the desktop. While it
  is open it is among the palette's windows, and `msg windows` lists it as
  `once`.
- **Closing ends it**: closing a tab or the window ends what runs in it,
  without a question.
- **Quit and restart ask first** while one-time terminals are open (`Quit and
  end 2 one-time terminals?`): these otherwise end nothing, and here they
  would. `msg quit --force` and `msg restart --force` do not ask; a SIGTERM
  cannot.
- **Apart from sessions**: a tab moves neither out of a one-time window nor
  into one, and `msg open HOST SESSION` in one is refused.
- **How to tell**: the tab bar is tinted (the theme's magenta mixed into its
  usual colours; `[theme] once` names another colour) and has `once` in a box
  before the window's name, both drawn by teleportty-wl. A tab is called after what its terminal shows, else
  after the program (`zsh`, `ssh`). Program status (marks, callouts, going to
  the next pane that calls) works as in any pane.

## Tab bar

Click a tab to switch. The x at a tab's right, or a middle click on the tab,
closes it (and ends its sessions). The + after the last tab makes a new tab.
The magnifying glass at the right opens the palette; its key is written beside
it where the tabs and the window's name leave room.

A tab shows the name given by hand (`Rename this tab...`), else the title its
program set, else the session's name. A tab whose terminal is on another
machine has that machine's name in a small box before it (without the user,
its first five characters). The box is drawn by teleportty-wl, so no title a
program sets can make or change one. In a tab too narrow for the box, the
name is written before the title as text (`machine: title`).

## Palette

Ctrl+Shift+P, or the magnifying glass at the right of the tab bar, opens it in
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

## Restoring, and the window

- **Restoring**: tabs, splits, focus and window size are saved in the
  workspace's state file (`~/.local/state/teleportty-wl/main.json` and so on),
  and opening a window attaches to the same sessions again. Each window has an
  id and a name, and closed windows stay on record. At start you choose from
  the list (with `[start] windows = "restore"` the windows open at the last
  quit come back). While running, closed windows are opened from the list
  (Ctrl+Shift+L) or the palette. State is kept on Ctrl+Shift+Q and SIGTERM. A
  window whose sessions have all ended leaves the record. One window's format
  is the predecessor's window record (`pane` / `split` in `tabs[].layout`).
- **Place on the desktop**: on a desktop that keeps the places of windows
  (xdg-session-management; KDE Plasma's KWin does), the windows that come
  back after a restart (an update, `teleportty-wl msg restart`) or at a start
  with `[start] windows = "restore"` return to the virtual desktop and the
  position they had, and the window that was in use opens last, so its
  virtual desktop is the one shown. A window opened from the list or by name
  opens where you are. The desktop notes a place when its window closes, so a
  process that is killed leaves the places of the time before. The name of the
  desktop's record is kept beside the state file (`main.json.desktop-session`).
  On other desktops windows open where the desktop puts new windows.
- **Window title**: the current terminal's title (or the session's name)
  becomes the outer window's title.
- **Dragging dividers**: the border between panes can be dragged to change the
  ratio.
