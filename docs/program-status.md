# Program status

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

## The bell

- **Bell**: when a terminal that is not being looked at rings the bell, its tab
  gets a mark (gone on focus). When the whole window is not being looked at,
  the outer desktop is asked for attention too (a highlighted task bar entry,
  for example). This uses foot's `bell.urgent`. OSC 777 / 99 notifications are
  turned into desktop notifications by foot itself.
