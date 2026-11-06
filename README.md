# mic-duck

Turns your Mac's volume down while your microphone is in use, and back up when you stop talking.

Built for talking to voice-driven tools (dictation, coding assistants, voice chat) with a video or music playing in the background. While you speak, the background audio drops to a murmur, so it doesn't distract you or leak into your mic. A second after you stop, your volume comes back.

- Reacts to **any** app using the mic: no per-app setup.
- Restores your previous volume afterwards. If you change the volume yourself while it's lowered, your choice is kept.
- One small Swift file, no dependencies, nothing but Apple's Core Audio.

## Install

Requires macOS and the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/guveniscan/mic-duck.git
cd mic-duck
./install.sh
```

This builds `~/.local/bin/mic-duck` and registers it to start at login.

## Settings

Pass options to `install.sh` (run it again to change them):

| Option | Default | Meaning |
|---|---|---|
| `--level PERCENT` | `0.5` | Volume while the mic is on, from 0 to 100. `0` mutes completely. |
| `--delay SECONDS` | `1.0` | How long to wait after the mic turns off before restoring the volume, so short pauses mid-sentence don't make the sound jump. |

```sh
./install.sh --level 0          # mute completely while talking
./install.sh --level 5 --delay 2
```

Why so low by default? macOS volume isn't linear: the bottom of the slider is still clearly audible. 0.5% sounds like voices behind a closed door: you can tell something is playing, but it doesn't pull your attention. Very low values may round to silence on some audio devices; if so, try 1–2%.

## Uninstall

```sh
./uninstall.sh
```

## Notes

- **The whole system volume is lowered**, not just the app playing in the background. macOS has no built-in per-app volume control.
- **Bluetooth headsets (e.g. AirPods)** switch to a lower-quality call mode when the mic opens. That's macOS, not mic-duck.
- **If your volume stays low**, some app is keeping the mic open (look for the orange dot in the menu bar).
- Activity is logged to `~/Library/Logs/mic-duck.log`.

## License

MIT
