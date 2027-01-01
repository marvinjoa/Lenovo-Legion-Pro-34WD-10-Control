# Legion Control

A menu bar app and command-line tool for controlling the **Lenovo Legion Pro 34WD-10** monitor from a Mac.

- Brightness, contrast, volume, gamma, color presets and RGB levels
- HDR mode, game mode, dynamic contrast, aspect ratio and input
- Rear light: built-in effects, any fixed color with its own brightness, Ambilight, or off
- Ambilight follows the colors at the bottom edge of the screen, with adjustable area, speed and brightness
- The keyboard's volume, mute and brightness keys control the monitor

This is an unofficial project, not affiliated with Lenovo. Use it at your own risk.

## Requirements

- An Apple Silicon Mac with macOS 15 or later
- Xcode or its command line tools
- The monitor connected by USB-C. Fixed light colors need its USB connection.

Only tested on one setup: an M1 Max MacBook Pro with macOS 27.3. Other monitor models are not supported.

## Build

```sh
./build.sh
open "Legion Control.app"
```

The app is not signed with a developer certificate. To use the keyboard keys, turn them on in the app and allow
Legion Control under System Settings > Privacy & Security > Accessibility. Each rebuild resets that permission:
remove the app from the list and add it again.

The app sees all key presses in order to recognise the volume and brightness keys. It ignores and never stores the others.

Ambilight needs Legion Control allowed under System Settings > Privacy & Security > Screen & System Audio Recording.
It averages small pictures of the screen in memory and stores or sends nothing. It only works while the app is running.

## Command line

```sh
./legionctl status
./legionctl set brightness 70
./legionctl set volume -5
./legionctl light color blue
./legionctl light color ff8800 40
./legionctl light effect rainbow-wave fast
./legionctl light effect flashing slow 100 red
./legionctl help
```

Switching the input away from the Mac blanks its picture. You may need the monitor's own buttons to switch back.

## How it works

- Settings use DDC/CI over the video cable, through private macOS functions that a future update could break.
- Fixed light colors use the standard USB HID LampArray protocol.
- The monitor disconnects its light controller from USB while its own light setting is off. Choosing an effect or
  color wakes it again.
- Factory reset, menu lock and power commands are blocked.
- `watch` and `compare` help identify undocumented settings.

Other apps that control the monitor, such as Lenovo's display manager, can interfere if they run at the same time.

## Credits

The USB lighting code and the light effect protocol come from
[mac-dynamic-lighting](https://github.com/ondrejbohac/mac-dynamic-lighting) by Ondřej Boháč, used under the MIT license.
See `ThirdParty/mac-dynamic-lighting`.
