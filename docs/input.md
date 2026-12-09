# Input methods, clipboard, keyboard and scale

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
- **Key layout**: the outer desktop's layout is used as it is (or
  `[keyboard] layout` if written).
- **Key repeat**: rate and delay follow the outer desktop's setting (and follow
  a change at once). Where the desktop does not say: 25 per second / 600 ms.
- **Scale**: drawn at the scale the outer desktop wants for the window
  (fractional-scale-v1), with viewporter keeping the window's apparent size.
  Changes are followed.
