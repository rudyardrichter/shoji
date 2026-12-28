# Differences from i3

shoji reads i3's config syntax. It warns about a directive it doesn't
implement and loads the rest of the file, so most i3 configs load. It skips
a `mode` or `bar` block whole.

## Not implemented

- IPC: `i3-msg`, the `i3ipc` libraries and event subscriptions. Keybindings
  and the config file are the only inputs.
- Binding modes. `config.example` binds `$mod+Ctrl+h/j/k/l` to the four
  commands of i3's default `resize` mode.
- The scratchpad.
- Marks, and command criteria such as `[class="…"] focus`. A command acts on
  the focused window.
- `assign` and `no_focus`. `for_window` only supports `floating enable`,
  matched by `app=` and `title=`.
- A bar. The menu bar item shows the name of the current workspace.
- Window borders. A window in a split without a title bar doesn't show that
  it has focus.
- Moving and resizing windows with the mouse (`floating_modifier`, tiling
  drag). shoji puts a dragged tiled window back in its tile.
- `focus parent` and `focus child`, `focus_wrapping`, `sticky`,
  `fullscreen global`, `move position`, `swap`, renaming a workspace,
  `include`, `title_align`, `default_orientation`, `focus_follows_mouse`,
  `mouse_warping` and `popup_during_fullscreen`.
- Command chains (`cmd1; cmd2`). A binding runs one command.

## Partly implemented

| Feature | What shoji does |
| --- | --- |
| `resize` | i3's syntax and defaults. A tiled window keeps at least 100 points along the resize axis. |
| `workspace N output …` | The workspace is matched by its whole name. At startup, a workspace from the saved session goes back to its saved display, whatever the config assigns. |
| `move container to …` | As in i3, focus doesn't follow a window to another display, except when it was the last one on its workspace. |
| `layout toggle` | Every form is `layout toggle split`. |
| `fullscreen`, `floating` | Every form toggles, `enable` and `disable` included. |
| `kill` | Closes the focused window, not a container. |
| `gaps` | `inner` and `outer` only. |
| `default_border` | `normal` draws title bars on split windows too. |
| `title_format` | One format for every window. |
| `exec_always` | Runs at startup, not on reload. |
| `bindcode` | Read as `bindsym`. Numeric key codes don't work. |
| `--release` | Ignored. |
| `restart` | Same as `reload`. If you quit and start shoji, it puts each window back on its workspace. |

## macOS

- macOS can't unmap a window, so shoji hides the app or moves the window to
  a corner of the screen. Those windows appear in Mission Control and
  cmd-tab.
- shoji leaves a minimized window out of the layout.
- macOS doesn't have an urgency hint, so shoji ignores `client.urgent`.
- An output is a display. Its name is the one `NSScreen.localizedName` gives,
  such as "Built-in Retina Display".

## Extensions

- `LeftAlt` and `RightAlt` are modifiers for one Option key. `Mod1` is either.
- `rename` edits a window's title in its title bar.
- `title_format` accepts `{title}` and `{app}`, and `title_height` sets the
  bar height in points.
- `animation_duration <ms>` animates tiled windows to their new frames over
  that many milliseconds. 0, the default, turns it off.
