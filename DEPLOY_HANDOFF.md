# TailRemote Custom Fork — MacBook Air Agent Deployment Handoff

- **Repository**: `https://github.com/mmllmmll8/tailremote.git`
- **Release Tag**: `v2.3.1-custom.5` (based on upstream `LewisOrton/tailremote` `v2.3.1`)
- **Target Host**: macOS 13+ MacBook Air (Apple Silicon or Intel)
- **Primary Client**: iPad (Touch-only Safari PWA with Doubao Voice Input, or Magic Keyboard / another Mac)

---

## What Is Included in This Custom Build

Compared to upstream `v2.3.1`, this version includes:

1. **Auto-Matched Temporary Mirrored Virtual Display (iPad 1:1 Full-Screen)**
   - When a non-phone client (e.g. iPad) connects, the viewer reads the exact viewport resolution & Retina scale and automatically requests a **temporary** mirrored virtual display (`POST /api/displays` with `temporary: true`).
   - Built-in `Color LCD` mirrors onto `TailRemote Display` during the session (only one unified desktop, works whether the MacBook lid is open or closed).
   - ~3 seconds after the last viewer disconnects (or on app quit), the temporary virtual display is automatically removed and the MacBook Air returns to its native full-screen resolution. Temporary displays are never persisted to `settings.json`.
   - Reserves a `28px` bottom safe-area clearance on touch devices (`body.touch-mode #stage`) so the macOS Dock sits cleanly above the iPadOS Home Indicator / bottom exit gesture zone without triggering accidental PWA exits.
2. **Cleaner iPad Top Toolbar**
   - Removed the floating bottom circular keyboard button (`#dockKeyboard`) that overlapped the macOS Dock.
   - Moved the touch keyboard toggle (`#keyboardButton`) into the top auto-hiding `#toolbar` next to the Mouse button, and added a one-tap **Reload (`#reloadButton`)** icon button in `#toolbar` for quick refresh in standalone iPad PWA mode.
3. **iPad Magic Keyboard & Input Reliability Fixes**
   - Automatically reclaims keyboard focus onto `#stage` when focus is stranded on UI buttons (toolbar/reveal bar) or when returning to the PWA from another app/lock screen.
   - Added `event.key` / `event.keyCode` fallback when iPadOS WebKit emits empty or `"Unidentified"` `event.code`.
   - **Cross-Device Clipboard Sync disabled by default on iPad/touch (`tailremote.clipboardSync`)**: `Cmd+C` and `Cmd+V` pass straight through to macOS with 0 ms delay—no focus hijacking to `pasteCatcher`, no iPadOS system Paste callout, and no `"Copied on Mac"` toast popups. Can be re-enabled anytime in the top **Stream** settings panel (`跨设备剪贴板`).
   - Host inbound DataChannel messages dispatch via strict FIFO `DispatchQueue.main.async`.
   - Fixed soft keyboard non-cancelable Backspace and `stage.blur` composition cancellation.
4. **Left-Side Draggable Floating Doubao Voice Shortcut Button + Remote Microphone**
   - Built for **touch-only iPad usage without a hardware keyboard**: a translucent floating circular button (`#voiceKeyFab`) defaults to the left edge (`left: 14px, top: 52%`), can be dragged anywhere on screen (position persisted in `localStorage`), and triggers the configured Doubao IME voice shortcut on the Mac.
   - Supports **both** Doubao IME trigger styles automatically on one button:
     - **Quick tap (< 180 ms)**: sends a single shortcut tap (Doubao hands-free toggle / `Option + ~`, etc.).
     - **Press & hold (≥ 180 ms)**: holds the shortcut down while speaking (glows green) and releases on finger lift (Doubao push-to-talk `Fn` / `Right Option`).
     - **Drag (≥ 10 px)**: smoothly repositions the button without triggering the shortcut.
   - Configurable in the top **Stream** settings panel (persisted in `localStorage`):
     - Toggle floating voice button On/Off (`tailremote.voiceFab`, default On for touch devices).
     - Choose Doubao voice shortcut (`tailremote.voiceShortcut`): `Fn` (default), `Right Option (⌥)`, `Option + ~`, `Option + Space`, `Control + Space`, or `Cmd + Shift + V`.
   - **Auto-starts Remote Microphone**: when a virtual mic (e.g. BlackHole 2ch) is present on the Mac and mic streaming isn't active yet, tapping/holding the floating voice button automatically starts streaming iPad's mic audio (`web/mic.js` → `RemoteMicOutput.swift` → BlackHole) into the Mac!
5. **Weak-Network & Anti-Stall Tuning**
   - Adaptive jitter buffer, video stall watchdog / rebind recovery, and tighter VideoToolbox keyframe interval & bitrate update throttling.
6. **Auto-Updater Disabled (`TailRemoteDisableUpdates = true`)**
   - Prevents upstream official releases from overwriting this custom build.

---

## Prerequisites (Verify / Install on Target MacBook Air)

Run these checks on the target MacBook Air before building:

1. **Xcode Command Line Tools**
   ```bash
   xcode-select -p || xcode-select --install
   ```
2. **Homebrew + `mbedtls@3`** (required to link `CTailRTC`)
   ```bash
   brew list mbedtls@3 >/dev/null 2>&1 || brew install mbedtls@3
   ```
3. **Python 3** (used by `scripts/minify-web.py` in release builds)
   ```bash
   python3 --version
   ```
4. **Tailscale**
   - Installed, logged in, and connected (`tailscale status` works).
   - Tailnet must have **MagicDNS** and **HTTPS Certificates** enabled (required for `tailscale serve` HTTPS on port `7443`).
5. **Recommended — Virtual Mic & Doubao IME (for iPad Touch-Only Voice Input)**
   ```bash
   brew install blackhole-2ch
   ```
   - After installing `blackhole-2ch` (reboot or `sudo killall coreaudiod` if it does not appear immediately), open **System Settings → Sound → Input** and select **BlackHole 2ch** as the Mac's input microphone (so Doubao IME receives the iPad's streamed microphone audio).
   - Install **Doubao IME (`豆包输入法`)** on macOS and check its voice shortcut in Doubao IME settings (default `Fn`, or `Right Option` / `Option + ~` — if using `Fn`, set macOS **System Settings → Keyboard → Press 🌐 key to → Do Nothing** so macOS doesn't intercept `Fn`).
   - In TailRemote's top **Stream** settings panel on iPad: confirm **Mic output** is `Auto` (or `BlackHole 2ch`) and set **Voice shortcut (`豆包语音快捷键`)** to match the exact shortcut configured in Doubao IME.

---

## Step-by-Step Build & Deployment (For the Target Mac's Agent)

> **Important**: Build locally on the target MacBook Air rather than copying a `.app` signed with someone else's personal Apple Development certificate. Local building takes ~20–30 seconds and avoids Gatekeeper quarantine issues while keeping macOS TCC permissions stable.

### 1. Clone the Fork at the Release Tag

```bash
mkdir -p ~/Documents
git clone --branch v2.3.1-custom.5 --depth 1 https://github.com/mmllmmll8/tailremote.git ~/Documents/tailremote
```

### 2. Optional: Run Automated Tests Before Building

```bash
cd ~/Documents/tailremote
# Swift display & temporary virtual display tests
(cd macos && TAILREMOTE_SKIP_WEBRTC=1 swift test --filter PlatformDisplaysTests)
# Web input tests (requires Node.js 18+)
command -v node >/dev/null && node --test tests/input.test.mjs
```

### 3. Build & Code-Sign Release `.app`

`macos/build.sh --release` compiles the Swift binary with `TAILREMOTE_SKIP_WEBRTC=1` (uses built-in `tailrtc`), minifies `web/` into `Contents/Resources/Web/`, and signs `.build/TailRemote.app` with an available local signing identity (or ad-hoc `-` if none is installed):

```bash
cd ~/Documents/tailremote/macos
./build.sh --release
```

### 4. Install to `/Applications/TailRemote.app` and Launch

```bash
osascript -e 'tell application "TailRemote" to quit' 2>/dev/null || true
for i in {1..15}; do pgrep -f "/Applications/TailRemote.app/Contents/MacOS/TailRemote" >/dev/null || break; sleep 0.3; done

rsync -a --delete ~/Documents/tailremote/macos/.build/TailRemote.app/ /Applications/TailRemote.app/
codesign --verify --deep --strict /Applications/TailRemote.app
open -a /Applications/TailRemote.app
```

### 5. Wait for Host Readiness and Retrieve the URL

```bash
for i in {1..20}; do lsof -nP -iTCP:17581 -sTCP:LISTEN >/dev/null 2>&1 && break; sleep 0.5; done
/Applications/TailRemote.app/Contents/MacOS/TailRemote status
```

Expected output includes:
- `Status:   Ready`
- `URL:      https://<mac-name>.<tailnet>.ts.net:7443`

---

## Required One-Time User Permissions (Interactive)

Ask the user to grant these macOS permissions for `/Applications/TailRemote.app` in **System Settings → Privacy & Security**:

1. **Screen & System Audio Recording (屏幕与系统录音)** — enable `TailRemote`, then quit & reopen `TailRemote` if prompted.
2. **Accessibility (辅助功能)** — enable `TailRemote` (required for remote mouse/keyboard control).
3. **Optional — Login Item (开机自启)** — add `TailRemote` in System Settings → General → Login Items if desired.
4. **Optional — Lid-Closed Use (合盖不休眠)** — if the user wants to keep the MacBook Air closed without an external monitor/power cable while remoting in, configure sleep inhibition (e.g. `pmset` / clamshell-awake utility) as desired.

---

## iPad Client Setup

1. Ensure Tailscale is connected on the iPad (same tailnet, or the Mac node is shared with the iPad's Tailscale account).
2. Open the `https://<mac-name>.<tailnet>.ts.net:7443` URL in iPad Safari.
3. Tap **Share → Add to Home Screen (添加到主屏幕)** and launch from the Home Screen icon (standalone PWA mode gives exact 1:1 full-screen resolution matching).
4. **Magic Keyboard tip**: Keep the iPad's local keyboard language on English and switch Chinese/English using the remote Mac's input method.

---

## Verification Checklist

- [ ] `codesign --verify --deep --strict /Applications/TailRemote.app` exits `0`.
- [ ] `/Applications/TailRemote.app/Contents/MacOS/TailRemote status` shows `Status: Ready` and a `:7443` HTTPS URL.
- [ ] When idle (no viewer connected), `system_profiler SPDisplaysDataType` shows only `Color LCD` at native resolution (`Mirror: Off`).
- [ ] When iPad opens the PWA, `TailRemote Display` is created automatically at iPad's exact usable viewport (2× Retina) and mirrors `Color LCD`; bottom floating keyboard button is gone, keyboard toggle is in the top collapsible bar, and the draggable floating voice shortcut button appears on the left edge.
- [ ] Tapping/holding the left-side floating voice button streams iPad mic audio to BlackHole and triggers Doubao IME voice input on the Mac.
- [ ] Closing the iPad PWA restores Mac's native `Color LCD` within ~3–5 seconds.
