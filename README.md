# shoji

shoji is a small i3-style tiling window manager for macOS.

shoji has no dependencies and works with SIP enabled, though it does require
Accessibility permissions to function.

![Demo of shoji: windows tile as they open, move, switch to tabs, split and resize, and a second workspace opens.](docs/demo.webp)

## Features

- i3-style layouts: `splith`, `splitv`, `tabbed` and `stacking`, nested
- Workspaces, including across multiple displays
- Floating, fullscreen and `resize`
- i3 config syntax, in `~/.config/shoji/config`
- Workspaces and layouts restored after a restart
- Title bars on tabbed and stacked containers
- Animated window moves, off by default (`animation_duration`)
- cmd-tab to an app on a hidden workspace switches to that workspace

Not implemented: IPC, binding modes, the scratchpad, marks and a bar. See
[docs/i3-comparison.md](docs/i3-comparison.md) for the differences from i3.

## Install

```sh
make setup    # install config to ~/.config/shoji/config, binary to /usr/local/bin
shoji
```

Without make:

```sh
swift build -c release --product shoji
mkdir -p ~/.config/shoji
cp config.example ~/.config/shoji/config
.build/release/shoji
```

On the first launch, macOS asks for Accessibility permission. You may also have
to grant it again after a rebuild.

`$mod` is set to Option by default. `config.example` has the full set of
bindings. Without a config file, shoji uses a smaller built-in set.

shoji requires macOS 13 or later, and Swift 5.9 to build. It runs in the
foreground and logs to stderr.

## Implementation

Window control uses the public Accessibility framework (`AXUIElement`, `AXObserver`); keybindings use `CGEvent`; UI elements are drawn as `NSPanel` overlays.

Because there isn't a public API to unmap windows, we hide the apps on shoji
workspaces that aren't visible, but use a hack to move the windows into the
bottom-right corner to conceal the lag of 60-80ms on window hides. If an app
refuses `hide()` we just use the corner hack. In tabbed and stacked containers,
we simply use z-order.

shoji uses three undocumented interfaces, all in
`Sources/ShojiCore/Quarantine.swift`:

- `_AXUIElementGetWindow` returns the window-server ID of a window.
  Chromium-based apps replace a window's Accessibility element, and the ID is
  how shoji recognizes the window.
- While an app's `AXEnhancedUserInterface` attribute is true, AppKit would
  animate window moves, so shoji clears the attribute while it sets a frame.
- `com.apple.screenIsUnlocked` is a distributed notification. shoji checks its
  windows again when the screen unlocks.

## Limitations

- Mission Control shows the windows on hidden workspaces and in inactive
  tabs, and cmd-tab shows their apps.
- For an app that doesn't hide when shoji calls `hide()`, for example Steam, shoji
  only switches to its workspace when you select it with cmd-tab, not from
  the Dock or Spotlight.
- An app that doesn't allow Accessibility to resize its windows starts as
  a floating window.
- A key name is a position on a US keyboard. On another layout, `$mod+z` is
  the key where Z is on a US keyboard.
- If you set `$mod` to cmd (`Mod4`), shoji's bindings override app shortcuts
  such as cmd-W.
- After a logout shoji can't restore the session, because every window gets a
  new ID.
