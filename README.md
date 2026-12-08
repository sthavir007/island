# Island

A Spotify "Dynamic Island" for the MacBook notch.

- Collapsed: album art beside the notch while music plays.
- Hover or click: springs out of the notch (the same motion as macOS's own volume HUD) into a card with title, artist, seek bar and prev / play / next.
- Click the card to open Spotify; two-finger swipe for next / previous; triple-click to hide until Spotify is opened again.
- Makes room for macOS's own island (timers, calls) when it shows.

## Build

```sh
./build.sh   # builds, installs and starts the LaunchAgent com.sthavir.island
```

Single `main.swift`, `swiftc` only. Uses Spotify's AppleScript + playback notifications.
