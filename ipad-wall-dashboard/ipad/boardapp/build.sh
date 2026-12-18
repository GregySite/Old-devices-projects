#!/bin/bash
# Builds BoardTuya.app (armv7 / iOS 9) like the Home app: Xcode's clang + hand-written symbol stubs.
set -e
cd "$(dirname "$0")"
STUBS="$PWD/stubs"
mkdir -p "$STUBS/usr/lib" "$STUBS/System/Library/Frameworks/UIKit.framework" build/BoardTuya.app
cat > "$STUBS/usr/lib/libSystem.tbd" <<'TBD'
--- !tapi-tbd
tbd-version: 4
targets: [ armv7-ios ]
install-name: /usr/lib/libSystem.B.dylib
current-version: 1.0
exports:
  - targets: [ armv7-ios ]
    symbols: [ dyld_stub_binder, _exit, _dlopen, _dlsym, ___udivsi3, ___divsi3, _memcpy, _memmove, _memset, ___bzero ]
...
TBD
cat > "$STUBS/usr/lib/libobjc.tbd" <<'TBD'
--- !tapi-tbd
tbd-version: 4
targets: [ armv7-ios ]
install-name: /usr/lib/libobjc.A.dylib
current-version: 1.0
exports:
  - targets: [ armv7-ios ]
    symbols: [ _objc_msgSend, _objc_msgSend_stret, _objc_getClass, _sel_registerName,
               _objc_allocateClassPair, _objc_registerClassPair, _class_addMethod ]
...
TBD
cat > "$STUBS/System/Library/Frameworks/UIKit.framework/UIKit.tbd" <<'TBD'
--- !tapi-tbd
tbd-version: 4
targets: [ armv7-ios ]
install-name: /System/Library/Frameworks/UIKit.framework/UIKit
current-version: 1.0
exports:
  - targets: [ armv7-ios ]
    symbols: [ _UIApplicationMain ]
...
TBD
CC="xcrun --sdk iphoneos clang"
FLAGS="-arch armv7 -target armv7-apple-ios9.0 -marm -Os -fno-objc-arc -fno-stack-protector -fno-builtin"
$CC $FLAGS -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" -c board.c -o build/board.o
$CC $FLAGS -nostdlib -Z -L"$STUBS/usr/lib" -F"$STUBS/System/Library/Frameworks" \
    -lSystem -lobjc -framework UIKit -Wl,-e,_main build/board.o -o build/BoardTuya.app/BoardTuya
cp Info.plist build/BoardTuya.app/Info.plist
cp Icon-76.png Icon-76@2x.png build/BoardTuya.app/
printf 'APPL????' > build/BoardTuya.app/PkgInfo
echo "OK : build/BoardTuya.app"
