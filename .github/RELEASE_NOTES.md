## Fixes since v0.1.9

**Version 0.1.10 · Build 11**

Switching to an app on another desktop (for example with Command-Tab or the
Dock) could bounce you back to the previous app while background dimming was on.

- Dimming now places its layer only behind a window that is on the current
  desktop and belongs to the active app. A window left behind on the previous
  desktop is dropped instead of reused.
- Settings refreshes no longer reorder the dimming layer when the active window
  has not changed.
- The dimming layer no longer joins full-screen Spaces. This reverts a v0.1.9
  change; displays showing a full-screen app stay undimmed, as in v0.1.8.

The v0.1.9 fixes for dimming that stopped until toggled (focus retries, stale
menus, wake and unlock) are kept.

## Verification

30 automated dimming checks passed on macOS 15.8.3 (Apple Silicon), including a
new check that dimming never orders its layer below a window on another desktop
or one owned by an inactive app. The full app target type-checks. These checks
use fakes and do not request permissions or change macOS settings. The full
`scripts/check.sh` suite and live switching between desktops have not been
verified by the automated checks for this build.

## Installation

Download the **Universal DMG** for macOS 14 or later (Apple Silicon and Intel),
then drag **MonkShift.app** to **Applications**. The ZIP contains the same app;
SHA-256 checksums accompany both downloads.

To update an existing Homebrew installation:

```sh
brew update
brew upgrade --cask gslava/monkshift/monkshift
```

MonkShift is ad-hoc signed and **not notarized**. If macOS blocks first launch,
open **System Settings → Privacy & Security → Open Anyway**, then confirm **Open**
if you trust the download. Automation access to System Events supports Dock and
menu bar controls. Accessibility supports background dimming and Reduce Motion;
changing Reduce Motion opens System Settings. An ad-hoc update may require
reconfirming existing permissions.
