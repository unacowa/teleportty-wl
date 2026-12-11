# teleportty-wl

[日本語](README.ja.md)

A terminal for people who work on several machines: fast, with a small memory
footprint.

![teleportty-wl: three tabs, one split, a tab calling for an answer](docs/screenshot.png)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/sync-dark.svg">
  <img src="docs/sync-light.svg" alt="Workspaces are kept in step between machines through sharing: PC 1 and PC 2 each hold the set of workspaces, and sharing (end-to-end encrypted, no account) sits between them.">
</picture>

## About

teleportty-wl keeps terminals as *sessions* that outlive their windows. Each
pane is a [foot](https://codeberg.org/dnkl/foot) terminal attached to a
[zmx](https://github.com/neurosnap/zmx) session. Closing a window, quitting,
or restarting after an update ends nothing: the sessions keep running and the
windows come back from a list.

Sessions on other machines sit in the same tabs and splits as local ones. The
set of workspaces is kept in step between machines, so work begun on one PC is
picked up on another as it was left.

## Features

- **Sessions outlive windows**: close a window or quit, and open it again
  later with every pane where it was.
- **One-time windows** (`teleportty-wl --once`) for what need not outlive
  its window: plain terminals, no session
  ([usage](docs/usage.md#one-time-windows)).
- **Windows, tabs and splits** with [Ghostty's Linux keys](docs/keys.md), all
  of them changeable.
- **Panes on other machines** over ssh, reconnecting by themselves.
- **Which pane is waiting**: a mark on the tab, a callout with the program's
  message, and one key to go to the next pane that calls
  ([program status](docs/program-status.md), OSC 7501 and OSC 9;4).
- **A palette** (Ctrl+Shift+P) for every action, the windows, and machines.
- **Sharing**: the same workspace on another computer, end-to-end encrypted,
  with no account ([sharing](docs/sharing.md)).
- **Fast and small**: one `foot --server` draws every pane, and the workspace
  around them is a few megabytes of its own.
- **foot stays foot**: fonts, colours, scrollback, search and key bindings of
  the terminal are foot's own, in `foot.ini`.
- **Signed updates** from inside the program; nothing is fetched until you ask.
- **Scriptable**: `teleportty-wl msg …` drives a running instance
  ([control from outside](docs/control.md)).

## Requirements

- Linux with a Wayland desktop
- wlroots 0.20, foot (with fcft), zmx

The released executable is built on Arch Linux and runs on distributions about
as recent. Elsewhere, [build from source](#building-from-source).

## Install

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://github.com/unacowa/teleportty-wl/releases/latest/download/install.sh | sh
```

No root: the executable goes to `~/.local/bin`, a menu entry and an icon to
`~/.local/share`. If something it needs is missing, it says what and how to
install it. `sh install.sh --uninstall` removes the three files.

Later versions are offered in the tab bar and the palette, checked against the
release key before they replace anything. More: [docs/install.md](docs/install.md).

## Quick start

```sh
teleportty-wl                 # the list of your windows, or a first window
teleportty-wl --once          # a one-time window: no session, ends when closed
```

| Key | Action |
|---|---|
| Ctrl+Shift+T / W | new tab / close the tab |
| Ctrl+Shift+O / E | split right / down |
| Ctrl+Alt+arrows | move between splits |
| Ctrl+Shift+N | new window |
| Ctrl+Shift+L | the list of windows |
| Ctrl+Shift+P | the palette |
| Ctrl+Shift+A | go to the next pane that calls |
| Ctrl+Shift+Q | quit (windows and sessions stay) |

A pane on another machine: open the palette and choose the machine, or type
its name after `Connect to machine...`.

All keys: [docs/keys.md](docs/keys.md). Starting, windows and workspaces:
[docs/usage.md](docs/usage.md).

## Configuration

`~/.config/teleportty/config.toml`:

```toml
[ui.font]
family = "Noto Sans"
size = 13

[theme]
name = "nord"            # a theme in Ghostty's format

[keys]
"ctrl+shift+g" = "palette"

[start]
windows = "restore"      # bring back the windows open last time
```

Every entry and the environment variables:
[docs/configuration.md](docs/configuration.md). The terminals' own fonts and
colours are set in `~/.config/foot/foot.ini` (`man foot.ini`).

## Documentation

| Page | Holds |
|---|---|
| [Install and updates](docs/install.md) | the installer, updates and their signature, uninstalling |
| [Usage](docs/usage.md) | starting, workspaces, windows, the tab bar, the palette, restoring |
| [Keys](docs/keys.md) | the defaults and how to change them |
| [Configuration](docs/configuration.md) | `config.toml`, environment variables, what belongs to `foot.ini` |
| [Other machines](docs/remote.md) | panes over ssh, reconnecting, the session tool (zmx or another) |
| [Program status](docs/program-status.md) | marks, callouts, OSC 7501 / OSC 9;4, notifications |
| [Sharing](docs/sharing.md) | one workspace on several computers; what is sent and to whom |
| [Control from outside](docs/control.md) | `teleportty-wl msg` |
| [Input methods and clipboard](docs/input.md) | fcitx5, selection and clipboard |
| [Design](docs/design.md) | how it is built, and the rules the source keeps |

## Building from source

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/teleportty-wl
```

Needs Zig 0.17, cargo, wlroots 0.20 and `wayland-protocols`. More, and how to
try it without a screen: [docs/design.md](docs/design.md).

## Status

Working and in daily use, and still young:

- Linux under Wayland only; X11, macOS and Windows are not planned.

## License

[MIT](LICENSE)
