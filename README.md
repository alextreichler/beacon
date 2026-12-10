# Beacon

A minimal, fast application launcher for macOS, written in pure Swift and AppKit with no dependencies.

- Press **Option + Space** (or double-tap **Command**) to open the search panel.
- Type to search; matches prefixes, word initials (`vsc` finds Visual Studio Code) and substrings.
- **Up/Down** to move, **Return** to launch, **Escape** to dismiss.
- Newly installed or removed apps show up immediately; no restart or re-index needed.

Requires macOS 14 or later.

## Install

Beacon is built from source. You need Apple's command-line developer tools (`xcode-select --install`).

```sh
git clone https://github.com/alextreichler/beacon.git
cd beacon
make install
open /Applications/Beacon.app
```

Beacon runs in the menu bar and has no Dock icon. To start it at login, add it under System Settings > General > Login Items.

### Double-tap Command

Option + Space works out of the box. Double-tap Command needs the Accessibility permission: allow Beacon under System Settings > Privacy & Security > Accessibility, then quit and reopen it.

The build is ad-hoc signed, so macOS treats each rebuild as a new app and the permission has to be granted again after every `make install`. To keep it across rebuilds, sign with your own certificate:

```sh
make install SIGN="Apple Development: Your Name (TEAMID)"
```

## Development

| Command | What it does |
| --- | --- |
| `make build` | Builds `build/Beacon.app` |
| `make run` | Builds and opens it |
| `make install` | Builds and copies it to `/Applications` |
| `make icon` | Regenerates the app icon (`make icon SRC=artwork.png` to use your own) |
| `make clean` | Removes `build/` |

`build/Beacon.app/Contents/MacOS/Beacon --show [query]` opens the launcher immediately, optionally with a query typed, and prints errors to the terminal.

## Layout

| File | Role |
| --- | --- |
| `Beacon/AppDelegate.swift` | Entry point, menu bar item, wiring |
| `Beacon/HotkeyManager.swift` | Carbon global hotkey and the double-tap modifier monitor |
| `Beacon/LauncherPanel.swift` | The floating panel, search field and results table |
| `Beacon/AppIndexer.swift` | Scans app folders and watches them with FSEvents |
| `Beacon/FuzzyMatcher.swift` | Scoring and ranking |
| `tools/make-icon.swift` | Renders the app icon |
