# Configuration

## Settings

`~/.config/teleportty/config.toml` (`TELEPORTTY_CONFIG` for another place). It
is the predecessor's file, and only the entries that mean something here are
read. A line that cannot be used is skipped, with the reason on standard error.

| Entry | Meaning |
|---|---|
| `[ui.font] family / size` | the text of the tab bar and of the panes' lines |
| `[theme] name` | a theme in Ghostty's format; an absolute path names the file (`~/.config/teleportty/themes`, `~/.config/ghostty/themes`, `$XDG_DATA_DIRS/ghostty/themes`). Used for the tab bar, the panes' lines, the dividers and the palette (not for the terminals) |
| `[theme] background / foreground / accent` | override the theme. The tab bar's colours are made from these |
| `[theme] once = "#rrggbb"` | the colour mixed into the tab bar of a [one-time window](usage.md#one-time-windows); without it the theme's magenta (palette 5, else 13) |
| `[theme] inactive_opacity` | how strong a pane without focus stays (0.5..1.0) |
| `[theme] blur = true` | ask the desktop to blur what is behind the window (where it has `ext-background-effect-v1`, such as KDE Plasma 6). For terminals made translucent with `alpha` in `foot.ini`. The desktop does the blurring; no GPU is used here |
| `[terminal] command` | what a new session runs first (also given to sessions on other machines) |
| `[keys] "key" = "action"` | on top of the defaults; `"none"` removes. Actions: `new_tab` `close_tab` `next_tab` `previous_tab` `last_tab` `goto_tab N` `new_split right|down` `palette` `goto_split left|right|up|down` `toggle_split_zoom` `new_window` `new_once_window` `close_window` `window_list` `rename_window` `delete_window` `move_tab` `move_tab new` `reconnect` `next_attention` `quit` |
| `[attention] program_status = false` | do not read program status |
| `[attention] blink = false` | the marks of the tabs do not fade in and out |
| `[attention] callout = false` | no callout under a tab by itself (the pointer still shows it) |
| `[share] relays = ["wss://…"]` | the relays for sharing (instead of the built-in list) |
| `[session] attach = "zmx attach {name}"` | the command that attaches to a session ([the session tool](remote.md#the-session-tool)) |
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
