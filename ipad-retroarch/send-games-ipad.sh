#!/bin/bash
# Automatically sends the games dropped in ~/iPad Games to RetroArch on the iPad 3.
# Started by launchd (net.dashboard.ipad-games) whenever the folder changes, and every 30 seconds.
# Goes through the USB cable (usbmuxd relay, started if needed), otherwise over Wi-Fi.
# .zip files are sent as they are: RetroArch can open them.
# Sent files are moved to the "Sent" subfolder.
# A subfolder (e.g. "iPad Games/Mario/game.nes") becomes the same folder in RetroArch (ROMs/Mario/).

SUPPORT="$HOME/Library/Application Support/ipad-games"
INBOX="$HOME/iPad Games"
SENT="$INBOX/Sent"
DEST=/var/mobile/Documents/RetroArch/ROMs
LOG="$HOME/Library/Logs/ipad-games.log"
CFG="$SUPPORT/ssh_config"
LOCK="/tmp/ipad-games.lock"

mkdir -p "$INBOX" "$SENT"
mkdir "$LOCK" 2>/dev/null || exit 0             # only one run at a time
trap 'rmdir "$LOCK"' EXIT
sleep 2                                         # let the Finder finish the copy in progress

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
notify() { osascript -e "display notification \"$1\" with title \"iPad Games\"" >/dev/null 2>&1; }

shopt -s nullglob nocaseglob
games=()
for ext in nes fds sfc smc gb gbc gba md gen smd sms gg a26 pce zip 7z; do
    games+=("$INBOX"/*."$ext")
    for sd in "$INBOX"/*/; do
        [ "$(basename "$sd")" = "Sent" ] && continue
        games+=("$sd"*."$ext")
    done
done
[ ${#games[@]} -eq 0 ] && exit 0

# 1. Find the iPad: USB first, otherwise Wi-Fi
HOST=""
if ! nc -z -G 2 127.0.0.1 2222 2>/dev/null; then
    nohup /usr/bin/python3 "$SUPPORT/ipad_usb_relay.py" 2222 22 >/dev/null 2>&1 &
    sleep 2
fi
if ssh -F "$CFG" -o BatchMode=yes -o ConnectTimeout=8 ipad true 2>/dev/null; then
    HOST=ipad
elif ssh -F "$CFG" -o BatchMode=yes -o ConnectTimeout=8 ipad-wifi true 2>/dev/null; then
    HOST=ipad-wifi
else
    log "iPad unreachable (neither USB nor Wi-Fi), ${#games[@]} game(s) waiting"
    exit 0
fi

# 2. Send each game
ok=0; failed=0
for g in "${games[@]}"; do
    parent="$(dirname "$g")"
    sub=""
    [ "$parent" != "$INBOX" ] && sub="$(basename "$parent")"
    name="$(basename "$g")"
    target="$DEST${sub:+/$sub}"
    qd=$(printf %q "$target"); qf=$(printf %q "$target/$name")   # protects spaces and apostrophes
    if ssh -F "$CFG" -o BatchMode=yes "$HOST" "mkdir -p $qd && cat > $qf" < "$g" 2>>"$LOG"; then
        mkdir -p "$SENT${sub:+/$sub}"
        mv -f "$g" "$SENT${sub:+/$sub}/"
        log "sent ($HOST): ${sub:+$sub/}$name"
        ok=$((ok+1))
    else
        log "failed: $(basename "$g")"
        failed=$((failed+1))
    fi
done
ssh -F "$CFG" -o BatchMode=yes "$HOST" "chown -R mobile:mobile $DEST; find $DEST -type f -exec chmod 644 {} +" 2>/dev/null

[ $ok -gt 0 ] && notify "$ok game(s) sent. In RetroArch: Load Content > ROMs."
[ $failed -gt 0 ] && notify "$failed game(s) could not be sent (see the log)."
exit 0
