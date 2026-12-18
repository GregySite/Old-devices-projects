# Retro games on the iPad 3: drop folder

RetroArch runs on the jailbroken iPad 3 (iOS 9) with ARMv7 cores: NES, Super Nintendo, Game Boy and GBA, Mega Drive, PlayStation 1, arcade, etc.

`send-games-ipad.sh` makes adding games as simple as drag and drop:

- drop a game into `~/iPad Games/<Category>/` on the Mac;
- launchd starts the script whenever the folder changes, and every 30 seconds;
- the script goes **through the USB cable first**: it starts a usbmuxd relay if needed (`../ipad-wall-dashboard/tools/ipad_usb_relay.py`). Otherwise it uses Wi-Fi;
- the game lands in `RetroArch/ROMs/<Category>/` on the iPad, in the same folder. The local file is moved to `Sent/`;
- transfers use `ssh "cat > file"` rather than `scp`. The iPad's old OpenSSH `scp` fails on paths with spaces or apostrophes.

Setup: copy the script, `ssh_config` and the USB relay to `~/Library/Application Support/ipad-games/`, then copy `net.dashboard.ipad-games.plist` to `~/Library/LaunchAgents/`, replacing `YOUR-NAME`.

To play, see the [Android gamepad](../android-gamepad/).
