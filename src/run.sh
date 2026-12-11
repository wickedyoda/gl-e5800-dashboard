#!/bin/sh
# Runs the dashboard, retrying on crash. After repeated crashes, or on a
# clean stop (SIGTERM -> python exits 0), hands the screen back to the
# stock gl_screen UI so the physical display is never left blank/frozen.
#
# Backgrounds the python process and traps TERM/INT so procd's stop signal
# actually reaches the child instead of orphaning it (a plain foreground
# `python3 ...` here would swallow the signal at the shell and leave the
# python process running after `/etc/init.d/citydash stop`).

LOG_TAG="citydash"
child=""

term_handler() {
    [ -n "$child" ] && kill -TERM "$child" 2>/dev/null
    wait "$child" 2>/dev/null
    exit 0
}
trap term_handler TERM INT

# An incomplete Python runtime -- in practice python3-pillow, the one dependency
# opkg cannot resolve for us because of a libfreetype conflict with
# gl-sdk4-screen-large -- used to mean three silent restarts and then a hand-back
# to the stock UI, with the only clue in syslog. Show the reason on the panel
# instead, then stop cleanly: the service stays enabled but idle, the stock UI is
# untouched, and doctor.sh names the missing package.
if ! python3 -c 'import numpy, PIL' 2>/dev/null; then
    logger -t "$LOG_TAG" "python3-numpy/python3-pillow missing; showing notice on panel"
    if [ -f /root/dashboard/no_pillow.rgb565 ] && [ -w /dev/fb0 ]; then
        cat /root/dashboard/no_pillow.rgb565 > /dev/fb0 2>/dev/null || true
    fi
    exit 0
fi

fails=0
# A run that lasted this long counts as healthy: the crash counter is
# about "this build cannot start", not "this build has ever crashed".
# Without the reset, three crashes MONTHS apart still added up and handed
# the screen back to the stock UI permanently.
HEALTHY_SECONDS=300

while true; do
    started=$(date +%s)
    python3 /root/dashboard/dashboard.py &
    child=$!
    wait "$child"
    rc=$?
    if [ "$rc" -eq 0 ]; then
        logger -t "$LOG_TAG" "clean stop requested"
        exit 0
    fi
    ran_for=$(( $(date +%s) - started ))
    if [ "$ran_for" -ge "$HEALTHY_SECONDS" ]; then
        [ "$fails" -gt 0 ] && logger -t "$LOG_TAG" "ran ${ran_for}s before failing, resetting crash count"
        fails=0
    fi
    fails=$((fails + 1))
    logger -t "$LOG_TAG" "dashboard exited rc=$rc (failure $fails)"
    if [ "$fails" -ge 3 ]; then
        logger -t "$LOG_TAG" "too many crashes, falling back to stock gl_screen"
        /etc/init.d/gl_screen start
        exit 1
    fi
    sleep 2
done
