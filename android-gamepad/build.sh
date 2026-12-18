#!/bin/bash
# Builds the "iPad Gamepad" app without Gradle: javac + d8 + aapt2 + apksigner.
# Output: iPadGamepad.apk
# The signing key is created on the first run; its password goes in KS_PASS (keep the key: without it, no more updates).
set -e
cd "$(dirname "$0")"
export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
export PATH="$JAVA_HOME/bin:$PATH"
SDK=/opt/homebrew/share/android-commandlinetools
BT=$SDK/build-tools/34.0.0
JAR=$SDK/platforms/android-34/android.jar
B=build
rm -rf $B && mkdir -p $B/classes $B/dex

javac -source 1.8 -target 1.8 -Xlint:-options -encoding UTF-8 -bootclasspath "$JAR" \
      -d $B/classes $(find src -name '*.java')
"$BT/d8" --release --min-api 28 --lib "$JAR" --output $B/dex $(find $B/classes -name '*.class')
"$BT/aapt2" link -o $B/base.apk -I "$JAR" --manifest AndroidManifest.xml \
      --min-sdk-version 28 --target-sdk-version 34
(cd $B/dex && zip -q ../base.apk classes.dex)
"$BT/zipalign" -f -p 4 $B/base.apk $B/aligned.apk

KS=signature.keystore
P="${KS_PASS:?set the signing key password in KS_PASS}"
if [ ! -f $KS ]; then
    keytool -genkeypair -keystore $KS -alias gamepad -keyalg RSA -keysize 2048 -validity 10000 \
            -storepass "$P" -keypass "$P" -dname "CN=iPad Gamepad" >/dev/null 2>&1
fi
"$BT/apksigner" sign --ks $KS --ks-pass env:KS_PASS --key-pass env:KS_PASS \
      --out iPadGamepad.apk $B/aligned.apk
"$BT/apksigner" verify iPadGamepad.apk && ls -l iPadGamepad.apk
