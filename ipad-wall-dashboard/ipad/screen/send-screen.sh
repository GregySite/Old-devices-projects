#!/bin/bash
# Sends the Mac's screen to the iPad's "Screen" app (H.264 video, decoded by the iPad's chip).
#   ./send-screen.sh            over Wi-Fi (dashboard.local)
#   ./send-screen.sh 192.168.1.20   over Wi-Fi, to this address
#   ./send-screen.sh usb        through the USB cable
#   ./send-screen.sh usb pattern  animated test pattern, to check the iPad
# Ctrl-C to stop: the iPad goes back to the dashboard by itself.
# Settings: WIDTH=1600 (width in pixels), BITRATE=6M (bitrate), FPS=30 (frames per second).
# The first time, macOS asks for permission to record the screen (System Settings > Privacy).
cd "$(dirname "$0")/../.."
HERE="$(pwd)"
WIDTH=${WIDTH:-1600}; BITRATE=${BITRATE:-6M}; FPS=${FPS:-30}
TARGET=${1:-dashboard.local}

if [ "$TARGET" = usb ]; then
    pgrep -f "ipad_usb_relay.py 5001" >/dev/null || { python3 tools/ipad_usb_relay.py 5001 5000 >/dev/null 2>&1 & }
    sleep 1
    pgrep -f "ipad_usb_relay.py 8082" >/dev/null || { python3 tools/ipad_usb_relay.py 8082 8080 >/dev/null 2>&1 & }
    sleep 1
    API=http://127.0.0.1:8082; DEST=tcp://127.0.0.1:5001
else
    API=http://$TARGET:8080; DEST=tcp://$TARGET:5000
fi

# asks the dashboard server to open the Screen app (it unlocks the iPad if needed)
curl -s -m 8 -X POST -H "Content-Type: application/json" -d '{"action":"screen"}' "$API/api/action" >/dev/null || { echo "iPad unreachable ($TARGET)"; exit 1; }
sleep 4

# "pattern" as 2nd argument: animated test pattern (ffmpeg), to check the iPad without capturing the screen
if [ "$2" = pattern ]; then
    exec ffmpeg -hide_banner -loglevel warning -stats -re -f lavfi -i "testsrc2=size=1280x720:rate=30" \
        -c:v h264_videotoolbox -realtime 1 -b:v 4M -g 30 -bf 0 -profile:v main -f h264 "$DEST"
fi

# capture with ScreenCaptureKit (sender/screen-sender program, built with: swiftc -O -o sender/screen-sender sender/main.swift)
H=${DEST#tcp://}
exec "$HERE/ipad/screen/sender/screen-sender" "${H%:*}" "${H##*:}" "$WIDTH" "${BITRATE%M}" "$FPS"
