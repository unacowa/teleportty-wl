# Other machines

## Panes on other machines

They run `zmx attach` through `ssh`. When the connection is lost it is tried
again after 1, 2, 4, 8, 15 seconds and then every 30 seconds. Enter in a
waiting pane, `teleportty-wl msg reconnect` (action `reconnect`), and this
machine waking from sleep try at once. So that a lost connection is noticed
within about 10 seconds, ssh is given
`-o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o ConnectTimeout=10`.
Ctrl+C in a waiting pane closes it. When the session itself has ended, the
pane closes.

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
