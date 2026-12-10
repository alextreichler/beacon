# Beacon

A minimal, fast launcher and file browser for macOS, written in pure Swift and AppKit with no dependencies.

- Press **Option + Space** (or double-tap **Command**) to open the search panel.
- Type to find apps: matches prefixes, word initials (`vsc` finds Visual Studio Code) and substrings.
- Type a path to browse files, newest first, with names coloured by type.
- **Up/Down** to move, **Return** to open, **Escape** to dismiss.
- Open the panel with nothing typed to see what you opened last.
- Preview files with Quick Look, copy their path, or open them in Terminal or another app.
- Newly installed or removed apps show up immediately; no restart or re-index needed.

Requires macOS 14 or later.

## Using it

### Apps and files

The launcher behaves like a shell that starts in your home folder:

- A bare word (`doc`) shows matching apps first, then matching files and folders in `~`.
- Anything with a slash is a path: `Documents/inv` is relative to `~`, while `/usr/lo` and `~/Documents/` are absolute.
- Keep typing to filter the current folder. Start the name with `.` to include hidden files.
- A folder lists its most recently modified entries first.
- Each file or folder shows its modified date and size, with names coloured by type: folders blue, symlinks teal, executables green, images purple, audio and video pink, archives orange.

| Key | Action |
| --- | --- |
| **Up / Down** | Move the selection |
| **Return** | Launch an app, open a file, or step into a folder |
| **Command + Return** | Reveal the selected item in Finder |
| **Tab** or **Right** | Step into the selected folder, or complete a file name |
| **Left** or **Backspace** after a slash | Go up one folder |
| **Space** or **Command + Y** | Quick Look the selected item; arrow keys keep moving the selection underneath |
| **Shift + Command + C** | Copy the selected item's path |
| **Command + T** | Open Terminal in the selected folder (or the item's folder) |
| **Command + O** or right-click | Show all actions, including **Open With** |
| **Escape** | Close the preview, or dismiss the launcher |

Space only triggers Quick Look when the field is empty or ends in a slash, so it can still be typed in a name.

With nothing typed, the panel lists the last eight apps and files you opened through Beacon.

The first time you browse into Desktop, Documents or Downloads, macOS asks whether Beacon may access that folder.

### Editing keys

The search field accepts terminal-style keys:

| Key | Action |
| --- | --- |
| **Ctrl-W** | Delete the word (or path segment) before the caret |
| **Ctrl-U** / **Ctrl-K** | Delete to the start / end of the line |
| **Ctrl-A** | Select all |
| **Ctrl-E** | Move to the end |
| **Ctrl-B** / **Ctrl-F** | Move back / forward one character |
| **Ctrl-D** / **Ctrl-H** | Delete forward / backward |
| **Ctrl-N** / **Ctrl-P** | Next / previous result |
| **Ctrl-C** | Dismiss |

### Settings

Choose **Settings…** from the menu bar icon to change the shortcuts:

- **Open launcher:** click the button and press the combination you want. It must include Command, Option or Control.
- **Double-tap:** Off, Command, Option, Control or Shift.
- **Open Beacon at login:** adds or removes Beacon as a login item.

To use **Command + Space**, first free it from Spotlight under System Settings > Keyboard > Keyboard Shortcuts… > Spotlight, then record it in Beacon's settings.

## Install

Beacon is built from source. You need Apple's command-line developer tools (`xcode-select --install`).

```sh
git clone https://github.com/alextreichler/beacon.git
cd beacon
make install
open /Applications/Beacon.app
```

Beacon runs in the menu bar and has no Dock icon. To start it at login, tick **Open Beacon at login** in its settings.

### Double-tap permission

Option + Space works out of the box. Double-tap needs the Accessibility permission: allow Beacon under System Settings > Privacy & Security > Accessibility, then quit and reopen it.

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
| `make test` | Drives the launcher with synthetic key presses and checks the results |
| `make clean` | Removes `build/` |

`build/Beacon.app/Contents/MacOS/Beacon --show [query]` opens the launcher immediately, optionally with a query typed, and prints errors to the terminal. `--settings` opens the settings window.

## Layout

| File | Role |
| --- | --- |
| `Beacon/AppDelegate.swift` | Entry point, menu bar item, wiring |
| `Beacon/HotkeyManager.swift` | Carbon global hotkey and the double-tap modifier monitor |
| `Beacon/LauncherPanel.swift` | The floating panel, search field and results table |
| `Beacon/AppIndexer.swift` | Scans app folders and watches them with FSEvents |
| `Beacon/FuzzyMatcher.swift` | Scoring and ranking |
| `Beacon/Settings.swift` | Saved preferences and the settings window |
| `Beacon/FileBrowser.swift` | Folder listing for browse mode |
| `tools/SelfTest.swift` | Key-press driven checks, run by `make test` |
| `tools/make-icon.swift` | Renders the app icon |
