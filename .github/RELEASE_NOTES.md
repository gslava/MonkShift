## Fixes since v0.1.7

**Version 0.1.8 · Build 9**

- Reduce Motion now operates the actual System Settings switch using MonkShift's
  existing Accessibility access. Full Disk Access is not required. The switch
  and native system state must agree before a change is confirmed.
- Applying and restoring black wallpaper now waits for macOS to publish the
  requested wallpaper, avoiding false failures caused by delayed updates.
- Added regression checks for control matching, denied/revoked access, delayed
  confirmation, cancellation and restoration after restart.

## Verification

182 automated checks passed on macOS 15.8.2 (Apple Silicon). Light/dark fixture
previews were inspected. Tests use fake settings and do not request permissions
or change macOS settings. Nine controls passed separate live state checks with
baseline restoration. The new Reduce Motion UI path with granted Accessibility
and live background dimming remain unverified; see `docs/SETTINGS_AUDIT.md`.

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
