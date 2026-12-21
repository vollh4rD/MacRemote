# MacRemote

Use the apps on your Mac from your iPhone, from any network. Pick an app, see its window live, and type into it.

MacRemote is a small menu-bar app for macOS plus a web app for the iPhone. It's built for the common case of
*typing into something on your Mac while you're away from it*: a chat, a terminal, an AI assistant.

- **Pick any app or window** from a searchable list with app icons.
- **Live view that stays readable.** The Mac sends only the part of the window you're looking at, at full sharpness.
  - **Cursor view** follows the text field you're typing in.
  - **Window view** shows everything.
  - Pinch with two fingers to zoom.
- **Typing dock.** Send = text + Return, Insert = text only. With the box empty, Send presses Return. Dictation from the
  iPhone keyboard works. The keyboard stays up between sends.
- **Special keys.** ↩ esc ⇥ ⌫ arrows ⌃C ⇧↩ ⌘↩ ⌘A ⌘Z ⌘C ⌘V space PgUp PgDn. Hold ⌫ or an arrow to repeat.
- **Touch control.** Tap = click, double-tap = double-click, long-press = right-click, one-finger drag = scroll the app.
- **CLI mode.** Terminal sessions from Ghostty, Terminal, iTerm and more, rendered as real text on the phone and
  reflowed to its size.
  - Claude Code / Codex menus become tap buttons.
  - Works even while the Mac is locked.
- **Private by design.** The server only listens on `127.0.0.1`, you reach it over [Tailscale](https://tailscale.com),
  and every request needs an access key.

```
iPhone Safari ──HTTPS over Tailscale──▶ tailscale serve ──▶ 127.0.0.1:8765 ──▶ MacRemote.app (menu bar)
                                                                               ├─ ScreenCaptureKit: crop of one window → JPEG
                                                                               ├─ Accessibility + CGEvent: focus, paste/type, keys, clicks
                                                                               └─ TerminalHub ◀─unix socket─ macremote agent ◀─pty─ zsh / claude / codex
```

## Requirements

- macOS 14 or later, with the Xcode Command Line Tools (`xcode-select --install`)
- An iPhone with Safari
- Tailscale on both devices (free for personal use)

## Install

```bash
git clone https://github.com/vollh4rD/MacRemote.git
cd MacRemote
./build.sh --install        # builds, installs to /Applications, launches it
```

A phone icon appears in the menu bar. Then allow MacRemote in **System Settings → Privacy & Security**:

| Setting | Needed for |
| --- | --- |
| **Accessibility** (called *System & App Protection Override* on newer macOS). Add the app with **+**. | Typing, keys, clicks |
| **Screen & System Audio Recording** | Live view (typing works without it) |

The build is signed with your Apple Development certificate when you have one, so these permissions survive rebuilds.
Otherwise it's signed ad hoc, and you'll have to allow them again after each rebuild.

Turn on **Open at Login** in the MacRemote menu so it's always running.

## Reach it from anywhere

1. Install Tailscale on the Mac (`brew install --cask tailscale-app`, or the Mac App Store) and on the iPhone, and sign in
   to the same account on both.
2. Publish MacRemote to your tailnet only:
   ```bash
   /Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg 8765
   ```
   It prints an address like `https://your-mac.your-tailnet.ts.net`. The first time, it may ask you to enable Serve/HTTPS
   for your tailnet. Follow its link.
3. On the iPhone, open that address in Safari.
4. On the Mac, choose **MacRemote → Copy Access Key** and paste it on the phone (Universal Clipboard).
5. In Safari, tap Share → **Add to Home Screen** for a full-screen app.

Don't use `tailscale funnel`. That would put the page on the public internet.

## Using it

- **Top bar:** the current app (tap to switch), the connection dot, the **Cursor / Window** view switch, and ⋯ settings.
- **Live view:**
  - **Cursor** shows the area around where you're typing, using the focused field and caret that the app reports
    through Accessibility. Chromium/Electron apps (Slack, Teams, Obsidian…) only report this while they're the front
    app, so MacRemote remembers the last place it saw. If an app reports nothing, Cursor view shows the bottom-centre
    of the window.
  - Pinching in **Cursor** view sets how close it follows; reset it under ⋯ → *Cursor view zoom*.
  - Pinching in **Window** view zooms into that spot, and two fingers pan.
- **Settings (⋯):**
  - Paste vs Type. Paste is instant and keeps line breaks; Type sends keystrokes, for apps that block pasting.
  - Whether the keyboard's Return key sends or adds a new line.
  - Live view on/off, and a data saver.

## CLI mode (terminals)

The `macremote` agent sits between your terminal app and your shell. It runs zsh (or a command) inside a
pseudo-terminal it owns and passes every byte through untouched, so the terminal looks and behaves as before. A copy of
the output streams to MacRemote, and phone input goes back into the same session. No screen capture and no simulated
keystrokes are involved, so it **works while the Mac is locked**.

**Connect terminals:**
- Turn on **Connect New Terminals Automatically** in the MacRemote menu, or run `macremote install-shell`. That adds a
  small guarded block to the top of `~/.zshrc` and keeps a backup at `~/.zshrc.macremote-backup`. New tabs in Ghostty,
  Terminal, iTerm, kitty, WezTerm and Alacritty then connect on their own.
  - Ghostty's and kitty's shell integration is re-loaded inside, so their features keep working.
  - Skip it for one shell with `MACREMOTE_DISABLE=1`. Undo it with `macremote uninstall-shell`.
- Or share one session by hand: run `macremote` (wraps your shell) or `macremote claude` (wraps a command).
- **Not wrapped automatically:** Warp, VS Code/Cursor, JetBrains and the Claude app's terminal. They set up the shell
  themselves in a way the wrapper can't pass on. Warp tabs, for example, get stuck on "Starting zsh…". Their windows still
  appear under **Terminal windows (screen view)**.

**On the phone:** ▾ → **Terminals** lists every connected session, with its terminal app, folder and what's running.
Agents get an **AI** badge (Claude Code, Codex, Gemini, Aider…).

- **Phone fit:** while you're viewing, the session is resized to the phone's columns and rows, so TUIs reflow. The Mac
  tab shows that narrower layout meanwhile.
  - It goes back to the Mac's size when you leave, when you type or click on the Mac, or a minute after the phone
    stops watching. The terminal's automatic replies to the program and mouse movement don't count as using the Mac.
  - While the Mac has it, the phone shows the Mac's layout at a readable size that you can pan around. Typing, a key,
    an option button or a tap on the phone takes it back.
  - The phone always draws at the session's real size, so what you see matches what the program drew.
- **Typing:**
  - **Live** (⌨, default): every key goes straight through.
  - **Compose** (✎): write with autocorrect and dictation. **Send** pastes it as one block and presses Return;
    **Insert** pastes only.
- **Keys:** esc ⇥ ⇧⇥ ↑ ↓ ← → ⏎, sticky **ctrl** / **alt** (they apply to the next key you type), ⌃C ⌃D ⌃R ⌃L, 1–4,
  y n /, ⌫, PgUp PgDn.
- **Prompt buttons:** when a menu or question is on screen, its answers appear as buttons above the keys:
  - Numbered menus (`❯ 1. Yes / 2. … / 3. No`) send the number.
  - Arrow-key menus (`❯ No, exit / Yes, I trust this folder`) move the selection and press Enter.
  - `[y/N]` questions get Yes / No, and "Esc to cancel / interrupt" gets **Esc**.
- **Pinch** changes the font size (and so the columns). Swipe to scroll back. Reloading the page, or MacRemote
  restarting, keeps the recent history: each agent remembers its last 256 KB.

## Things to know

- **The Mac must be awake and unlocked** for the app/window view (not for CLI mode). macOS doesn't let apps type into the lock screen. MacRemote keeps the Mac from
  idle-sleeping. **Keep Display Awake** in its menu also stops the display from sleeping (and therefore locking). That's
  convenient, but it leaves the Mac unlocked wherever it is.
- A MacBook with the lid closed sleeps unless it's on power with an external display.
- macOS may occasionally ask you to confirm Screen Recording again. Until you click Allow on the Mac, the live view stops,
  but typing keeps working.
- Paste mode briefly uses the clipboard, then puts back what was there.
- Every remote action is logged (app name and character count, never the text) to `~/Library/Logs/MacRemote.log`.
  It's also under **Show Activity Log** in the menu.
- **"502 Bad Gateway"** on the phone means Tailscale is fine but MacRemote isn't running. Open it again.
- **Rotate the access key:** quit MacRemote, delete `~/Library/Application Support/MacRemote/access-key`, relaunch,
  and paste the new key on the phone.
- **Change the port:** `defaults write local.macremote port -int 9000`, relaunch, and update `tailscale serve`.
- **Stop remote access:** `/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --https=443 off`.

## Project layout

| Path | What |
| --- | --- |
| `Sources/AppDelegate.swift` | Menu bar item, permissions, About, Open at Login |
| `Sources/HTTPServer.swift` | Tiny HTTP/1.1 server (Network.framework) |
| `Sources/Router.swift` | API routes and access-key check |
| `Sources/Windows.swift` | Lists apps and windows |
| `Sources/Focus.swift` | Finds the focused field / caret for Cursor view |
| `Sources/Capture.swift` | Window capture and cropping (ScreenCaptureKit) |
| `Sources/Input.swift` | Focus, paste/type, keys, clicks, scrolls |
| `Sources/Support.swift` | Access key, permissions, power, lock state, logging, images, shell hook toggle |
| `Sources/TerminalHub.swift` | Accepts `macremote` agents on a Unix socket, buffers output, streams sessions (SSE) |
| `Agent/main.swift` | The `macremote` terminal agent (pty relay, `install-shell` / `uninstall-shell`) |
| `web/index.html` | The iPhone web app (single file) |
| `web/vendor/` | xterm.js 6.0 + fit add-on (MIT, see `LICENSE-xterm.txt`) for CLI mode |
| `Resources/` | App icon and home-screen icon (regenerate with `swift scripts/make-icon.swift`) |
| `build.sh` | Build, sign, and install |

### API (all under `/api`, header `X-Key: <access key>`)

| Method & path | Does |
| --- | --- |
| `GET /api/status` | Lock state, permissions, Mac name |
| `GET /api/apps` | Apps with windows |
| `GET /api/frame?wid=&maxw=&maxh=&q=[&follow=1&fw=][&rx=&ry=&rw=&rh=]` | JPEG of a window or region. Response headers `X-Region` and `X-Window` describe the crop. |
| `POST /api/text {pid, wid, text, mode: paste\|type, enter}` | Insert text, optionally press Return |
| `POST /api/key {pid, wid, key, mods, repeat}` | Press a key or shortcut |
| `POST /api/click {pid, wid, x, y, button, count}` | Click at window-relative 0–1 coordinates |
| `POST /api/scroll {pid, wid, x, y, dx, dy}` | Scroll |
| `POST /api/focus {pid, wid}` | Bring a window to the front |
| `GET /api/terminals` | Connected terminal sessions, and whether the shell hook is installed |
| `GET /api/terminals/stream?id=&from=` | Server-Sent Events: `meta`, replayed + live `out` (base64), `live`, `end` |
| `POST /api/terminals/input {id, data}` | Write to the session, as if typed |
| `POST /api/terminals/resize {id, cols, rows}` / `{id, restore: true}` | Fit the session to the phone / give it back |

## License

[MIT](LICENSE)
