<p align="center">
  <img src="./assets/icon.png" width="108" height="108" alt="Beacon app icon">
</p>

<h1 align="center">Beacon</h1>

<p align="center">
  A fast, minimal macOS launcher and file browser written in pure Swift and AppKit — zero dependencies.
</p>

<p align="center">
  <img src="./assets/search.png" width="700" alt="Beacon search panel showing apps and files">
</p>

## Features

- **Instant App & Settings Search** — Matches prefixes, substrings, and initials (`vsc` → Visual Studio Code), ranks by usage, and deep-links macOS System Settings (`Wi-Fi`, `Displays`, `Login Items`).
- **Spotlight-Free File Index & Browser** — Built-in home-folder index plus shell-style path navigation (`Documents/`, `/usr/local`), Quick Look (`Space` / `⌘Y`), and drag-and-drop.
- **App & Window Actions** — Switch windows (`focus` / `win`), close windows (`close`), quit apps (`quit`), or run system commands (`clip`, `dark`, `caffeinate`, `eject`, `lock`, `uuid`, `ip`).
- **Calculator, Units & Web Bangs** — Evaluate math, bitwise, percentages, byte sizes (`512mb - 128mb`), and unit conversions (`72f to c`, `10km to mi`), or jump to URLs (`localhost:3000`) and bangs (`g`, `ddg`, `gh`).
- **Local & OpenAI-Compatible Ask AI** — Type `ai <question>` (with optional `@clip` clipboard context) to stream answers and code blocks from your `llama.cpp`, Ollama, LM Studio, or OpenAI-compatible server into a themed floating window.
- **Themes** — System Light/Dark, Catppuccin, Dracula, Nord, and Gruvbox.

## Install

Requires **macOS 14+** and Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/alextreichler/beacon.git
cd beacon
make install
open /Applications/Beacon.app
```

Press **⌥ Space** (or double-tap **⌘**) to open Beacon. Double-tap, `focus`, and `close` require **System Settings → Privacy & Security → Accessibility**. `make` signs automatically with an *Apple Development* certificate if one is in your keychain so permissions persist across rebuilds (`make install SIGN="Apple Development: ..."`).

## Commands

Type a command and keep typing to filter (`focus agy`, `quit saf`, `clip invoice`):

<p align="center">
  <img src="./assets/quit.png" width="700" alt="Beacon quit command listing running applications">
</p>
<p align="center">
  <img src="./assets/focus.png" width="700" alt="Beacon focus command filtering open windows">
</p>

| Command | Action |
| --- | --- |
| `focus` / `win` | Switch to an open window across any app |
| `close` | Close open windows (stays open for batching) |
| `quit` / `forcequit` | Quit or force-quit running apps (stays open for batching) |
| `clip` | Search last 50 in-memory clipboard items (skips concealed/passwords) |
| `eject` | Eject external disks and disk images |
| `caffeinate` | Toggle macOS sleep prevention |
| `dark` | Toggle macOS Light / Dark appearance |
| `uuid` / `ip` | Copy a generated UUIDv4 or active local IP address |
| `trash` / `emptytrash` | Browse `~/.Trash/` or empty the Trash |
| `lock` / `sleep` / `screensaver` | Lock screen, sleep Mac, or start screen saver |
| `ai` / `ai <question>` | Open a floating LLM answer window (`@clip` attaches latest clipboard text) |

## Ask AI

Point **Settings → AI** at any local (`llama-server`, Ollama, LM Studio, vLLM) or OpenAI-compatible (`/v1/chat/completions`) endpoint:

- **Server URL** — Base host such as `http://my-server.local:9931` or `http://localhost:11434` (trailing `/v1` is normalized automatically).
- **API Key** *(optional)* — Stored in the macOS Keychain and sent as `Authorization: Bearer`.
- **Model** *(optional)* — Leave blank for single-model servers like `llama-server`, or click **Test Connection** to fetch available model IDs from `/v1/models`.
- **Clipboard Context** — Include `@clip` in `ai explain @clip`, or choose the second **Ask AI with Clipboard** (`⌘2`) row when text is on your clipboard.
- **File & Folder Context (`⌘I`)** — Press `⌘I` (or `⌘O` → **Ask AI about File/Folder…**) on any file, folder, or `clip` row—or drag a file onto an open chat window—to attach smart excerpts (head + tail for large logs, directory listings for folders, metadata for binaries).

| Chat Window Key | Action |
| --- | --- |
| `↩` / `⇧↩` | Send follow-up / insert newline |
| `⇧⌘K` | Copy latest fenced code block |
| `⇧⌘C` | Copy full Markdown transcript |
| `⌃⌘T` | Pin / unpin always-on-top (unpinning shows Beacon in the Dock) |
| `⌘,` | Open **Settings → AI** |
| `⎋` / `⌘W` | Stop streaming or close window |

## Shortcuts

| Key | Action |
| --- | --- |
| `↑` `↓` / `↩` | Navigate results / open or step into folder |
| `⌘1` – `⌘8` | Open result by row number |
| `⌘↩` | Reveal in Finder |
| `⇥` / `→` / `←` | Step into folder (or autocomplete) / go up one folder |
| `Space` / `⌘Y` | Quick Look preview |
| `⇧⌘C` / `⌥⌘C` | Copy path / copy file |
| `⌘T` | Open folder in Terminal |
| `⌘I` | Ask AI about selected file, folder, or clipboard entry |
| `⌘⌫` | Move file to Trash (while browsing a path) |
| `⌘O` | Open actions menu (**Open With**, etc.) |
| `⌥↑` `⌥↓` | Cycle query history |
| `⎋` | Close preview or dismiss |

The search field also supports terminal keys (`Ctrl-W`, `Ctrl-U`, `Ctrl-K`, `Ctrl-A`, `Ctrl-E`, `Ctrl-N`, `Ctrl-P`).

## Development

```sh
make build    # Build build/Beacon.app
make run      # Build and launch
make test     # Run synthetic key-press self-tests
make icon     # Regenerate app icon (optional: SRC=artwork.png)
make clean    # Remove build/
```
