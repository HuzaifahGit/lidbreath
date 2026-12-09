# LidBreath

A small menu bar app that makes the glowing logo on the back of a 2026 MacBook Pro (PROLED XDR
display models) breathe. It also gives the moment you open the lid a startup feel: a sound and a
full-brightness glow, together.

- **Breathes like a person:** a quick inhale, a long, slow exhale, and only a short moment fully dark.
  Speed slider from 3 to 30 seconds per breath.
- **Same power as the steady glow (optional):** the peak follows your screen brightness so that a
  breath uses about the same LED power as macOS's normal steady glow. Or set your own maximum
  brightness, up to 1000 nits.
- **Lid-open moment:** the logo stays dark until the screen has lit and the speakers are ready, then
  lights at full brightness with a sound, holds for two seconds and eases into breathing. Closing the
  lid turns it off at once. A menu choice can hold it until you log in instead, so it starts as you
  unlock.
- **Light on the CPU:** macOS does the fading itself, so breathing adds about 0.1% of one CPU core.
  It never touches the screen or the keyboard backlight.
- **Low Power Mode:** breathing pauses and macOS's steady glow takes over.
- **Quitting** hands the logo back to macOS's own steady glow.

## Requirements

- A MacBook Pro with the glowing logo (PROLED XDR display). On other Macs the app quits at launch.
- macOS 14 or later. Tested on macOS 27.2.
- Xcode or the Xcode Command Line Tools (`xcode-select --install`) to build it.

## Install

```sh
git clone https://github.com/HuzaifahGit/lidbreath.git
cd lidbreath
./install.sh
```

This builds the app, installs it as `~/Applications/LidBreath.app` and starts it at login. A sun
icon appears in the menu bar. Run `./install.sh` again after changing the code.

Uninstall (the app goes to the Trash and the logo goes back to macOS):

```sh
./install.sh --uninstall
```

## The lid-open sound

Pick it from **Sound** in the menu:

- any of the sounds that come with every Mac (Glass is the default, plus Hero, Submarine, Purr and
  the rest), or
- **Choose a file…** for a sound of your own (mp3, m4a, wav, aiff, caf). It is copied to
  `~/Library/Application Support/LidBreath/`.

Short sounds work best, like a startup chime of a few seconds. A longer file, such as a whole song,
plays only its first 10 seconds and fades out.

The sound has its own volume slider: while it plays, the Mac's output is set to that level, then
your volume and mute come back.

LidBreath does not include or link to Apple's startup chime, which is Apple's copyrighted recording.
Use a sound you have the right to use.

## How it works

There is no public API for the logo. LidBreath talks to macOS's brightness service
(`BrightnessSystemClient` in the private CoreBrightness framework), the same way the other open
source logo apps do:

- The logo's brightness is a level (nits) times a factor from 0 to 1. Sending the display power
  events 4 and 2 (`DisplayPowerStateEvent`) makes macOS fade that factor to 0 and back to 1 over
  `LEPWMFactorFadeDuration` seconds, shaped by the `RampSpringProfile*` values. The screen and the
  keyboard ignore these two events. (Event 3 also dims the screen, and `DisplayLogicalState` and
  `ClamshellUpdate` also switch the keyboard backlight, so LidBreath never sends those.)
- The level comes from `LEPWMBrightnessNitsMapping`, macOS's screen-brightness to logo-brightness
  curve. LidBreath sets a flat curve for the level it wants and puts macOS's own curve back when it
  quits.
- **Smooth steps** (untick *Low-CPU breathing*) is a fallback that sets the level five times a second
  instead. It costs about 5% of one core, but keeps working if a macOS update changes the fades.

Everything here is undocumented and was found by testing. A macOS update can break it.

## Credits

The discovery that display power events 4 and 2 fade only the logo, and the ramp spring settings
that shape the fades, come from [HiroakiWest/logoglow](https://github.com/HiroakiWest/logoglow)
(MIT). LidBreath is a separate implementation with its own breath shape, power matching and lid-open
sequence. See also [LogoLight](https://github.com/Ark0N/LogoLight) for a full-featured logo app with
many more effects.

## Disclaimer

LidBreath is not affiliated with or endorsed by Apple. Apple, MacBook Pro and macOS are trademarks of
Apple Inc. It uses private macOS interfaces, comes with no warranty (see [LICENSE](LICENSE)), and you
use it at your own risk. If the logo ever stays dark or wrong after quitting, restart the Mac.
