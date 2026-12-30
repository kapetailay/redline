<p align="center"><img src="logo.png" width="128" alt="Redline logo"></p>

# Redline

A free, open source volume booster for Mac. No price, no trial, no ads.

**[Download Redline](https://github.com/kapetailay/redline/releases/latest/download/Redline.zip)**

Needs a Mac with an Apple chip (M1 or newer) and macOS 26 or later.

## What it does

- Makes your Mac speakers louder than 100%.
- Boosts everything, or sets the level for each app.
- Has sound modes for voice and music.
- Lets your volume keys keep going past 100%.
- Tunes itself to your speaker with a short test sound.
- Compares Redline with the original at the same loudness, so you can hear what it does to the sound.
- Limits the boost on headphones.

## How much louder?

It depends on how quiet the sound is to begin with. The quieter it is, the more Redline can add. These compare Redline at 100% boost with normal macOS sound, both at full Mac volume, on one MacBook:

| Sound | Louder by | Sounds like |
|---|---|---|
| Quiet voice, such as a quiet video or call | about 14 to 19 dB (calculated) | roughly 2.5 to 3.5 times as loud |
| Voice at a normal level | about 8 dB (measured) | almost twice as loud |
| Music at a typical video level | about 10 dB (measured) | twice as loud |
| Music that is already loud | about 5 dB (measured) | almost 1.5 times as loud |

"Measured" means recorded in a room with a microphone. "Calculated" means worked out from those recordings and Redline's sound engine for voice 6 to 12 dB quieter, not recorded yet. "Times as loud" uses the common rule that 10 dB sounds twice as loud. Your Mac may differ.

## Install

1. Download and unzip Redline, then drag it to Applications.
2. Open it. macOS blocks it, because Redline is not signed through Apple's paid developer program. Close the warning.
3. Go to **System Settings > Privacy & Security**, scroll down and click **Open Anyway**.
4. Open Redline again, click the wave in the menu bar and turn it on. Allow audio recording when macOS asks.
5. Open Redline's settings and run **Speaker Fit**. Until you do, it uses the tuning of the Mac it was made on.

To remove it, turn off **Start at login**, quit Redline and drag it to the Trash.

## Protect your ears and speakers

Start with a low boost and raise it slowly, above all on headphones. The headphone limit has not been tested on real headphones yet. Loud sound can damage your hearing, and long, very loud sessions have not been tested. Redline does not turn off the Mac's own speaker protection. If you hear crackling, turn it down.

## Privacy

Redline handles sound on your Mac and does not save or send it. macOS calls the permission "audio recording" because Redline has to receive the sound to make it louder. The microphone is used only while Speaker Fit runs. The volume keys option needs the Accessibility permission.

## Shortcuts

| Action | Keys |
|---|---|
| On or off | Control Option Command B |
| Boost up | Control Option Command Up |
| Boost down | Control Option Command Down |

## Build it yourself

You need Xcode.

```bash
SIGN_ID=- ./install.sh
```

This runs the tests, builds Redline and puts it in Applications. The scripts in `tools/` that measure loudness need your own sound files in `tools/clips/`.

## License

[GPL-3.0](LICENSE). Use it, change it and share it. If you distribute a changed version, you must share its source under the same license.
