# Sharing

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
- When each session was last looked at ([the palette](usage.md#palette)) is shared as one document:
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

Sharing through the public relays can be checked with
`tools/public-relay-test.sh` (two test instances and a throw-away UUID).
