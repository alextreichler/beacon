# Beacon

A minimal, fast launcher and file browser for macOS, written in pure Swift and AppKit with no dependencies.

<p align="center">
  <img src="assets/search.png" width="700" alt="Beacon search panel showing apps and files">
</p>

- Press **Option + Space** (or double-tap **Command**) to open the search panel.
- Type to find apps: matches prefixes, word initials (`vsc` finds Visual Studio Code) and substrings, and puts the apps you open most first.
- Type a path to browse files, newest first, with names coloured by type.
- **Up/Down** to move, **Return** to open, **Escape** to dismiss.
- Open the panel with nothing typed to see what you opened last.
- Type `quit`, `close` or `focus` (`win`) to act on running apps or open windows; `clip` searches your clipboard history; `eject`, `lock`, `sleep`, `caffeinate`, `screensaver`, `trash`, `emptytrash`, `dark`, `uuid` and `ip` handle common system tasks.
- Type a sum (`1920*1080`, `1_000_000`, `0xFF_00 << 4`, `512mb - 128mb`, `100 + 20%`) or unit conversion (`72f to c`, `10km to mi`, `150lb to kg`) to copy the answer.
- Type a URL (`https://…`, `http://…`, `localhost:3000`) or search bang (`g …`, `ddg …`, `gh …`) to open it in your browser, or search macOS System Settings panes (`Wi-Fi`, `Bluetooth`, `Displays`, `Login Items`, …) directly.
- Preview files with Quick Look, copy them or their path, drag them into other apps, move them to the Trash, or open them in Terminal or another app.
- Newly installed or removed apps show up immediately; no restart or re-index needed.

Requires macOS 14 or later.

## Using it

### Apps and files

The launcher behaves like a shell that starts in your home folder:

- A bare word (`doc`) shows matching apps and macOS System Settings panes (`Wi-Fi`, `Bluetooth`, `Displays`, `Privacy & Security`, `Login Items`, …) first, then matching files and folders in `~` (prefixed with `~/ · `), then files with that name anywhere in your home folder. Running apps carry a subtle dot under their icon.
- Anything with a slash is a path: `Documents/inv` is relative to `~`, while `/usr/lo` and `~/Documents/` are absolute.
- Keep typing to filter the current folder. Start the name with `.` to include hidden files.
- A folder lists its most recently modified entries first.
- The search-bar icon reflects the active mode (magnifying glass for search, folder when browsing a path, terminal for commands, globe for URLs/web bangs, equals for sums), and the status note beside it reports item counts, empty folders, loading folders and unmatched queries.
- File search uses Beacon's own index of file names in your home folder and does not depend on Spotlight. The index is built in the background the first time Beacon runs (the search field says "Indexing files…" until it is complete), saved, and from then on loaded at launch and brought up to date with whatever changed in between. Matches from other folders show which folder they are in.
- The letters that matched are drawn heavier in each row.
- When there are more rows than fit, the search field shows how many and the list scrolls.
- Each file or folder shows its modified date and size, with names coloured by type: folders blue, symlinks teal, executables green, images purple, audio and video pink, archives orange.

| Key | Action |
| --- | --- |
| **Up / Down** | Move the selection |
| **Return** | Launch an app, open a file, or step into a folder |
| **Command + Return** | Reveal the selected item in Finder |
| **Tab** or **Right** | Step into the selected folder, or complete a file name |
| **Left** or **Backspace** after a slash | Go up one folder |
| **Space** or **Command + Y** | Quick Look the selected item; arrow keys keep moving the selection underneath |
| **Command + 1** to **Command + 8** | Open the row with that number |
| **Shift + Command + C** | Copy the selected item's path |
| **Option + Command + C** | Copy the item itself, to paste into a folder, a mail or a chat |
| **Command + Delete** | Move the selected file or folder to the Trash (see below) |
| **Command + T** | Open the selected folder (or the item's folder) in your terminal app |
| **Command + O** or right-click | Show all actions, including **Open With** |
| **Option + Up / Down** | Cycle through your last 20 queries in this session |
| **Escape** | Close the preview, or dismiss the launcher |

Space only triggers Quick Look when the field is empty or ends in a slash, so it can still be typed in a name.

Command + Delete normally clears the search field, so it only moves something to the Trash while you are browsing a folder (the query contains a slash) and either nothing is typed after the last slash or you have picked a row with the arrow keys. **Move to Trash** is always available in the actions menu.

Rows can be dragged out of the launcher and dropped into other apps, like files from Finder.

You don't need to memorise these. Hover the keyboard icon at the right of the search field to see every shortcut, and after three idle seconds a line at the bottom of the panel lists the keys for the selected item (this can be turned off in Settings).

With nothing typed, the panel lists the last eight apps and files you opened through Beacon.

The first time Beacon reads Desktop, Documents or Downloads, macOS asks whether it may access that folder. Because the file index covers your home folder, expect those prompts shortly after the first launch. Hidden files, `~/Library`, and dependency or build folders such as `node_modules` are not indexed; you can leave out more folders under Settings > Files.

### Sums, units and web links

Type a calculation or unit conversion and its answer appears as the first row; **Return** copies it.

- Operators: `+ - * / %`, `^` or `**` for powers, parentheses, postfix `%` (`50%`, `200 * 15%`, `100 + 20%`, `15% of 200`), and `& | << >> ~` on whole numbers.
- Numbers can use `_` digit separators (`1_000_000`, `0xFF_00`), hex (`0xff`) or binary (`0b1010`), and size units (`512mb - 128mb`, `4gb / 512kb`; k, m, g and t are steps of 1024).
- Whole-number answers are shown with thousands separators and in hex; expressions with size units also display a human-readable size (`384 MiB`).
- Unit conversions: `72f to c`, `20c to f`, `10km to mi`, `5mi in km`, `150lb to kg`, `70kg -> lb`.
- URLs & web search bangs: type `https://…`, `http://…` or `localhost:3000` to open directly in your default browser, or `g <query>` (Google), `ddg <query>` (DuckDuckGo) and `gh <query>` (GitHub).

### Commands

A few words turn the launcher into a list of things to act on:

| Type | Lists | Return |
| --- | --- | --- |
| `quit` | Running apps | Quits the selected one |
| `forcequit` | Running apps | Force-quits it; unsaved changes are lost |
| `close` | Open windows across all apps | Closes the selected one |
| `focus` / `win` | Open windows across all apps | Raises and activates the selected window |
| `clip` | Last 50 in-memory clipboard entries | Copies the entry back (`Space` / `⌘Y` previews files and text) |
| `eject` | External disks and mounted disk images | Ejects it |
| `caffeinate` | | Toggles native macOS sleep prevention on or off |
| `trash` | | Jumps straight to `~/.Trash/` |
| `screensaver` | | Starts the macOS screen saver |
| `uuid` | | Generates and copies a UUIDv4 |
| `ip` | Active local IPv4 / IPv6 addresses | Copies the selected address |
| `lock` | | Locks the screen |
| `sleep` | | Puts the Mac to sleep |
| `emptytrash` | | Asks Finder to empty the Trash |
| `dark` | | Switches macOS between light and dark |

<p align="center">
  <img src="assets/quit.png" width="700" alt="Beacon quit command listing running applications">
</p>
<p align="center">
  <img src="assets/focus.png" width="700" alt="Beacon focus command filtering open windows">
</p>

- Keep typing to narrow a list (`quit saf`, `close inbox`, `focus term`, `clip invoice`).
- The `quit`, `forcequit`, `close` and `eject` lists stay open so you can deal with several in a row; press **Escape** when done.
- `quit` and `close` are the polite versions: an app or window with unsaved changes will still ask before closing.
- `close` and `focus`/`win` need the Accessibility permission (the same one double-tap uses), and offer to open the setting if it is missing.
- `clip` keeps entries strictly in memory (never written to disk) and skips password-manager/concealed and transient pasteboard items.
- `emptytrash` and `dark` work by asking Finder and System Events, so macOS asks once whether Beacon may control them.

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

Choose **Settings…** from the menu bar icon. Sections are listed on the left:

- **General**
  - **Show launcher on:** Screen with mouse, Screen with active window, or Primary display.
  - **Terminal:** the app Command + T opens folders in. Installed terminals are listed; **Choose…** picks any other app.
  - **Open Beacon at login:** adds or removes Beacon as a login item.
- **Shortcuts**
  - **Open launcher:** click the button and press the combination you want. It must include Command, Option or Control.
  - **Double-tap:** Off, Command, Option, Control or Shift.
  - **Show shortcut hints in the launcher:** the line of keys that appears after three idle seconds.
  - A reference list of every launcher shortcut.
- **Files:** folders to leave out of file search.
- **Appearance:** pick a theme; it applies immediately.
  - **Match System** (the default, which follows macOS light and dark mode), **Light**, **Dark**
  - **Catppuccin Mocha**, **Catppuccin Latte**, **Dracula**, **Nord**, **Gruvbox Dark**, **Gruvbox Light**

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

Option + Space works out of the box. Double-tap needs the Accessibility permission: allow Beacon under System Settings > Privacy & Security > Accessibility. Beacon notices within a couple of seconds and switches double-tap on; there is no need to restart it.

macOS ties that permission to the app's code signature. If your keychain holds an "Apple Development" certificate, `make` signs with it and the permission survives rebuilds. Otherwise the build is ad-hoc signed, macOS treats each rebuild as a new app, and the permission has to be granted again after every `make install`. To choose a certificate yourself:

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

`build/Beacon.app/Contents/MacOS/Beacon --show [query]` opens the launcher immediately, optionally with a query typed, and prints errors to the terminal. `--settings [section]` opens the settings window, optionally on a named section.

## Layout

| File | Role |
| --- | --- |
| `Beacon/AppDelegate.swift` | Entry point, menu bar item, wiring |
| `Beacon/HotkeyManager.swift` | Carbon global hotkey and the double-tap modifier monitor |
| `Beacon/LauncherPanel.swift` | The floating panel, search field and results table |
| `Beacon/AppIndexer.swift` | Scans app folders and watches them with FSEvents |
| `Beacon/FuzzyMatcher.swift` | Scoring and ranking |
| `Beacon/Settings.swift` | Saved preferences and the settings window |
| `Beacon/Theme.swift` | Themes and their colour palettes |
| `Beacon/FileBrowser.swift` | Folder listing for browse mode |
| `Beacon/Commands.swift` | `quit`, `close`, `focus`, `clip`, `caffeinate`, `uuid`, `ip` and the other commands |
| `Beacon/SystemPanes.swift` | Built-in macOS 14+ System Settings deep links |
| `Beacon/WebQuery.swift` | Direct URL (`https://…`, `localhost:…`) and web search bang (`g`, `ddg`, `gh`) parsing |
| `Beacon/ClipboardHistory.swift` | Lightweight in-memory clipboard history with Quick Look preview support |
| `Beacon/FileSearch.swift` | File-name index of the home folder, saved between launches, and search over it |
| `Beacon/Calculator.swift` | Works out sums, byte sizes and unit conversions typed into the search field |
| `tools/SelfTest.swift` | Key-press driven checks, run by `make test` |
| `tools/make-icon.swift` | Renders the app icon |
