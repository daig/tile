# tile

A macOS menu-bar window tiling utility with a keyboard-driven Visual Mode.

## Install

The main install method is the included build script, [`build.sh`](build.sh):

```bash
./build.sh
```

This builds `tile.app` in `Release` configuration, verifies its code signature, and installs it to `/Applications/tile.app`.

### Build options

- `./build.sh --open` — build, install, and launch `tile.app`
- `./build.sh --adhoc` — build with ad-hoc signing (if you don't have the `8DWR7MSCR6` signing certificate in your Keychain; note that macOS may ask to re-grant permissions across rebuilds)
- `./build.sh --no-install --zip` — build and package `build/tile-v<version>.zip` without installing
- `./build.sh --help` — see all available flags (`--install-dir`, `--clean`, etc.)

## First-Run Setup

1. Launch `/Applications/tile.app`. It appears in the menu bar as a 2×2 grid icon (no Dock icon).
2. **Accessibility permission (required):** Click the menu bar icon → **Grant Accessibility Permission**, then enable `tile` in **System Settings → Privacy & Security → Accessibility**.
3. **Screen Recording permission (for Visual Mode thumbnails):** Click the menu bar icon → **Grant Screen Recording Permission** (or trigger Visual Mode once), then enable `tile` in **System Settings → Privacy & Security → Screen & System Audio Recording** and reopen `tile` if macOS asks.
4. *(Optional)* Add `/Applications/tile.app` to **System Settings → General → Login Items & Extensions** to start at login.

## Default Shortcuts

- `⌃⌥Space` — Start Visual Mode (customizable from the menu bar menu)
- `⌃⌥Return` — Tile Focused Window in Visual Mode (customizable from the menu bar menu)
- `⌃⌥←` — Tile focused window to left half

In Visual Mode, columns use `A S D F` and rows use `J K L ;` (adapted to your active keyboard layout).

## Publishing a GitHub Release

Package the signed app archive and upload it as a GitHub Release:

```bash
./build.sh --no-install --zip
gh release create v1.0 build/tile-v1.0.zip --title "v1.0" --generate-notes
```
