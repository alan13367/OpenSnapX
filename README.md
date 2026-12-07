# OpenSnapX

<p align="center">
  <img src="assets/OpenSnapXAppIcon.png" alt="OpenSnapX icon" width="128">
</p>

OpenSnapX is a native, local-first screenshot and annotation utility for macOS. It is built with Swift 6 and AppKit—no Electron, Qt, accounts, telemetry, or cloud service.

> Version 1.0.0 is available as a [source release](https://github.com/alan13367/OpenSnapX/releases/tag/v1.0.0). Build it locally using the instructions below. No signed or notarized app download is included.

## What works

- Area, window, display, scrolling, and text capture
- Multi-display overlays with a frozen screen (optional), pixel magnifier, dimensions, keyboard adjustment, and window snapping
- ScreenCaptureKit still capture with on-device Vision OCR
- Configurable post-capture actions for opening the editor, copying immediately, or keeping image captures in History
- Editable OCR review before copying text, with Capture Text images processed in memory and never retained
- Clipboard, PNG/JPEG Save and Share with default format/quality settings plus per-save format overrides
- Seven-day local editable image history with automatic cleanup, storage visibility, explicit clearing, and an off mode for new captures
- Non-destructive arrows, lines, shapes, text, pen, highlight, counters, blur, pixelate, solid redaction, and crop
- A floating style bar next to the selection: colors, stroke width presets, dashed/dotted lines, arrowheads, fills, rounded corners, step-number size and renumbering, and blur/pixelate/redact switching; styles are remembered per tool
- Rich text with a searchable font picker (recent fonts first), auto-growing text boxes, corner-drag scaling, highlight, and outline, shadow, or pill styles for legibility
- Crop with a dimmed preview, live pixel size, and 1:1, 4:3, 16:9, or original aspect locks
- Multi-select (Shift-click or drag a marquee), Shift/Option drawing constraints, layer ordering, copy/paste style, a right-click menu, single-key tool shortcuts, and a built-in shortcut guide (`?`)
- Smart Redact review for on-device detection of sensitive text and faces, with optional Apple Intelligence classification on supported Macs
- One-click Enhance Screenshot recommendations for conservative border trimming and adaptive presentation backdrops
- Undo/redo, zoom, non-destructive image resizing, annotation movement/duplication, pinned images, and focused backdrop styling
- User-guided scrolling capture with local overlap validation and stitching
- Menu-bar operation and global screenshot shortcuts without Accessibility permission
- Optional, disabled-by-default local MCP window OCR for AI agents

Video/GIF recording, audio, cloud uploads, automatic scrolling, translation, and multi-image composition are intentionally outside v1.

## Requirements

- macOS 14 Sonoma or later
- Xcode 16 or later with Swift 6
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) to regenerate the checked-in Xcode project after changing `project.yml`

## Build

Install XcodeGen once, then build from the repo root:

```sh
brew install xcodegen
./script/build.sh
```

That regenerates the Xcode project when needed and writes:

```text
.build/DerivedData/Build/Products/Debug/OpenSnapX.app
```

To build and launch immediately (quits any running OpenSnapX first):

```sh
./script/build_and_run.sh
```

`build_and_run.sh` also accepts `--verify`, `--debug`, `--logs`, and `--telemetry`.

### Install / replace an existing copy

Install the optimized Release build. The default Debug build is for development and is slower.

```sh
./script/build.sh --release
pkill -x OpenSnapX || true
rm -rf /Applications/OpenSnapX.app
cp -R .build/DerivedData/Build/Products/Release/OpenSnapX.app /Applications/
open /Applications/OpenSnapX.app
```

### Signing

When an Apple Development certificate is available, the scripts sign with that stable identity so Screen Recording permission survives rebuilds. Otherwise they use ad-hoc signing (which can force a fresh permission grant after each rebuild). Set `OPEN_SNAPX_AD_HOC_SIGN=1` to force ad-hoc signing.

For Xcode Run builds, copy `Config/Signing.local.xcconfig.example` to `Config/Signing.local.xcconfig`, replace `YOUR_TEAM_ID`, then run `xcodegen generate`. The local file is gitignored.

### Tests

```sh
xcodegen generate
xcodebuild test \
  -project OpenSnapX.xcodeproj \
  -scheme OpenSnapX \
  -destination 'platform=macOS' \
  -derivedDataPath .build/DerivedData \
  CODE_SIGNING_ALLOWED=NO
```

## First run

1. Grant Screen Recording access when prompted. OpenSnapX cannot capture without macOS consent.
2. Assign capture shortcuts during onboarding or later in **OpenSnapX Settings**. macOS does not let third-party apps override its built-in screenshot actions, so if you keep `⌘⇧3`, `⌘⇧4`, or `⌘⇧5`, open **System Settings → Keyboard → Keyboard Shortcuts → Screenshots** and turn off the matching Apple shortcuts. OpenSnapX never changes system preferences for you.
3. With those Apple shortcuts turned off, use `⌘⇧3` for a display, `⌘⇧4` for an area/window, `⌘⇧5` for scrolling capture, and `⌘⇧2` for direct OCR. You can instead record conflict-free combinations in OpenSnapX.
4. Optional: enable **Local MCP for AI agents** during onboarding or later in Settings. It remains off unless you explicitly enable it.

Locally rebuilt ad-hoc-signed apps can cause macOS to request Screen Recording permission again. The build scripts avoid that when a local Apple Development certificate is installed. Signed and notarized downloadable builds require a future Apple Developer Program membership.

## Optional local MCP

OpenSnapX can expose three local MCP tools to AI agents:

- `opensnapx_status`
- `opensnapx_list_windows`
- `opensnapx_capture_window_ocr`

The MCP server is disabled by default. When enabled, its state appears as a separate item in the existing OpenSnapX menu-bar menu. Agent requests run unattended, but active requests are shown there. ScreenCaptureKit captures non-focused and occluded windows without activating them; minimized or otherwise off-screen windows are excluded from window listings by default and can be listed explicitly as unavailable.

Communication uses a Unix domain socket restricted to the current macOS user and a stdio connector—no TCP listener or Internet access. While MCP is enabled, any process running as that user can connect and invoke the exposed tools; access is not restricted to a particular configured agent, and requests do not require per-request confirmation. Agents can target a unique capturable window by ID, app/title query, or exact bundle ID and can optionally select a normalized region. OCR runs on the original-resolution full-window or cropped pixels. Screenshots are returned only when the client explicitly requests one, retain their original pixel density, and are never added to OpenSnapX history.

Use **Settings → AI Agents → Install Agent Skill…** to install `.agents/skills/opensnapx-ocr` globally (the default) or in a selected project. OpenSnapX asks before writing outside its sandbox and does not silently edit MCP client configuration. The installed skill documents a context-efficient workflow: capture directly by app/title when the match is unique, use bounded available-only discovery when refinement is needed, crop noisy windows before OCR, omit block geometry by default, and request PNG data only for explicit visual analysis. MCP-capable hosts should register `scripts/connect.sh` (not the one-shot `call.sh` helper). Agents without native MCP registration can use `scripts/call.sh` instead.

Point the host at an absolute path to `connect.sh`. After a global skill install that is usually `~/.agents/skills/opensnapx-ocr/scripts/connect.sh`.

**Cursor / Claude Code–style hosts** (`mcpServers`):

```json
{
  "mcpServers": {
    "opensnapx": {
      "command": "/Users/you/.agents/skills/opensnapx-ocr/scripts/connect.sh"
    }
  }
}
```

**OpenCode** (`~/.config/opencode/opencode.json` or `opencode.jsonc`):

```json
{
  "mcp": {
    "opensnapx": {
      "type": "local",
      "command": ["/Users/you/.agents/skills/opensnapx-ocr/scripts/connect.sh"],
      "enabled": true
    }
  }
}
```

Reload the MCP client after editing. When registration succeeds, `opensnapx_status`, `opensnapx_list_windows`, and `opensnapx_capture_window_ocr` appear as native tools.

Only Screen Recording permission is required. Accessibility permission is not requested because OpenSnapX does not focus, unminimize, or control other apps.

## Architecture

The application is sandboxed and dependency-free at runtime. UI is isolated to the main actor; capture, rendering, OCR, persistence, and scrolling behavior sit behind testable service interfaces. History entries are atomic internal `.opensnapx` packages containing a versioned manifest, source PNG, annotation JSON, optional OCR data, and a thumbnail.

The Xcode project is generated from `project.yml`. Edit that source file and run `xcodegen generate`; do not hand-edit `project.pbxproj`.

## Privacy and security

OpenSnapX makes no network requests. Captures and OCR remain on the Mac. Editable source images created by normal image-capture workflows are retained for seven days by default—even after an exported image has been redacted—unless the history entry is deleted sooner. History can be turned off for new captures; existing entries remain until explicitly cleared. Capture Text, MCP images, and editor sessions created while History is off are processed in memory and are not retained by OpenSnapX. Share-sheet exports use a sandboxed temporary file that is deleted after ten minutes. See [PRIVACY.md](PRIVACY.md).

Smart Redact and Enhance Screenshot also run locally. Smart Redact uses Vision on macOS 14 and later and can supplement its review with Apple's on-device Foundation Model when that model is available on macOS 26 or later and Settings → Smart Redact → Apple Intelligence is enabled. Suggestions that are not applied are not saved.

## Contributing

Contributions and bug reports are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## License

Copyright © 2026 OpenSnapX contributors. OpenSnapX is free software licensed under the GNU General Public License, version 3. Direct GitHub/website distribution is the intended release channel; the Mac App Store is not a project target. See [LICENSE](LICENSE).
