# Discord Overlay for Omarchy

A Discord-style in-game overlay for the Omarchy shell, with four widgets that
float on top of every workspace:

- **Voice**: who's in your voice channel. People light up while talking, with
  mute and deafen icons, and a red LIVE tag on anyone streaming.
- **Stream**: everyone else's Go Live streams, tiled to fit (auto grid, side by
  side, or stacked). When you leave the Discord workspace while watching a
  stream, the overlay presses Discord's own **Pop Out** button, hides the
  pop-out window on a special workspace, and crops each stream out of it. Go
  back to Discord and the stream drops back into the main window.
- **Cameras**: everyone's webcam in the call, tiled the same way as streams.
  It comes from the same hidden pop-out, so it also works in calls where
  nobody is streaming. Your own camera is left out unless you turn on
  **Include mine** in settings.
- **Controller**: a live drawing of your gamepad, PlayStation or Xbox style
  depending on what's plugged in.

The overlay is click-through and steps aside while the main Discord window is
on screen. Settings let you show it always or only while a game is running.

## Install

```bash
omarchy plugin add https://github.com/Ynnad242/omarchy-discord-overlay --enable
```

### Edit-mode keybinding

Add to `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + TAB", "Discord overlay", [[omarchy-shell shell summon ynnad.discord-stream '{"action":"edit"}']])
```

In edit mode you can drag widgets, resize the stream from its corner, remove
widgets with ×, and open settings with ⚙. Press Esc or Super+Tab when done.

### Bar icon

The plugin also adds a Discord icon to the bar: left-click turns the overlay on
and off, right-click opens edit mode. `--enable` asks which bar section to put
it in; you can also add **Discord Overlay** from the bar's widget settings.

## Requirements

- **Voice widget**: just a running Discord desktop client. The first time, Discord
  asks you to authorize the StreamKit overlay app; the token is saved to
  `~/.local/state/discord-overlay-token.json`.
- **Stream and camera widgets**: Discord has to expose its accessibility tree, so launch it
  with:

  ```bash
  env ACCESSIBILITY_ENABLED=1 discord --force-renderer-accessibility
  ```

  (Update your Discord keybinding and `.desktop` file to match.) Also needs
  `python-gobject` and `at-spi2-core`. Add this window rule to
  `~/.config/hypr/hyprland.lua` so the hidden pop-out keeps rendering:

  ```lua
  hl.window_rule({ name = "discord-popout-render", match = { class = "^discord$", initial_title = "^Discord Popout$" }, render_unfocused = true })
  ```

- **Controller widget**: read access to `/dev/input/event*`, which the
  logged-in user normally has. No extra Python packages.

Layout and settings are saved in `~/.local/state/discord-stream-overlay.json`.

If auto pop-out stops working after Discord updates itself, Discord probably
restarted without the accessibility flag. The overlay's settings (⚙ in edit
mode) will say so and offer a **Restart Discord with accessibility** button.

## Discord version

Last tested with **Discord 1.0.174**. See [CHANGELOG.md](CHANGELOG.md) for the
Discord version each release was tested with.

This isn't affiliated with Discord. It uses Discord's local RPC and
accessibility interfaces, which could change with any Discord update.

## Works with Jarvis

If you also run [Jarvis](https://github.com/Ynnad242/omarchy-dashboard), the
overlay shares your voice channel with it and hides its widgets while Jarvis is
on screen. Without Jarvis, nothing changes.

## License

MIT, see [LICENSE](LICENSE).
