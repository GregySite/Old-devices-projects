# Apple TV 3: Super Nintendo games, even without a network

A jailbroken Apple TV 3 (Apple TV Software 7.9, iOS 8.4.4, single-core ARMv7) running the ATVSNES channel, a Super Nintendo emulator.

## 1. Offline SNES channel (`snes-offline/`)

### The problem

Without a network, the Apple TV refuses to open **any** added channel and shows "Your Apple TV is not connected to the network", even though an emulator needs nothing online.

### The approach

1. **Static analysis** of the `AppleTV` application: Objective-C classes and methods extracted (`otool -oV`), disassembly (`llvm-objdump`) and localised strings. First suspect: `-[ATVApplianceController _installControllerView]`, which calls `+[ATVNetworkUtilities physicalNetworkAvailable]` and `+internetAvailable`.
2. **First fix** on that path: it loaded without errors but had no effect. The message still appeared.
3. **Instrumentation:** I added a log to the tweak that records the **call stack** every time a network check fails or the alert is requested. I reproduced the block, then mapped the recorded addresses back to the binary, accounting for the ASLR slide. The real path was different: `-[ATVMainMenuController _pushControllerForAppliance:]`, then `-[ATVMerchantAppliance applianceController]`, then `-[ATVMerchantCoordinator rootControllerForMerchantIdentifier:]`. Added channels are handled as "partner" channels, and that is where the network and internet are checked.
4. **Final fix:** during that call, and **only** when the channel identifier contains "snes", both checks answer "yes". Every other channel, like Netflix or YouTube, keeps its normal behaviour.

### Implementation

- The code uses the **plain Objective-C runtime** (`method_setImplementation`), with no dependency on libsubstrate. It is loaded by MobileSubstrate, filtered to `com.apple.lowtide`.
- A load trace is written to `/var/mobile/Media/SNESOffline.txt`.
- If the expected classes are missing, the tweak changes nothing.

```sh
xcrun clang -target armv7-apple-ios8.0 -isysroot <iPhoneOS8.4.sdk> -dynamiclib -Os \
  -framework Foundation SNESOffline.m -o SNESOffline.dylib
# on the Apple TV:
#   /Library/MobileSubstrate/DynamicLibraries/SNESOffline.dylib (+ .plist)
#   ldid -S SNESOffline.dylib && killall AppleTV
```

To remove it, delete both files, then run `killall AppleTV`.

## 2. Game drop folder (`game-dropbox/`)

A folder on the Mac, `~/Apple TV Games`, watched by launchd:

- a game dropped into a subfolder, for example `Mario/`, shows up on the Apple TV as "Mario · Game name". ATVSNES does not support subfolders, so categories are done through the `titles.plist` file and sorting by name;
- `.zip` files are unpacked, and sent files are moved to `Sent/`;
- **the Apple TV is found even when its address changes**: the script tries the last known address, then scans the local network and recognises the device by its **SSH key fingerprint**, so it never sends to another device;
- a macOS notification reports each transfer.

Setup: copy `send-games.sh` to `~/Library/Application Support/apple-tv-games/`, create a `settings` file there (`ATV_IPS`, `ATV_FINGERPRINT`), then copy `net.dashboard.apple-tv-games.plist` to `~/Library/LaunchAgents/`, replacing `YOUR-NAME` with your user name.
