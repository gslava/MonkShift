## Fixes since v0.1.8

**Version 0.1.9 · Build 10**

Background dimming could stop working until it was turned off and on again.

- If the active window can't be identified (slow app responses, window
  animations, apps that just launched), MonkShift now tries again after 0.1, 0.3
  and 0.8 seconds instead of staying paused until the next focus change.
- Apps that are not ready for Accessibility observers yet are retried, and
  dimming follows newly launched apps once they finish launching.
- A display that cannot show its dimming layer no longer turns dimming off on
  the other displays. The layer can now also appear over apps in full-screen
  Spaces on other displays.
- Menus closed without a notification (for example by switching apps) no
  longer leave dimming attached to an old window.
- Dimming now checks the active window again after wake, unlock and returning
  to your login session.
- Added diagnostic logging for dimming (`log stream --level info --predicate
  'subsystem == "app.monkshift.MonkShift" AND category == "Dimming"'`).

## Verification

29 automated dimming checks passed on macOS 15.8.3 (Apple Silicon), including new
checks for bounded retries, partial multi-display ordering, stale menu state and
focus re-resolution. They use fakes and do not request permissions or change
macOS settings. The full `scripts/check.sh` suite and live background dimming
behavior (app launch, full-screen Spaces, wake/unlock, menus) have not been
verified for this build yet.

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
