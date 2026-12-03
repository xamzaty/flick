# Flick

Snap macOS windows with a two-finger swipe on the title bar. Free, open source, one Swift file, no dependencies.

Flick lives in the menu bar. Put two fingers on a window's title bar and swipe: a translucent preview shows where the window will land, the trackpad clicks each time the target changes, and when you lift your fingers the window glides into place.

## Gestures

Two-finger swipe on a window's title bar:

| Swipe | Result |
| --- | --- |
| ← | left half of the screen |
| → | right half of the screen |
| ↑ | maximize (fill the visible area) |
| ↓ | restore the previous size; if there is none, minimize |
| ↖ ↗ ↙ ↘ | the matching quarter of the screen |

The swipe follows your fingers, so it works the same with "Natural scrolling" on or off. Windows are matched to the screen they are on, so multiple displays work.

## Install

Requires macOS 13 or later and the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/xamzaty/flick.git
cd flick
./build.sh
```

`build.sh` compiles `main.swift`, signs the app, runs the built-in self-test, copies `Flick.app` to `~/Applications` and launches it.

On first launch macOS asks for **Accessibility** access (System Settings → Privacy & Security → Accessibility). Flick needs it to read and move other apps' windows and to see the swipes. Flick starts working as soon as you grant it.

### Keeping the permission across rebuilds

By default the app gets an ad-hoc signature, which changes with every build, so macOS asks for Accessibility again after each rebuild. If you build often, sign with a stable identity:

```sh
security find-identity -v -p codesigning        # list what you have
IDENTITY="Apple Development: Your Name (TEAMID)" ./build.sh
```

## Menu bar

The menu lists the gestures and has two items:

- **Launch at login** (on by default after the first run; turn it off and it stays off)
- **Quit**

## How it works

- A session-level event tap watches scroll-wheel events. Trackpad swipes carry a gesture phase, mouse wheels do not, so ordinary scrolling is never touched.
- A swipe only counts if it starts within the top 40 pt of the window under the cursor, found with `CGWindowListCopyWindowInfo`.
- Finger travel is classified into one of eight actions once it passes 60 pt. A horizontal or vertical swipe needs to be at least twice as long as the other axis, otherwise it counts as a diagonal.
- Windows are moved through the Accessibility API (`AXUIElement`), stepped at 60 fps with an ease-out curve. Apps that animate AX resizes themselves (Chrome, Electron) have `AXEnhancedUserInterface` switched off for the duration of the move.
- The window's original frame is remembered before the first snap, which is what ↓ restores.

Tunables are constants at the top of `main.swift`: `titleBarHeight`, `swipeThreshold`, `animationDuration` (set it to `0` for instant moves).

## Limitations

- The title-bar height is a fixed 40 pt. Apps with tall custom toolbars may need a different value.
- Moving windows through the Accessibility API can drop frames in heavy apps such as Xcode. Set `animationDuration = 0` if it stutters.
- Matching an AX window to its on-screen window uses the private `_AXUIElementGetWindow` function, with a frame comparison as a fallback.

## Development

```sh
swiftc -O main.swift -o Flick && ./Flick --selftest   # logic tests, prints "selftest ok"
swift icon.swift                                       # regenerates the app icon
```

The gesture classifier and the snap geometry are pure functions covered by `--selftest`.

## Credits

Inspired by Swish. Flick is an independent project and is not affiliated with it.

## License

[MIT](LICENSE)
