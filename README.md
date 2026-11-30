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

- Save all window positions and sizes with one click, per display arrangement.
- Restore automatically when displays are connected, disconnected or rearranged.
- Restore an app's windows when that app launches.
- Restore after wake from sleep when the displays changed while asleep.
- Lives in the menu bar; no Dock icon.
- No network access, no analytics, no account. Layouts stay in a JSON file on your Mac.
- Uses only the public macOS Accessibility API.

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

There is no prebuilt download yet, so building from source is the only way to install.

## Use

Click the Limpet icon in the menu bar.

1. Arrange your windows the way you like them.
2. Choose **Save Window Positions**.
3. Repeat once for each monitor setup you use.

From then on Limpet restores the matching layout by itself. **Restore Window Positions** does it on demand, and **Open at Login** keeps Limpet running after a restart.

## How it works

- A display arrangement is identified by each display's vendor, model, serial number and bounds.
- For every app, Limpet records each window's frame, title, subrole, document and the roles of its top-level accessibility children.
- On restore, live windows are matched to saved ones by a score over those fields, so a window is still recognised after its title changes.
- Each matched window is positioned, sized, then positioned again, which avoids the size being clamped by the display it started on.

Files Limpet writes:

| File | Purpose |
| --- | --- |
| `~/Library/Application Support/Limpet/layouts.json` | Saved layouts |
| `~/Library/Application Support/Limpet/layouts.previous.json` | The layouts file before the last save |
| `~/Library/Logs/Limpet.log` | What was saved and restored, and when |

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

## Limitations

Limpet is version 0.1 and deliberately small.

- Minimised and full-screen windows are skipped.
- Windows on other Spaces (Mission Control desktops) are untested.
- There are no per-window rules, keyboard shortcuts, AppleScript or Shortcuts actions. Stay has all of these, so use it if you need them.
- If `build.sh` finds no Apple Development certificate it signs ad hoc, and macOS then asks for the Accessibility permission again after each rebuild.

## Uninstall

```sh
rm -rf /Applications/Limpet.app
rm -rf ~/Library/Application\ Support/Limpet ~/Library/Logs/Limpet.log
```

Then remove Limpet from **Privacy & Security → Accessibility**.

## Licence

MIT. See [LICENSE](LICENSE).

Limpet is an independent project. It is not affiliated with or endorsed by Cordless Dog, the makers of Stay, or by the makers of Display Maid.

---

*Keywords: restore window positions on Mac, save window layout macOS, windows move after disconnecting external monitor, windows rearranged after sleep, multi-monitor window manager, remember window position per display, open-source Stay alternative, Stay for Mac alternative, free Display Maid alternative.*
