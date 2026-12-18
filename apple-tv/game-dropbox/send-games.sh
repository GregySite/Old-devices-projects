#!/bin/bash
# Automatically sends the SNES games dropped in ~/Apple TV Games to the Apple TV.
# Started by launchd (net.dashboard.apple-tv-games) whenever the folder changes, and every 30 seconds.
# .zip files are unpacked (only the .sfc/.smc files they contain).
# Sent files are moved to the "Sent" subfolder.
# Categories: a game dropped in a subfolder (e.g. "Apple TV Games/Mario/")
# shows up as "Mario · Game name" in ATVSNES (titles.plist file, list sorted by name).
# Dropped at the top level: "Misc · Game name". The master list is kept on the Mac.

SUPPORT="$HOME/Library/Application Support/apple-tv-games"
INBOX="$HOME/Apple TV Games"
SENT="$INBOX/Sent"
# Installation-specific settings, to put in a "settings" file next to the script:
#   ATV_IPS="192.168.1.50"                 known addresses of the Apple TV (optional)
#   ATV_FINGERPRINT="SHA256:..."           fingerprint of its SSH key (ssh-keyscan -t rsa IP | ssh-keygen -lf -)
ATV_IPS=""
ATV_FINGERPRINT=""
[ -f "$SUPPORT/settings" ] && . "$SUPPORT/settings"
ATV_CACHE="$SUPPORT/last-address"
ATV=""
DEST=/var/mobile/Media/ATVSNES/roms
LOG="$HOME/Library/Logs/apple-tv-games.log"
SSHOPT=(-i "$HOME/.ssh/atv_key" -o BatchMode=yes -o ConnectTimeout=8
        -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa)
LOCK="/tmp/apple-tv-games.lock"
TITLES="$SUPPORT/titles.plist"

mkdir -p "$INBOX" "$SENT"
mkdir "$LOCK" 2>/dev/null || exit 0             # only one run at a time
trap 'rmdir "$LOCK"' EXIT
sleep 2                                         # let the Finder finish the copy in progress

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
notify() { osascript -e "display notification \"$1\" with title \"Apple TV Games\"" >/dev/null 2>&1; }

shopt -s nullglob nocaseglob

# 1. Unpack dropped .zip files
for z in "$INBOX"/*.zip; do
    if unzip -o -j -qq "$z" '*.sfc' '*.smc' '*.SFC' '*.SMC' -d "$INBOX" 2>/dev/null; then
        log "unpacked: $(basename "$z")"
    else
        log "no .sfc/.smc game in: $(basename "$z")"
    fi
    mv -f "$z" "$SENT/"
done

games=("$INBOX"/*.sfc "$INBOX"/*.smc)
for sd in "$INBOX"/*/; do
    [ "$(basename "$sd")" = "Sent" ] && continue
    games+=("$sd"*.sfc "$sd"*.smc)
done
[ ${#games[@]} -eq 0 ] && exit 0

# 2. Is the Apple TV reachable?
try_host() { ssh "${SSHOPT[@]}" "root@$1" true 2>/dev/null; }
for ip in $(cat "$ATV_CACHE" 2>/dev/null) $ATV_IPS; do
    if try_host "$ip"; then ATV="root@$ip"; break; fi
done
# Unknown address: look on the local network for a device with the Apple TV's key
if [ -z "$ATV" ] && [ -n "$ATV_FINGERPRINT" ]; then
    for ifc in en0 en1; do
        me=$(ipconfig getifaddr $ifc 2>/dev/null) || continue
        base=${me%.*}
        for n in $(seq 1 254); do
            ( nc -z -G 1 "$base.$n" 7000 >/dev/null 2>&1 && nc -z -G 1 "$base.$n" 22 >/dev/null 2>&1 && echo "$base.$n" ) &
        done > /tmp/apple-tv-games-scan.txt
        wait
        for ip in $(cat /tmp/apple-tv-games-scan.txt); do
            if ssh-keyscan -t rsa "$ip" 2>/dev/null | ssh-keygen -lf - 2>/dev/null | grep -q "$ATV_FINGERPRINT"; then
                ssh-keyscan -t rsa "$ip" 2>/dev/null >> "$HOME/.ssh/known_hosts"
                try_host "$ip" && { ATV="root@$ip"; break 2; }
            fi
        done
    done
fi
[ -n "$ATV" ] && echo "${ATV#root@}" > "$ATV_CACHE"
if [ -z "$ATV" ]; then
    log "Apple TV unreachable, ${#games[@]} game(s) waiting"
    exit 0
fi

# 3. Send each game
ok=0; failed=0
for g in "${games[@]}"; do
    name="$(basename "$g")"
    parent="$(dirname "$g")"
    cat="Misc"; [ "$parent" != "$INBOX" ] && cat="$(basename "$parent")"
    if scp -q "${SSHOPT[@]}" "$g" "$ATV:$DEST/" 2>>"$LOG"; then
        mv -f "$g" "$SENT/"
        /usr/bin/python3 -I -c 'import plistlib,sys,os,re
p,name,cat=sys.argv[1:4]
d=plistlib.load(open(p,"rb")) if os.path.exists(p) else {}
d[name]=cat+" · "+re.sub(r"\.(sfc|smc)$","",name,flags=re.I)
plistlib.dump(d,open(p,"wb"))' "$TITLES" "$name" "$cat" 2>>"$LOG"
        log "sent: $cat / $name"
        ok=$((ok+1))
    else
        log "failed: $(basename "$g")"
        failed=$((failed+1))
    fi
done
ssh "${SSHOPT[@]}" "$ATV" "chown mobile:mobile $DEST/* 2>/dev/null; chmod 644 $DEST/* 2>/dev/null" 2>/dev/null
if [ $ok -gt 0 ] && [ -f "$TITLES" ]; then
    ssh "${SSHOPT[@]}" "$ATV" "cat > /var/mobile/Media/ATVSNES/titles.plist && chown mobile:mobile /var/mobile/Media/ATVSNES/titles.plist" < "$TITLES" 2>>"$LOG"
fi

if [ $ok -gt 0 ]; then
    notify "$ok game(s) sent. Reopen SNES on the Apple TV."
fi
[ $failed -gt 0 ] && notify "$failed game(s) could not be sent (see the log)."
exit 0
