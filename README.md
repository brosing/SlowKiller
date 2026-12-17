# SlowKiller

A tiny macOS menu bar app for when your Mac feels slow or hot. It shows CPU, memory and swap at a glance and lets you quit the apps that are eating them in one click.

<p align="center"><img src="docs/screenshot.png" alt="SlowKiller panel" width="346"></p>

## Features

- **Menu bar readout:** `CPU% · Memory% · Swap` — turns red when the system is under pressure.
- **Live gauges:** CPU, memory and swap cards with color-coded bars (green / orange / red).
- **Top apps:** the six heaviest apps, sortable by Memory or CPU. Helper processes are grouped under their app (e.g. all of Chrome's helpers count as "Google Chrome").
- **One-click quit:** hover a row and click ✕ to quit the app. Option-click to force quit.
- **Quick fixes:** appear only when relevant — shut down running iOS Simulators, stop the Photos/media indexers (`mediaanalysisd`, `photoanalysisd`).
- **Dev services:** lists dev servers and databases listening on a port (node, Python, Postgres, MySQL, MongoDB, Redis, …) and stops them in one click.
- Never lists system essentials (Finder, Dock, WindowServer, …).

## Build

Requires macOS 13+ and the Xcode command line tools.

```sh
./build.sh          # builds to ~/Applications/SlowKiller.app (ad-hoc signed)
open ~/Applications/SlowKiller.app
```

For a signed, notarized DMG (needs an Apple Developer ID):

```sh
SIGN_ID="Developer ID Application: Your Name (TEAMID)" ./release.sh
```

`open ~/Applications/SlowKiller.app --args --show` opens the panel at launch (handy for screenshots).

## Not on the Mac App Store

The app has to signal other processes and run `killall` / `xcrun simctl`, which the App Sandbox forbids, so it is distributed directly instead.

## License

MIT
