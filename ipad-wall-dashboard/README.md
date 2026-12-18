# iPad 3 wall dashboard

A 2012 iPad 3, stuck on iOS 9.3.5, turned into a self-contained wall display for the home.

## What it shows and does

- **Time, date and Hebrew date**, in 12 or 24-hour format.
- **Weather** now and for the coming days (Open-Meteo), indoor temperature and humidity read from a Tuya sensor, and an "animated sky" that follows the weather: stars, clouds, rain, snow, lightning.
- **Shared Google Keep shopping list**: check, add and remove items from the screen. Items get icons, and quick taps are batched before being sent.
- **Tuya smart home**: one button per device, group buttons ("turn everything off"), timers (the water heater switches itself off), and management of the call quota of Tuya's free plan.
- **Shabbat and holidays mode**: a dedicated screen with no active button, from candle lighting to havdalah, based on Hebcal's times.
- **Israeli civil-defence alerts**: real-time monitoring of the chosen zones. An alert wakes the screen and brings the dashboard back to the front, even during screen mirroring.
- **RSS news**, with words to exclude.
- **Presence detection** with the front camera, and **automatic brightness** that follows sunrise and sunset.
- **Screen mirroring**: the iPad shows the screen of a Mac, a PC or an Android phone.
- **Full settings page**, reachable from any phone in the house at `http://dashboard.local/settings`.

## Architecture

```
iPad 3 (jailbroken)
├── server.pl             Perl HTTP server (ports 8080 and 80), started by launchd
│   ├── JSON caches        weather, Keep, Tuya, Hebcal… refreshed at suitable intervals
│   ├── Tuya client        HMAC-SHA256 signed cloud API, cached token, quota tracking
│   ├── Google Keep client Keep's private API (master token obtained once on the Mac)
│   ├── alerts process     civil-defence feed polled every 2 s
│   └── mDNS responder     announces "dashboard.local", which iOS 9 does not publish by itself
├── www/                  strict-ES5 page for iOS 9's Safari
├── kiosk/                native full-screen app (UIWebView) + camera and brightness
├── screen/               native screen-receiver app (H.264 and RTMP, hardware decoding)
├── video/, boardapp/     small helper apps
└── com.dashboard.server.plist   LaunchDaemon for the server
```

### Some interesting problems

- **Perl without modules:** the iPad only has a bare Perl. The server uses core modules only (`JSON::PP`, `IO::Socket`, `Digest::SHA`) and calls `curl` for HTTPS.
- **CPU load:** at first the server hit 98 % and the page used 40 %, because the date was rewritten every second and the whole DOM was redrawn. Keeping the computed JSON in memory until its caches change, and a page that only touches the DOM when content really changes, brought everything down to a few percent.
- **Screen mirroring without AirPlay:** the `screen` app receives a raw H.264 stream over TCP, or hosts a tiny RTMP server for phones, and displays it with `AVSampleBufferDisplayLayer` thanks to the A5X's hardware decoder. On the Mac side, the sender uses ScreenCaptureKit and VideoToolbox (`screen/sender/main.swift`).
- **Native apps without Xcode:** written in C against the Objective-C runtime (`objc_msgSend`), linked against small `.tbd` files (each app's `stubs/` folder) instead of a full SDK, and signed with `ldid`.
- **Lightweight presence detection:** twice a second, the camera image is reduced to a 16 × 12 grid of brightness values, and only those cells are compared.

## Setup (summary)

1. Jailbreak the iPad, then install OpenSSH, curl and perl from an armv7 Cydia repository.
2. Copy `ipad/` to `/var/root/dashboard`, and `config.example.json` to `config.json`.
3. Copy `com.dashboard.server.plist` to `/Library/LaunchDaemons/` and load it with `launchctl load`.
4. Build and install the apps with their own `build.sh`, then run `uicache`.
5. Open `http://<iPad address>:8080/settings` to configure the rest: Tuya, Keep, city, etc.

Tuya credentials require a free project on platform.tuya.com, linked to your Smart Life account. For Google Keep, `tools/keep_setup.py` obtains the token once, on a computer.

## Tools (`tools/`)

- `ipad_usb_relay.py`: TCP relay over the USB cable (usbmuxd), to SSH in without Wi-Fi.
- `ssh_config.example`: the options needed for iOS 9's old OpenSSH.
- `keep_setup.py`: obtains the Google Keep token.

`mac-prototype/` holds the very first version, tested on a Mac before porting to the iPad.

> ⚠️ Pitfall: on the iPad, `/var` is a symlink to `/private/var`. Extracting an archive from `/` with `var/...` paths replaces that link with a real folder and makes the iPad unusable. Always extract directly into `/private/var`.
