# Notes for working on Audio Router

The README says what the app does and how it is built up. This file holds what you can't see from the code.

## Build and test

- `scripts/test.sh` runs every test in a few seconds: driver, engine (also with sanitizers) and logic. It installs nothing. Run it after every change.
- `scripts/build-app.sh` makes `build/Audio Router.app`. Quit the running app first, because the build replaces it. Stop it with a plain `kill <pid>` of that one process: it then puts macOS back on real devices. Never use `kill -9`.
- `scripts/install-app.sh` builds the app and puts it in `/Applications`, where the copy in daily use is. It quits and reopens the running app, so there is a short gap in the sound when the Router is in use: ask the user first.
- `swift run AudioRouter --demo` runs with made up devices. `--list-devices` prints what the app sees on this Mac and changes nothing. `--render-snapshots <folder>` draws the interface into images, which is also how `docs/images` is made.
- Only the Command Line Tools are needed. Without Xcode, SwiftUI's `@State` macro is missing, so views use `ObservableObject`.
- Changing `driver/` needs `scripts/install-driver.sh`, a password and a restart of the Mac. Ask the user first. Never kill `coreaudiod`.
- The app is signed with a local certificate when there is one (`scripts/create-certificate.sh`). A build signed in another way makes macOS ask for the microphone permission again.

## Privacy: this repo is public

- No names, email addresses, home folder paths, device names, serial numbers, logs or certificates. Screenshots show made up devices only.
- Commit as the author in this repo's local Git config, with UTC dates: `TZ=UTC git commit`.
- `scripts/privacy-check.sh` runs before each push. In a fresh clone, turn that on with `git config core.hooksPath scripts/hooks`.

## Decisions to keep

- Starting the app changes nothing on the Mac.
- Only wired outputs can be combined. Bluetooth and AirPlay play alone.
- Apps play straight to the real device whenever that is enough.
- Only the user changes the microphone. When macOS changes it along with an output, the app changes it back.
- The microphone is measured only while an app uses it or the menu or popup is open, so that macOS doesn't show it as on all the time. Bluetooth and phone microphones are not opened just to measure them.
- Hearing the microphone through speakers, and using a Bluetooth microphone, need a yes from the user. Sharing sound is off at every launch.
- All decisions are in `Sources/RouterCore`, which makes no Core Audio calls, so that tests can cover them with `FakeSystem`. The one exception is the mute that the Yeti X refuses, see below.

## Things that surprised us

- The Yeti X accepts an output volume and ignores it. Nothing tells such a device apart, so there is a setting for it.
- The Yeti X has two microphone levels: its knob (Logitech HID++, `MicrophoneKnobs.swift`) and the USB volume that macOS shows. It does not report when the knob turns, so the app asks every 0.4 s while the menu or popup is open.
- It also has two mutes: its button, with the red light, and the USB mute that macOS shows. Neither follows the other. The app sets only the button's, because with both on, pressing the button would not unmute. If the microphone refuses, `CoreAudioSystem` uses the USB mute. That is not decided in `RouterCore`, because it also has to work while the app quits. It was tested only with a made up refusal.
- macOS ties "Open at login" to the folder and the exact build that turned it on, because the app has no Apple certificate. After a move or a rebuild, the switch in the settings shows off and fails with "Operation not permitted", while the old entry stays. `install-app.sh` replaces the entry through System Events.
- macOS changes the default device a moment after it is told to. `setDefault` waits for that.
- Some USB microphones report a volume of infinity, which means silence.
- macOS saves the app's icon by bundle ID, per size. If it looks for one while the app is missing, it saves a blank icon, and no rebuild, new version or new path clears it. That is why `build-app.sh` swaps the new app in. Finder can show the right icon while notifications show the blank one. Clearing it means resetting the icon cache of macOS: ask the user first.
- Screenshots carry the color profile of the display, with its name. The app converts them to sRGB.

## Tested on a real Mac

Works: the driver on macOS 27.3, combined outputs, volumes, a display without a volume control, the volume keys, the popup, hearing the microphone in Bluetooth headphones, Router Mic (21 ms behind the microphone), the meter, the notification, and keeping the microphone when a headset connects.

Not tested yet: sharing sound, changing microphones during a recording, unplugging devices, sleep, a crash while macOS uses Router Output, and long calls.

Known: the microphone can hardly be heard through speakers. It is probably just quiet.
