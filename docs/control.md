# Control from outside

## Control from outside

The control socket is `$XDG_RUNTIME_DIR/teleportty-wl-main.sock`. What runs
inside the window is also given `TELEPORTTY_SOCK`. The `main` in the socket's
name differs per workspace ([usage](usage.md#starting-and-workspaces)).

```sh
teleportty-wl msg dump                 # the layout as JSON
teleportty-wl msg new-tab | close-tab | next-tab | prev-tab | goto-tab N | last-tab
teleportty-wl msg split right|down
teleportty-wl msg focus left|right|up|down
teleportty-wl msg zoom | quit
teleportty-wl msg new-window [NAME] | close-window | window N   # add a window (with a name) / close / make window N the target
teleportty-wl msg new-window --once [NAME]               # add a one-time window (no sessions; see usage)
teleportty-wl msg quit --force | restart --force         # without asking, where one-time terminals would end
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
