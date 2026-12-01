# Limpet

**Limpet is a free, open-source macOS menu-bar app that saves and restores window positions for each monitor setup.** When you plug in or unplug an external display, wake your Mac, or relaunch an app, Limpet moves your windows back to where you left them.

![Three windows are arranged across a laptop and an external monitor. Unplugging the monitor piles them onto the laptop, and Limpet moves each one back when the monitor returns.](assets/demo.svg)

It is an open-source alternative to [Stay](https://cordlessdog.com/stay/) and a free alternative to Display Maid, in a single Swift file you can read in ten minutes.

The name comes from the limpet, a sea snail that wanders off to feed and then returns to exactly the same spot on its rock.

## The problem it fixes

- macOS rearranges or resizes your windows after you disconnect an external monitor.
- Windows pile up on the wrong screen after sleep or after docking a MacBook.
- An app reopens on a different display from the one you keep it on.

Limpet remembers a separate layout for every arrangement of displays (laptop only, laptop plus one monitor, three monitors, and so on) and restores the right one automatically.

## Features

- Saves window positions and sizes automatically, separately for every display arrangement. There is nothing to set up.
- Restore automatically when displays are connected, disconnected or rearranged.
- Restore an app's windows when that app launches, including windows it opens up to 30 seconds later.
- Restore after wake from sleep when the displays changed while asleep.
- Remember windows on other Spaces, and minimised or full-screen windows, and put them back the first time they appear after the displays change.
- Lives in the menu bar; no Dock icon.
- No network access, no analytics, no account. Layouts stay in a JSON file on your Mac.
- Uses only public macOS APIs: Accessibility, plus the window list to count windows on other Spaces.

## Install

Requires macOS 13 or later and the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/foresthu2006/limpet.git
cd limpet
./build.sh
cp -R build/Limpet.app /Applications/
open /Applications/Limpet.app
```

Then allow it to move windows:

1. macOS shows an Accessibility prompt on first launch. Choose **Open System Settings**.
2. Under **Privacy & Security → Accessibility**, switch **Limpet** on.

There is no prebuilt download yet, so building from source is the only way to install. If `build.sh` finds no Apple Development certificate it signs ad hoc, and macOS then asks for the Accessibility permission again after each rebuild.

## Use

Launch Limpet and allow Accessibility. That is all.

Limpet records where your windows are every ten seconds, separately for each monitor setup, and puts them back whenever that setup returns. The first time it sees a new setup it simply starts recording.

The menu-bar icon also has:

- **Save Window Positions** and **Restore Window Positions**, to do either on demand.
- **Save Automatically**, to switch the recording off and keep only the layouts you save by hand.
- **Open at Login**, to keep Limpet running after a restart.

## How it works

- A display arrangement is identified by each display's vendor, model, serial number and bounds.
- For every app, Limpet records each window's frame, title, subrole, document and the roles of its top-level accessibility children.
- On restore, live windows are matched to saved ones by a score over those fields, so a window is still recognised after its title changes. Equal scores go to the closest frame, so look-alike windows (several Terminal windows called "zsh") keep their own places.
- Saving merges window by window. A saved window that is not on screen (on another Space, minimised or full screen) keeps its saved frame for as long as the app still has that many windows. Windows, apps and display setups that go unused for 30, 90 and 180 days are dropped.
- After a display change, each window on another Space is put back the first time it comes into view (this needs Save Automatically on).
- Each matched window is positioned, sized, then positioned again, which avoids the size being clamped by the display it started on. A second pass runs 3 seconds after a display change or wake, because macOS and some apps keep moving windows for a few seconds.
- An app that does not answer within 2 seconds is skipped, so one hung app cannot hold up the rest.
- Automatic saving pauses during a display change, around sleep and wake, and while a launching app's windows are being restored, so a layout is never overwritten by the mess it is about to fix.

Files Limpet writes:

| File | Purpose |
| --- | --- |
| `~/Library/Application Support/Limpet/layouts.json` | Saved layouts |
| `~/Library/Application Support/Limpet/layouts.previous.json` | The layouts file before the last manual save |
| `~/Library/Logs/Limpet.log` | What was saved and restored, and when |
| `~/Library/Logs/Limpet.previous.log` | The log before it last reached 1 MB |

Changes to window titles alone are written at most every 5 minutes, so a title that keeps changing does not rewrite the layouts file every 10 seconds.

Limpet cannot move a window from one Space to another: macOS has no public API for that. It restores each window within the Space it is on.

## Command line

The same binary runs one-off commands, which is handy for scripts and for checking what Limpet would do:

```sh
/Applications/Limpet.app/Contents/MacOS/Limpet --status
/Applications/Limpet.app/Contents/MacOS/Limpet --store
/Applications/Limpet.app/Contents/MacOS/Limpet --restore --dry-run
/Applications/Limpet.app/Contents/MacOS/Limpet --restore
```

Add `--only <bundle id>` to save or restore a single app, for example `--store --only com.apple.Safari`.

These use the Accessibility permission of the terminal you run them from.

## Licence

MIT. See [LICENSE](LICENSE).

Limpet is an independent project. It is not affiliated with or endorsed by Cordless Dog, the makers of Stay, or by the makers of Display Maid.

---

*Keywords: restore window positions on Mac, save window layout macOS, windows move after disconnecting external monitor, windows rearranged after sleep, multi-monitor window manager, remember window position per display, open-source Stay alternative, Stay for Mac alternative, free Display Maid alternative.*
