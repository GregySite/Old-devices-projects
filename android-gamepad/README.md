# iPad gamepad: an Android phone as a Bluetooth controller

## The problem

iOS 9 only accepts "MFi"-certified controllers and Bluetooth **keyboards**. An ordinary gamepad, or a phone, is not recognised.

## The solution

Since Android 9 (API 28), the `BluetoothHidDevice` API lets a phone present itself as a HID device. So the app registers as a **Bluetooth keyboard**, with an 8-byte boot keyboard descriptor, and draws a Super Nintendo gamepad in landscape. Each button sends a key, and RetroArch maps those keys to the controller:

| Gamepad | Key | HID code |
|---|---|---|
| D-pad | arrows | 0x4F to 0x52 |
| A / B / X / Y | X / Z / S / A | 0x1B / 0x1D / 0x16 / 0x04 |
| L / R | Q / W | 0x14 / 0x1A |
| Start / Select | Enter / right Shift | 0x28 / modifier 0x20 |

## The detail that changed everything

With the first version, keys sometimes stayed "held": menus scrolled endlessly. The Bluetooth link goes to sleep between reports, and a "key released" report could get lost. Version 1.2 sends **the full gamepad state every 30 ms** from a dedicated thread, and resends a report if it failed. A lost release is corrected by the next report.

The app also remembers the last paired device, reconnects to it automatically, and releases every key when it goes to the background.

## Building without Gradle

`build.sh` chains `javac`, `d8`, `aapt2`, `zipalign` and `apksigner`, with OpenJDK 17 and the Android SDK (build-tools 34, platform android-34). The signing key `signature.keystore` is created on the first run: `KS_PASS=<password> ./build.sh`. Keep it, or the app can no longer be updated without uninstalling it.

The code avoids Java lambdas: `android.jar` does not provide `LambdaMetafactory` when compiling without Gradle.
