# Settings audit — 2026-11-06; Reduce Motion update 2026-11-07

Host: macOS 15.8.2 (24H232), Apple Silicon, one built-in display.

The manual audit used the production `SettingsEngine` and `MacSettingsBackend`
with separate restore journals and dimming preferences under `build/diagnostics/`.
It saved every readable baseline before mutation, enabled and disabled each
feature, read the result in a fresh process, and restored the baselines after
each feature. The installed app's profiles and restore journal were not written.
No MonkShift instance was running during the audit.

| Control | Live result | Independent observation |
| --- | --- | --- |
| Instant Dock animations | Passed on/off and restoration | Both Dock animation preferences |
| Automatically hide Dock | Passed on/off and restoration | System Events |
| Automatically hide menu bar | Passed on/off and restoration | System Events |
| Stage Manager | Passed on/off and restoration | WindowManager preference |
| Hide recent apps | Passed on/off and restoration | WindowManager `AutoHide` (inverse of showing recent apps) |
| Show windows one at a time | Passed on/off and restoration | Stage Manager plus native window grouping |
| Dim background windows | Blocked by missing Accessibility access | No native macOS switch; the actual overlay still needs a live check |
| Hide desktop icons and widgets | Passed on/off and restoration | All four WindowManager visibility preferences |
| Reduce Motion | Original defect reproduced; replaced with a System Settings UI controller using existing Accessibility access | Native/UI agreement and failure/recovery are covered by fake UI tests. The real granted-access path has not been exercised |
| Pure black wallpaper | Passed on/off and restoration after the fix | NSWorkspace wallpaper URLs and restored options |
| Grayscale color filter | Passed on/off and restoration | Native display-filter state in a fresh process |

These are native state checks, not an inspection of System Settings' visible
controls or proof of every visual effect. Instant Dock, background dimming and
wallpaper do not have corresponding Boolean switches in System Settings. Other
macOS versions, Spaces, multiple displays and visual dimming behavior remain
unverified by this audit.

## Confirmed defects and changes

- The original Reduce Motion setter could change its getter's cached state while
  the system preference remained unchanged. The selected replacement operates
  the actual System Settings switch using existing Accessibility access. It
  never calls the protected preference setters or asks for new permissions.
  Control identification is exact, presses are not repeated after an unconfirmed
  action, and both the UI value and native state must agree. Snapshots and failed
  restore records remain recoverable. Independently mismatched snapshots from
  the earlier two-state implementation remain saved with an explicit error when
  a single UI switch cannot recreate them.
- WallpaperAgent publishes a changed wallpaper URL after the setter returns.
  The original immediate check could falsely fail both application and restoration.
  Confirmation now waits asynchronously for up to two seconds. The original
  wallpaper URL and options were verified after restoration.

`bash scripts/check.sh` passed 182 checks (63 core, 8 permission, 34 system,
77 UI) after the UI-controller change. The checks ran outside the filesystem
sandbox because the isolated cross-process preference test requires the
preferences service. They did not change real system settings or request
permissions.

Original live logs and baseline backups remain in `build/diagnostics/`:
`live-before-2/`, `live-wallpaper-fix/`, and `live-reduce-motion-final/`.
The last of these records the earlier direct-write experiment, which has now
been replaced; it does not validate the UI controller.

The new native probe (`build/diagnostics/motion-no-new-access.log`) confirmed
that missing existing Accessibility access returns an error without changing
Reduce Motion, opening System Settings or requesting a permission. The audit
process did not have Accessibility access, and no additional access was requested.
The real UI press/confirmation path and live background dimming therefore remain
unverified. No Full Disk Access is required by the replacement implementation.
