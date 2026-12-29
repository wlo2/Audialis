<p align="center">
  <img src="icon.png" alt="Audialis Logo" width="128">
</p>

<h1 align="center">Audialis</h1>

<p align="center">
  The first macOS app that combines <b>per-device parametric EQ</b> and <b>output device priority</b> without triggering the <b>privacy dot</b>.
  <br>
  A minimal menu bar app, native to Apple Silicon, that also gives <b>each app its own volume</b>.
</p>

<p align="center">
  Completely free and open source • Inspired by <a href="https://github.com/cvknage/equaliser">Equaliser</a> and <a href="https://github.com/tobi/AudioPriorityBar">AudioPriorityBar</a>
</p>

<p align="center">
  <img src="docs/panel.png" alt="The Audialis panel: a volume slider for each app, and output devices in order of priority" width="338">
</p>

## Features

- A 10-band parametric equalizer for each output device. Shape the curve with the mouse or type exact values, and drop in presets from Peace, Equalizer APO and AutoEq.
- Output devices in order of priority: the highest connected one plays. Devices are added when they are first connected.
- No privacy dot in the menu bar, and no microphone or screen recording permission.
- Volume and mute for each app. Apps are added to the list when they play a sound, and their volume is remembered. Apps you have adjusted or muted come first, and the list is collapsed after five.
- Right-click an app to reset it to 100% or remove it from the list. A removed app comes back at 100% as soon as it plays a sound.
- Sound from helper processes counts as the app's own: Quick Look previews belong to Finder, web pages to Safari, and so on.
- Volume keys work for devices without a volume of their own, such as HDMI displays and many DACs.
- Autostart toggle.

## First run

1. Launch the app and click its icon in the menu bar.
2. Click **Install Driver…** and enter your password. Sound stops for a moment while macOS restarts its audio service.
3. Play something. The app shows up in the list with a volume slider.

To make Quick Look quieter, preview a sound file in Finder once, then lower **Finder**.

The priority list works without the driver.

If macOS flags the app as quarantined after downloading or copying it:

```bash
xattr -dr com.apple.quarantine /Applications/Audialis.app
```

## Output priority

- Drag devices to reorder them, or right-click one to move or forget it. Disconnected devices keep their place.
- New devices start in this order: headphones and Bluetooth, USB and Thunderbolt sound cards, the Mac's speakers, everything else.
- Click a device to use it now. Choosing one in the macOS Sound menu does the same. It stays until it is disconnected or a higher one connects; **Follow Priority** goes back right away.
- To only switch by hand, turn off automatic switching in **Settings**.

Alert sounds move along with the output, unless you chose another device for them in **System Settings → Sound**. Sounds that macOS plays through the normal output are listed as **System Sounds**.

Only outputs are managed. Audialis never changes the microphone.

## Equalizer

Click **EQ** next to a device to open its equalizer. The button is highlighted while the equalizer changes the sound of that device.

<p align="center">
  <img src="docs/equalizer.png" alt="The equalizer of a USB DAC: five numbered bands on a graph with the resulting curve, and their exact values below" width="720">
</p>

- Drag a point to change frequency and gain, scroll to change its width (Q), double-click to add a point. Every value can also be typed below the graph. ⌘Z undoes changes.
- The white or black line is the resulting curve of all bands. It is calculated by the same code that plays the sound.
- **Preamp** lowers the sound to make room for boosted bands. **Automatic** lowers it just enough that they can't clip. If you set it by hand and it is too high, a warning tells you by how much.
- The switch turns the equalizer off and on to compare. With boosted bands, the sound is louder while it is off, because the preamp is off too.
- Click the name of the preset, under the name of the device, to rename it.
- A USB device keeps its equalizer on any port. Two USB devices of the same model share one.

**Import…** reads these files. You can also drop one on the equalizer window.

| Format | From |
|--------|------|
| `.peace` | [Peace](https://sourceforge.net/projects/peace-equalizer-apo-extension/) |
| `.txt` | [Equalizer APO](https://sourceforge.net/projects/equalizerapo/) and the ParametricEQ files of [AutoEq](https://github.com/jaakkopasanen/AutoEq) |
| `.yaml` | Audialis |

A preset that Audialis can't play as intended, such as one with more than 10 bands, other filter types or separate curves for left and right, is refused with the reason.

**Export…** writes a small text file:

```yaml
# Audialis equalizer
name: "My headphones"
preamp: -5                # or auto
bands:
  - {type: low_shelf, frequency: 105, gain: 5, q: 0.7}
  - {type: peak, frequency: 4970, gain: -4, q: 6}
  - {type: high_shelf, frequency: 9000, gain: 1.5, q: 0.7, enabled: false}
```

The filters are those of the [Audio EQ Cookbook](https://www.w3.org/TR/audio-eq-cookbook/), like in Equalizer APO, so the same numbers give the same sound.

## How it works

macOS has no per-app volume. Audialis installs an audio driver with a virtual output and makes it the system output. The Sound menu shows it as the real device with "(Audialis)" added, such as **MacBook Air Speakers (Audialis)**:

```
apps ──▶ Audialis driver ──shared memory──▶ Audialis app ──▶ headphones, DAC, speakers
         (each app's volume)                (plays the mix)
```

- **No privacy dot.** The dot appears when an app opens an audio input or captures other apps. Audialis does neither: apps play to its driver as they would to any speaker. When a headset has a microphone, its input is explicitly left off.
- **No resampling.** The driver runs at the sample rate of the real device, and its clock is steered to follow that device's clock.
- **Quiet from the first sample.** The driver knows the volume of a helper such as `QuickLookUIService` before it starts to play.
- **Fails safe.** The virtual output exists only while the app runs. If the app quits or crashes, the driver removes it and macOS returns to a real device.

The shared memory can only be opened by you and macOS's audio service. Like with other virtual audio drivers, a program already running under your account could ask the driver for the sound being played.

- **Clean volume control.** Volume is calculated in 32-bit floating point, and at 100% without an equalizer the sound passes through unchanged. Turned down, it stays far above audible noise, but a 24-bit output leaves more room than a 16-bit one. For a display without its own macOS volume, set its built-in level to a normal maximum and use the volume keys from there.

- **An up-to-date Sound menu.** macOS ignores a renamed device, so after switching devices Audialis sets the output to a real device and back at once.

### Limits

- The equalizer works only while Audialis is running and per-app volume is on.
- Sound is stereo while per-app volume is on. Surround and Dolby Atmos are mixed down by the playing app or macOS, and head tracking for AirPods is not available.
- Playback is about 30 ms later. The driver reports the delay, so video players stay in sync.
- Don't run it together with other apps that insist on their own output, such as Equaliser or AudioPriorityBar. If another app keeps changing the output, Audialis stops and tells you.

## Uninstall

1. **Settings → Uninstall Driver…**
2. Quit Audialis and delete the app.

If the app is already gone, remove the driver by hand:

```bash
sudo rm -rf /Library/Audio/Plug-Ins/HAL/Audialis.driver && sudo killall coreaudiod
```

## Local build

Needs macOS 14.4 or later and Xcode. From the repo root:

```bash
./package.sh
```

This builds the app and the driver, assembles and signs `Audialis.app`, creates `Audialis.dmg`, and launches the app. Use `--no-launch` to skip the last step.

Audialis needs no privacy permissions, so the signature is ad-hoc by default. To use a certificate, run `SIGN_IDENTITY="Name" ./package.sh`.

After changing the driver, increase `CFBundleVersion` in `Driver/Info.plist`; the app then offers to update the installed one.

### Tests

```bash
swift test
```

The tests load the driver without installing it, simulate devices whose clocks run too fast or too slow, and compare the equalizer's sound with the published formulas.

| Path | What it is |
|------|------------|
| `Sources/Audialis` | The app: `AudioEngine` decides and routes, `PriorityLadder` and `AppVolumes` hold the rules |
| `Sources/AudialisDriver` | The HAL plug-in |
| `Sources/AudialisCore` | Shared by both: shared memory, clock, playback, equalizer |

## License

GPL-3.0, see [LICENSE](LICENSE).
