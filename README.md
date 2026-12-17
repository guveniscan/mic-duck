# mic-duck

Turns your Mac's volume down while your microphone is in use, and back up when you stop talking.

Built for talking to voice-driven tools (dictation, coding assistants, voice chat) with a video or music playing in the background. While you speak, the background audio drops to a murmur, so it doesn't distract you or leak into your mic. A second after you stop, your volume comes back.

- Reacts to **any** app using the mic: no per-app setup.
- Lives in the menu bar: see its state, pause it, pick a level.
- Restores your previous volume afterwards. If you change the volume yourself while it's lowered, your choice is kept.
- One small Swift file, no dependencies, nothing but Apple's Core Audio.

## Install

Requires macOS and the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/guveniscan/mic-duck.git
cd mic-duck
./install.sh
```

This builds `~/.local/bin/mic-duck`, starts it, and registers it to start at login. A microphone icon appears in the menu bar.

## Menu bar

| Icon | Meaning |
|---|---|
| Mic outline | Watching the microphone |
| Filled mic | Mic is on, volume lowered |
| Mic with a slash | Paused |

The menu lists the apps that have the mic open. Click one to **ignore** it, so its mic use no longer lowers the volume (click again to stop ignoring it). The input level meter in System Settings → Sound is ignored by default, because it keeps the mic open for as long as that pane is showing.

From the menu you can also:

- **Pause for 1 hour**, or **Pause** until you resume (for example, on a call where you want to hear the video)
- Choose the **volume while talking**: Mute, 0.1%, 0.5%, 1%, 2%, 5%, 10% or 20%
- Turn **Start at Login** on or off
- **Quit** (it starts again at your next login if Start at Login is on)

## Settings

Settings chosen in the menu are remembered. You can also set them when installing:

| Option | Default | Meaning |
|---|---|---|
| `--level PERCENT` | `0.5` | Volume while the mic is on, from 0 to 100. `0` mutes completely. |
| `--delay SECONDS` | `1.0` | How long to wait after the mic turns off before restoring the volume, so short pauses mid-sentence don't make the sound jump. |

```sh
./install.sh --level 0          # mute completely while talking
./install.sh --level 5 --delay 2
./install.sh --level 3          # any value, not just the ones in the menu
```

Why so low by default? macOS volume isn't linear: the bottom of the slider is still clearly audible. 0.5% sounds like voices behind a closed door: you can tell something is playing, but it doesn't pull your attention. Very low values may round to silence on some audio devices; if so, try 1–2%.

## Uninstall

```sh
./uninstall.sh
```

## Notes

- **The whole system volume is lowered**, not just the app playing in the background. macOS has no built-in per-app volume control.
- **Bluetooth headsets (e.g. AirPods)** switch to a lower-quality call mode when the mic opens. That's macOS, not mic-duck.
- **If your volume stays low**, some app is keeping the mic open. The menu shows which one; ignore it if it isn't you talking.
- **Switching output** (plugging in headphones, changing speakers) while the volume is lowered gives the old device its volume back and lowers the new one.
- Per-app detection needs macOS 14.2 or later. On older versions mic-duck reacts to the default input device being in use, and can't ignore apps.
- Activity is logged to `~/Library/Logs/mic-duck.log`.

## License

MIT
