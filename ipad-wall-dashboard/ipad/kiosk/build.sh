#!/bin/bash
# Builds Kiosk.app for armv7 / iOS 9 with Xcode's clang and home-made symbol stubs
# (the current iOS SDK no longer has 32-bit libraries). Produces build/Kiosk.app.
set -e
cd "$(dirname "$0")"
STUBS="$PWD/stubs"
mkdir -p "$STUBS/usr/lib" "$STUBS/System/Library/Frameworks/UIKit.framework" build/Kiosk.app

cat > "$STUBS/usr/lib/libSystem.tbd" <<'EOF'
--- !tapi-tbd
tbd-version: 4
targets: [ armv7-ios ]
install-name: /usr/lib/libSystem.B.dylib
current-version: 1.0
exports:
  - targets: [ armv7-ios ]
    symbols: [ dyld_stub_binder, _exit, _puts, _dlopen, _dlsym, ___udivsi3, ___divsi3 ]
...
EOF
cat > "$STUBS/usr/lib/libobjc.tbd" <<'EOF'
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
EOF
cat > "$STUBS/System/Library/Frameworks/UIKit.framework/UIKit.tbd" <<'EOF'
--- !tapi-tbd
tbd-version: 4
targets: [ armv7-ios ]
install-name: /System/Library/Frameworks/UIKit.framework/UIKit
current-version: 1.0
exports:
  - targets: [ armv7-ios ]
    symbols: [ _UIApplicationMain ]
...
EOF

CC="xcrun --sdk iphoneos clang"
FLAGS="-arch armv7 -target armv7-apple-ios9.0 -marm -Os -fno-objc-arc -fno-stack-protector"
$CC $FLAGS -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" -c kiosk.c -o build/kiosk.o
$CC $FLAGS -nostdlib -Z -L"$STUBS/usr/lib" -F"$STUBS/System/Library/Frameworks" \
    -lSystem -lobjc -framework UIKit -Wl,-e,_main build/kiosk.o -o build/Kiosk.app/Kiosk
cp Info.plist build/Kiosk.app/Info.plist
printf 'APPL????' > build/Kiosk.app/PkgInfo
file build/Kiosk.app/Kiosk
otool -L build/Kiosk.app/Kiosk
echo "OK : build/Kiosk.app"
