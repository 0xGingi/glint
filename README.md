# Glint

[![CI](https://github.com/0xGingi/glint/actions/workflows/ci.yml/badge.svg)](https://github.com/0xGingi/glint/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/0xGingi/glint)](https://github.com/0xGingi/glint/releases)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-black?logo=apple)](#installation)
[![Server: Rust](https://img.shields.io/badge/server-Rust-orange?logo=rust)](#self-hosted-server)

An open-source macOS screenshot, annotation, and screen-recording menu bar app with a lightweight self-hosted server for instant share links — inspired by CleanShot X, with no subscriptions and no telemetry.

- **Native macOS app** built with Swift, AppKit, SwiftUI, ScreenCaptureKit, AVFoundation, and Vision — zero third-party Swift dependencies.
- **Signed & notarized releases** ready to drag into `/Applications` with no Gatekeeper warnings.
- **Tiny self-hosted server** written in Rust (`tiny_http` is its only dependency) with a prebuilt multi-arch Docker image.

---

## Features

### Capture & Recording

All capture modes share a unified dark selection overlay: drag to select an area (with live dimensions), click a window to capture it on its own, click the desktop for the full display, or press `Esc` to cancel.

Default shortcuts use `⌥⇧` so they don't conflict with macOS's built-in `⌘⇧3/4/5` shortcuts, and every shortcut can be remapped or cleared in **Settings → Shortcuts**.

| Action | Default Shortcut | What it does |
|---|---|---|
| **Capture Area** | `⌥⇧4` | Frozen-screen picker. Drag for a region, or click to capture a window or display. |
| **Capture Previous Area** | `⌥⇧1` | Instantly re-shoots the last selected region. |
| **Capture Fullscreen** | `⌥⇧3` | Captures the display under the cursor. |
| **Capture Window** | `⌥⇧5` | Captures a single window cleanly even if overlapped; optionally adds a gradient background & padding automatically. |
| **Scrolling Capture** | `⌥⇧7` | Captures tall pages or lists. Scroll manually or use **Auto-scroll** to scroll to the bottom automatically; handles upward scrolling and sticky headers/footers. |
| **Self-Timer (5s)** | Menu bar | Captures fullscreen after a 5-second delay. |
| **Capture Text (OCR)** | `⌥⇧2` | On-device text recognition via Apple's Vision framework; copies extracted text straight to your clipboard. |
| **Record Screen** | `⌥⇧6` | Live-screen region picker with resize handles and a floating dark-glass options bar: **Video/GIF**, cursor toggle, click highlights, draggable webcam bubble, microphone with device picker, and system audio. Includes a configurable countdown, **Pause/Resume** (seamlessly cuts paused segments), **Restart**, **Discard**, and **Stop** from the HUD or menu bar icon. |
| **Record GIF** | `⌥⇧8` | Opens the same recording flow in GIF mode with live export progress. Configure FPS (`10`/`15`/`20`/`30`) and max width (`480`–`1280 px` or Original) in **Settings → Recording**. |

### Quick Access & Workflow

- **Quick Access overlay**: Captures slide into the bottom-left corner of your active display with `VIDEO`/`GIF` badges, hover controls (**Copy**, **Save As…**, **Annotate** / **Trim**, **Upload & Copy Link**, **Show in Finder**, **Pin** / **Convert to GIF**), a full right-click context menu (including **Delete**), and **drag-and-drop** directly into Slack, Messages, browsers, or any other app.
- **Pin to screen**: Keep any screenshot floating always-on-top above other windows. Resize, drag anywhere, double-click to dismiss, or right-click to adjust opacity (`100%`, `75%`, `50%`, `25%`), copy, or annotate.
- **Video tools**: Trim recorded videos using macOS's native trimming UI or convert recordings directly to GIF from the Quick Access overlay.
- **Menu bar extras**: Quick access to **Recent Captures**, **Annotate Image…** (open any existing image), **Upload History…**, **Open Captures Folder** (default `~/Pictures/Glint`), and a one-click **Hide Desktop Icons** toggle.

### Annotation Editor

Annotate captures or any local image with 8 colors, 3 stroke sizes (`S`/`M`/`L`), 6 gradient backgrounds (`Sunset`, `Ocean`, `Grape`, `Mint`, `Graphite`, `Paper`) with adjustable padding, undo/redo (`⌘Z` / `⇧⌘Z`), copy (`⇧⌘C`), upload (`⌘U`), and save (`⌘S`).

Hold `Shift` for straight lines or squares, double-click text to edit, use arrow keys to nudge selected items, and press `⌫` to delete.

<details>
<summary><strong>Editor tool shortcuts</strong></summary>

| Key | Tool | Key | Tool |
|---|---|---|---|
| `V` | Select / Move / Resize | `T` | Text |
| `A` | Arrow | `N` | Numbered Step Counter |
| `R` | Rectangle | `S` | Spotlight |
| `F` | Filled Rectangle | `X` | Pixelate |
| `O` | Ellipse | `B` | Blur |
| `L` | Line | `C` | Crop |
| `P` | Pen (Freehand) | | |
| `H` | Highlighter | | |

</details>

### Self-Hosted Cloud & Upload History

- **One-click or automatic uploads**: Upload any image, GIF, or video to your own server and copy the share link automatically. Enable **Settings → General → Upload and copy link** for automatic uploads after every capture.
- **Keychain storage**: Your upload token is stored securely in the macOS Keychain.
- **Upload History**: View past uploads from the menu bar to copy links, open them in your browser, or delete them from your server (while keeping local files intact).

---

## Installation

Requires **macOS 15 (Sequoia)** or later.

### Download Prebuilt App (Recommended)

1. Download `Glint.zip` from [GitHub Releases](https://github.com/0xGingi/glint/releases).
2. Unzip it and move `Glint.app` into `/Applications`.
3. Open **Glint** — releases are signed with a Developer ID and notarized by Apple, so it launches without warnings.

### Build from Source

Requires Xcode or the Xcode Command Line Tools (Swift 6+).

```sh
git clone https://github.com/0xGingi/glint.git
cd glint
./build.sh --install    # builds Release Glint.app and copies it to /Applications
open /Applications/Glint.app
```

> [!NOTE]
> `build.sh` automatically signs with your local `Developer ID Application` or `Apple Development` certificate if one exists (override with `SIGN_IDENTITY="..."`, add `SIGN_TIMESTAMP=1` for secure timestamps). If no identity is found, it falls back to ad-hoc signing, which causes macOS to re-prompt for permissions after each rebuild.

### Permissions

Glint only asks for macOS permissions when you first use a feature that needs them:

- **Screen & System Audio Recording** — required for screenshots, OCR, scrolling capture, and screen/system-audio recording.
- **Accessibility** — only needed if you use **Auto-scroll** in scrolling capture.
- **Camera / Microphone** — only requested when you turn on the webcam bubble or microphone recording.

---

## Self-Hosted Server

The share server lives in [`server/`](server/) and compiles to a single ~600 KB static Rust binary (`tiny_http` is its only dependency). Prebuilt multi-arch images (`linux/amd64`, `linux/arm64`) are published to `ghcr.io/0xgingi/glint-server`.

### Docker Compose (Recommended)

```sh
cd server
```

Edit [`server/compose.yml`](server/compose.yml) to set a strong `GLINT_TOKEN` and your `PUBLIC_URL`:

```yaml
services:
  glint:
    image: ghcr.io/0xgingi/glint-server:latest
    restart: unless-stopped
    ports: ["8080:8080"]
    environment:
      GLINT_TOKEN: change-me-to-a-long-random-string
      PUBLIC_URL: https://shots.example.com
    volumes: ["./data:/data"]
```

Then start it:

```sh
docker compose up -d
```

### Run from Source (Rust)

```sh
cd server
cargo build --release
GLINT_TOKEN="your-long-random-token" PUBLIC_URL="https://shots.example.com" ./target/release/glint-server
```

### Reverse Proxy & App Setup

Put the server behind a TLS reverse proxy — for example, with [Caddy](https://caddyserver.com/):

```caddyfile
shots.example.com {
    reverse_proxy localhost:8080
}
```

Then open **Glint → Settings → Cloud**, enter your server URL (`https://shots.example.com`) and `GLINT_TOKEN`.

### Configuration

| Environment Variable | Default | Description |
|---|---|---|
| `GLINT_TOKEN` | *required* | Bearer token required for uploads and deletes (checked in constant time) |
| `PUBLIC_URL` | inferred from `Host` | Base URL used when generating share links |
| `DATA_DIR` | `./data` (`/data` in Docker) | Directory where uploaded files are stored |
| `MAX_MB` | `1024` | Maximum upload size in megabytes |
| `PORT` | `8080` | Port to bind on `0.0.0.0` |

### HTTP API

Only allowlisted media types (`png`, `jpg`, `gif`, `mp4`, `mov`) are accepted; HTML and SVG are never served from the origin. Files are written atomically via `.part` files and served with `X-Content-Type-Options: nosniff`, immutable cache headers, and HTTP `Range` support for browser video seeking.

| Method & Path | Auth | Description |
|---|---|---|
| `GET /` | None | Health check (`glint ok`) |
| `PUT /api/upload?ext=<ext>` | Bearer token | Upload raw file body → returns `{"id","url","raw"}` |
| `DELETE /api/files/<id>` | Bearer token | Delete a file from the server → `204 No Content` |
| `GET /<id>` | None | Dark-themed viewer page with OpenGraph & Twitter link-preview tags and a download button |
| `GET /<id>.<ext>` | None | Raw file stream with `Accept-Ranges: bytes` (`206 Partial Content`) |

```sh
# Upload a file
curl -T shot.png \
  -H "Authorization: Bearer $GLINT_TOKEN" \
  "https://shots.example.com/api/upload?ext=png"
# -> {"id":"Ab3xK9_-","url":"https://shots.example.com/Ab3xK9_-","raw":"https://shots.example.com/Ab3xK9_-.png"}

# Delete a file
curl -X DELETE \
  -H "Authorization: Bearer $GLINT_TOKEN" \
  "https://shots.example.com/api/files/Ab3xK9_-"
# -> 204 No Content
```

---

## Development & Testing

### Project Layout

```text
.
├── Sources/Glint/
│   ├── App.swift         # Entry point, menu bar, settings, Keychain, storage, toasts
│   ├── Capture.swift     # ScreenCaptureKit capture, OCR, unified picker, scrolling stitcher
│   ├── Editor.swift      # Annotation canvas, tools, backgrounds, export
│   ├── Hotkeys.swift     # Global Carbon hotkeys and shortcut recorder UI
│   ├── Overlay.swift     # Quick Access thumbnails and pinned screenshots
│   ├── Record.swift      # Screen/audio recording, pause/resume segments, GIF export, video trim
│   ├── RecordUI.swift    # Recording selection overlay, options bar, webcam bubble, HUD
│   ├── Style.swift       # Shared dark-glass UI components and window types
│   └── Uploads.swift     # Upload client and Upload History window
├── server/               # Rust self-hosted share server, Dockerfile, compose.yml, black-box tests
├── build.sh              # Release app bundle builder and code-signer
└── .github/workflows/    # CI/CD for macOS app, server tests, and multi-arch Docker image
```

### Running Tests

```sh
# macOS app self-tests (scroll stitching, editor geometry, undo/redo, crop, spotlights, export)
swift build && .build/debug/Glint --selftest

# Server black-box tests (auth, allowlist, upload, viewer, byte ranges, delete, header injection, malformed requests)
cd server && cargo build && python3 test_server.py
```

---

## CI/CD & Releases

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every push to `main`, `v*` tag, and pull request:

- **macOS app**: runs `--selftest`, builds `Glint.app`, signs and notarizes it when signing secrets are configured, verifies Gatekeeper acceptance (`spctl`), and uploads `Glint.zip` as an artifact.
- **Server tests**: builds `glint-server` (`--locked`) and runs `test_server.py`.
- **Server image** (pushes to `main` and tags): builds and pushes `ghcr.io/0xgingi/glint-server` for `linux/amd64` and `linux/arm64` (`latest`, `sha-…`, and semver tags).

To publish a new signed & notarized release and tagged Docker image:

```sh
git tag vX.Y.Z && git push origin vX.Y.Z
```

<details>
<summary><strong>GitHub Actions secrets for macOS signing &amp; notarization (for forks)</strong></summary>

When these repository secrets are present, CI signs `Glint.app` with your Developer ID, notarizes it with Apple, staples the ticket, and verifies it with `spctl`. Without them (including on pull requests from forks), CI produces an ad-hoc signed build (which requires running `xattr -cr /Applications/Glint.app` before opening).

| Secret | Value |
|---|---|
| `MACOS_CERT_P12` | `base64 -i cert.p12` of your exported Developer ID Application certificate + private key |
| `MACOS_CERT_PASSWORD` | Password used when exporting the `.p12` |
| `APPLE_ID` | Your Apple ID email |
| `APPLE_APP_PASSWORD` | An app-specific password from `account.apple.com` |
| `APPLE_TEAM_ID` | Your 10-character Apple Developer Team ID |

</details>
