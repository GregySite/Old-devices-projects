# Old Devices, New Life

Giving a real purpose back to Apple devices that nothing updates anymore: an **iPad 3** (2012, iOS 9.3.5, 32-bit A5X chip) and an **Apple TV 3** (2013, Apple TV Software 7.9, single core), both jailbroken.

Ground rule: **everything runs on the device itself**. No computer left on, no paid cloud service.

## Projects

| Project | In one sentence |
|---|---|
| [**Wall dashboard**](ipad-wall-dashboard/) | The iPad 3 becomes a self-contained wall display: clock, weather, Google Keep shopping list, Tuya smart-home control, Shabbat mode, emergency alerts, screen mirroring. A Perl server and native iOS apps written for iOS 9. |
| [**Offline SNES channel**](apple-tv/) | A tweak for the Apple TV's interface, found through reverse engineering, that launches the Super Nintendo emulator with no network at all. Plus a drop folder that sorts games into categories. |
| [**Retro games on the iPad**](ipad-retroarch/) | A folder on the Mac: drop a game in it and it lands in RetroArch on the iPad by itself, over USB or Wi-Fi. |
| [**Android gamepad**](android-gamepad/) | An Android phone poses as a Bluetooth keyboard and works as a gamepad for the iPad, because iOS 9 rejects ordinary gamepads. |

## Shared technical constraints

- **Old hardware:** 32-bit ARMv7 CPUs, 512 MB to 1 GB of RAM, iOS 9's Safari (ES5 JavaScript only), period OpenSSH and TLS.
- **No modern Xcode:** iOS 9 and iOS 8 are no longer supported. The apps and the tweak are built with clang, a period SDK and minimal `.tbd` stubs, then signed with `ldid`.
- **Frugality:** on the iPad, the server, the page and the display app were optimised down to a few percent of CPU so it can run day and night.

## Not in this repository

- Personal settings and credentials (Tuya, Google), SSH keys, the Android signing key. `*.example` files show the expected format.
- Games, BIOS files and third-party emulators. The Apple SDK, which cannot be redistributed.
- Build outputs.

## Credits

- Nunito and Quicksand fonts: SIL Open Font License (`OFL.txt` files alongside).
- Food icons: Twemoji, © Twitter, CC-BY 4.0 licence.
- Data: Open-Meteo (weather), Hebcal (Shabbat times and Hebrew date).
