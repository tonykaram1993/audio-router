# Audio Router

A menu bar app for macOS that decides where sound goes: to one output or several at once, from the microphone you want, with a volume for each.

> **Early.** It works on the one Mac it was made on, with macOS 27.3 on Apple silicon, a USB microphone, a display, and Bluetooth headphones. Sharing the Mac's sound, changing microphones during a recording, unplugging devices, sleep and long calls are not tested on a real Mac yet.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/popup-dark.png">
  <img src="docs/images/popup-light.png" width="620" alt="The keyboard popup: a text field on top, and under it the outputs and the microphones side by side">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-dark.png">
  <img src="docs/images/menu-light.png" width="300" alt="The menu: every output and microphone with a volume slider">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-busy-dark.png">
  <img src="docs/images/menu-busy-light.png" width="300" alt="The menu with two outputs combined, the microphone playing in headphones and the Mac's sound shared">
</picture>

*The popup, the menu, and the menu with two outputs combined. The devices are made up.*

## What it does

- **Outputs:** switch between them, or play on several wired ones at once. Bluetooth and AirPlay always play alone, because they lag behind.
- **Volume and mute** for every output and microphone, also for displays that have no volume control of their own, and for outputs that ignore theirs (turn those on in the settings).
- **Delay** per output, to line up combined ones.
- **Microphone level,** in the menu, and next to the menu bar icon while an app uses the microphone. The icon turns red when the microphone is at its limit, and a notification can tell you too.
- **Microphone knob and button:** the gain on a Logitech Yeti X itself has its own slider, and muting it here works like pressing its button, light included.
- **Your microphone stays:** when a headset connects, macOS likes to switch to its microphone. Audio Router switches back, unless you chose it yourself.
- **Hear your microphone** in your headphones or on any other output. It stops by itself when it starts to howl. Over Bluetooth you hear yourself late.
- **Share the Mac's sound** in a call, together with your voice.
- **Router Output and Router Mic:** two virtual devices that any app can pick. You can then change the real devices behind them in the middle of a call. Apps can still pick a real device and skip Audio Router.
- **Keyboard popup** in the middle of the screen, with outputs and microphones side by side. Or type what you want, like "earbuds 40".

The app switches devices, changes volumes and plays your microphone without the driver. Combined outputs, sharing sound, the two virtual devices, and the volume of devices without a control need it.

### Keys in the popup

| Key | |
|---|---|
| ⌃⌥Space | Open the popup (you can change this) |
| Type | Say what to do, see below |
| ↑ ↓ | Move |
| Tab | Outputs or microphones |
| Return | Use only this device |
| ⌘Return | Play on this output too, or stop |
| ← → | Volume |
| ⌘M | Mute |
| ⌘L | Hear your microphone |
| ⌘S | Share the Mac's sound |
| Esc | Dismiss a message, clear the text, then close |

While you type, the popup lists what the text can mean. Return does the marked action and closes the popup.

| Text | |
|---|---|
| `earbuds` | Play only there |
| `earbuds 40` | Play there, at 40% |
| `40`, `mic 40` | Set the volume of what you use now |
| `+ display` | Play there too |
| `stop display` | No longer play there |
| `webcam` | Use that microphone |
| `mute mic`, `unmute mic` | Mute or unmute |
| `hear`, `share` | Hear your microphone, share the Mac's sound |

⌃⌥Space is also what macOS uses to switch between keyboard layouts, if you have more than one.

### Sharing sound in a call

Pick **Router Mic** as the microphone in the call app, and a **real device** as its speaker. With Router Output as the speaker, the others would hear themselves.

## Build

You need macOS 15 or later and Apple's Command Line Tools (`xcode-select --install`). Xcode isn't needed.

```sh
scripts/test.sh             # runs all tests, installs nothing
scripts/build-app.sh        # builds "build/Audio Router.app"
scripts/install-app.sh      # builds it, moves it to /Applications and opens it
scripts/install-driver.sh   # asks first, needs your password and a restart
scripts/create-certificate.sh   # optional, see Permission
scripts/uninstall-driver.sh
```

To look around without touching your Mac's audio, start the app with made up devices:

```sh
swift run AudioRouter --demo
```

There is no ready made download.

## How it works

```
apps ──> Router Output ──> hidden tap ──> app ──> your outputs
your microphone ──> app ──> hidden feed ──> Router Mic ──> apps
```

- **`driver/`** is an Audio Server plug-in in C with the virtual devices. It only carries sound.
- **`Sources/RouterRT`** moves sound between devices, in C. Every device has its own clock, so each route measures the drift and corrects it.
- **`Sources/RouterCore`** makes all decisions, without system calls.
- **`Sources/RouterAudio`** talks to Core Audio.
- **`Sources/AudioRouter`** is the interface.

Apps play straight to the real device whenever that is enough. The Router is in between only for things that need it.

**Permission:** the app asks for the microphone the first time you use something that needs it. Passing on the sound of other apps counts as using a microphone too. Nothing is recorded, and the app makes no network connections. Without a certificate of your own, macOS asks again after every build. `scripts/create-certificate.sh` makes one in your keychain.

**Quitting** puts macOS back on a real output and microphone. If the app crashes while macOS uses Router Output, there is no sound until you start it again or pick another output.

## License

MIT, see [LICENSE](LICENSE). The driver is based on Orra Microphone, see [THIRD_PARTY.md](THIRD_PARTY.md).
