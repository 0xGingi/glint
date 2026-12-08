# Glint

An open-source macOS screenshot and screen-recording app, with your own server for share links. No subscription.

## Features

**Capture** (default shortcuts; all can be changed in Settings → Shortcuts)

| | |
|---|---|
| Capture area `⌥⇧4` | Frozen-screen picker, same look as the recording picker. Drag for an area (live size shown), click to grab the window under the cursor (or the whole display on the desktop). Esc cancels. |
| Capture previous area `⌥⇧1` | Re-shoots the last region. |
| Capture fullscreen `⌥⇧3` / Self-timer | Captures the display under the mouse. |
| Capture window `⌥⇧5` | Captures one window on its own, even if it's covered. Can add a background and padding automatically. |
| Scrolling capture `⌥⇧7` | Scroll yourself, or press **Auto-scroll** and Glint scrolls to the bottom and stops. Handles scrolling back up and sticky headers/footers. |
| Capture text (OCR) `⌥⇧2` | On-device text recognition; the text goes to your clipboard. |
| Record screen `⌥⇧6` | Pick an area on the live screen (or click a window / the desktop), adjust it with handles, set options in the bar (Video/GIF, cursor, clicks, webcam, microphone with device picker, computer audio), then Record (↩) with a 3-2-1 countdown. While recording: outside is dimmed but clickable, floating bar with timer, Pause, Restart, Discard, Stop. Click the menu bar icon to stop. |
| **Record GIF** `⌥⇧8` | Same flow in GIF mode (also in the menu bar dropdown), with a progress bar while the GIF is made. Frame rate and max width in Settings → Recording. |

**After capture**: Quick Access thumbnail (Copy, Save As, Annotate, Upload, Pin, Show in Finder, drag into any app; Trim and Convert to GIF for videos), pin to screen, recent captures, hide desktop icons.

**Annotate**: select/move/resize, arrow, rectangle, filled rectangle, ellipse, line, pen, highlighter, text (double-click to edit), numbered steps, spotlight, pixelate, blur, crop, gradient backgrounds with padding, 8 colours, 3 sizes, undo/redo. Single-key tool shortcuts (hover a tool to see its key), Shift for straight lines and squares, arrow keys to nudge, ⌫ to delete.

**Cloud**: uploads to *your* server and copies the link. **Upload History** (menu bar) lists your uploads: copy, open, or delete one from the server.

## Install the app

Requires macOS 15+.

**Download:** grab `Glint.zip` from [Releases](https://github.com/0xGingi/glint/releases), unzip it, and move Glint.app to /Applications. Releases are signed with a Developer ID and notarized by Apple, so it opens normally.

**Or build from source** (needs Xcode or the Command Line Tools):

```sh
./build.sh --install     # builds Glint.app and copies it to /Applications
open /Applications/Glint.app
```

Permissions are requested when you first need them:
- **Screen Recording**: for any capture.
- **Accessibility**: only for auto-scroll.
- **Camera / Microphone**: only if you turn those on.

`build.sh` signs with your Developer ID or Apple Development certificate if you have one, so permissions survive rebuilds. Without one it falls back to an ad-hoc signature, and macOS will ask for permissions again after every rebuild.

CI signs and notarizes the app when these repo secrets are set (otherwise it ships ad-hoc signed, and users must run `xattr -cr /Applications/Glint.app` before opening it):

| Secret | Value |
|---|---|
| `MACOS_CERT_P12` | `base64 -i cert.p12` of your exported Developer ID Application certificate + private key |
| `MACOS_CERT_PASSWORD` | the password you set when exporting the .p12 |
| `APPLE_ID` | your Apple ID email |
| `APPLE_APP_PASSWORD` | an app-specific password from account.apple.com |
| `APPLE_TEAM_ID` | your 10-character team ID |

## Run the server (Rust)

A single static binary (~600 KB) built on `tiny_http`, its only dependency.

A prebuilt multi-arch image (amd64/arm64) is published to `ghcr.io/0xgingi/glint-server`.

```sh
cd server
# edit compose.yml: GLINT_TOKEN = long random string, PUBLIC_URL = your domain
docker compose up -d
```

Without Docker:
```sh
cargo build --release
GLINT_TOKEN=... PUBLIC_URL=https://shots.example.com ./target/release/glint-server
```

Put it behind a TLS reverse proxy (Caddy: `shots.example.com { reverse_proxy localhost:8080 }`). Then in Glint → Settings → Cloud, enter the URL and token. The token is stored in your Keychain.

| Env var | Default | |
|---|---|---|
| `GLINT_TOKEN` | required | Bearer token for uploads and deletes |
| `PUBLIC_URL` | from `Host` header | Base URL used in returned links |
| `DATA_DIR` | `./data` (`/data` in Docker) | Where files are stored |
| `MAX_MB` | `1024` | Upload size limit |
| `PORT` | `8080` | |

API (allowed types: png, jpg, gif, mp4, mov):

```sh
curl -T shot.png -H "Authorization: Bearer $TOKEN" "https://shots.example.com/api/upload?ext=png"   # -> {"id","url","raw"}
curl -X DELETE -H "Authorization: Bearer $TOKEN" https://shots.example.com/api/files/<id>          # -> 204
```

`GET /<id>` serves a share page with link-preview tags. `GET /<id>.<ext>` serves the raw file, with Range support so videos seek.

## CI/CD

`.github/workflows/ci.yml`, on every push and PR:
- **macOS app:** self-tests, builds `Glint.app`, uploads `Glint.zip` as a build artifact.
- **Server:** builds and runs the black-box tests.
- **Image** (pushes to `main` and tags only): builds and pushes `ghcr.io/0xgingi/glint-server` (`latest`, `sha-…`, and the version on tags).

To ship a release: `git tag v0.2.0 && git push --tags`. That creates a GitHub Release with `Glint.zip` attached and pushes the image tagged `0.2.0`.

## Tests

```sh
cd server && cargo build && python3 test_server.py   # auth, type allowlist, upload, viewer, ranges, delete, header injection
swift build && .build/debug/Glint --selftest         # scroll stitching (down/up/sticky footer) + editor geometry, undo, export
```
