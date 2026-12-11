# Install and updates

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
([design.md](design.md#build-and-run)).

This first download is protected by HTTPS only. Later updates check a signature
([below](#updates)).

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

### Development builds

Every push to `main` is built and published as the development build, in the
release named `dev` (a prerelease: the installer and the looking for updates
never see it). It is installed by a command only:

```sh
teleportty-wl msg update check --dev   # is there a newer one? (`msg update` then says: dev available X.Y.Z-dev.N)
teleportty-wl msg update apply --dev   # fetch it and replace the executable
teleportty-wl msg restart              # start again as it
```

Nothing looks for development builds by itself, and neither the tab bar nor
the palette offers one; once one is fetched, the tab bar says `Restart to
apply` as for a release. Its version is `X.Y.Z-dev.N` (N: the number of
commits it was built from), and it is signed with the release key as
`dev.json`. Among builds of the same X.Y.Z a higher N is newer and a release
is older than any; an older build is never taken. The next release (a higher
X.Y.Z) is offered to a development build as to any other version, which is
the way back. To go back to the release of the same X.Y.Z, run the installer
again.

`[update] check = false` stops the looking. It also does not look when the
directory of the executable cannot be written (installed by a package), or when
built by oneself without `-Drelease=true` (the version is `X.Y.Z-dev`). The
network is used by a child process (`teleportty-wl update check|apply
[--dev]`) through curl.
