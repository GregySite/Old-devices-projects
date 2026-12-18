#!/bin/bash
# Kiosk mode: at boot, waits for SpringBoard, then opens the "Home" app full screen.
# Then checks every 20 s, according to the state written by the server in cache/kiosk_screen:
#   on    : screen always on; unlocks and relaunches the app if it is no longer in front
#   auto  : normal sleep; relaunches the app only if the iPad is unlocked (never wakes anything)
#   night : night pause; turns the screen off when entering, back on when leaving
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
APP=net.dashboard.kiosk
STATE=/var/root/dashboard/cache/kiosk_screen
LOG=/var/root/dashboard/kiosk-boot.log
cd /tmp
log() { echo "$(date '+%H:%M:%S') $*" >> "$LOG"; }
act() { su mobile -c "activator $*" 2>/dev/null | tail -1; }

for i in $(seq 1 60); do
    ps aux | grep -q "[S]pringBoard.app/SpringBoard" && break
    sleep 5
done
sleep 20
for i in $(seq 1 30); do
    curl -s --max-time 3 -o /dev/null http://127.0.0.1:8080/api/config && break
    sleep 5
done

want() { s=$(cat "$STATE" 2>/dev/null); echo "${s:-on}"; }
launch_unlocked() { act send libactivator.lockscreen.dismiss >/dev/null; sleep 2; open "$APP" >> "$LOG" 2>&1; }

prev=$(want)
log "startup, screen=$prev"
[ "$prev" = night ] || launch_unlocked

while true; do
    sleep 20
    w=$(want)
    cur=$(act current-app)
    mode=$(act current-mode)
    if [ "$w" != "$prev" ]; then log "screen: $prev -> $w"; fi

    case "$w" in
    night)
        # entering the night: turn the screen off if the app is shown
        if [ "$prev" != night ] && [ "$cur" = "$APP" ]; then act send libactivator.system.sleepbutton >/dev/null; log "night: screen off"; fi
        ;;
    on)
        if [ "$prev" = night ] && [ "$mode" = lockscreen ]; then
            act send libactivator.system.sleepbutton >/dev/null; sleep 2; log "morning: screen back on"
        fi
        if [ "$cur" != "$APP" ]; then log "front app = '$cur', relaunching"; launch_unlocked; fi
        ;;
    auto)
        # normal sleep: never unlock, only bring the app back to the front if the iPad is already open
        if [ "$mode" != lockscreen ] && [ "$cur" != "$APP" ]; then log "unlocked without the app, relaunching"; open "$APP" >> "$LOG" 2>&1; fi
        ;;
    esac
    prev=$w
done
