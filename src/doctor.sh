#!/bin/sh
# doctor.sh -- check this device for everything the dashboard needs.
#
# Prints one line per check and, for anything broken, the exact command that
# fixes it. Exit status is the number of real problems (0 = healthy), so it
# can be used from cron or a LuCI button as well as by hand.
#
# Why this exists: the failure modes here are silent. A missing Pillow, a
# missing zoneinfo region, or a power-key device that moved shows up as "the
# screen went back to stock" with nothing on the display to explain it. This
# turns that into a list of missing packages and paths.
#
# Usage: doctor.sh [--online]
#   --online   also compare the installed version with the release feed

set -u

DASH_HOME="${DASH_HOME:-/root/dashboard}"
INITD_DIR="${INITD_DIR:-/etc/init.d}"
REPO="${REPO:-wickedyoda/gl-e5800-dashboard}"
FEED_BASE="${FEED_BASE:-https://raw.githubusercontent.com/$REPO/feed}"

problems=0
warnings=0
checked=0
hints=""

ONLINE=0
[ "${1:-}" = "--online" ] && ONLINE=1

pass() {
    checked=$((checked + 1))
    printf '  ok    %s\n' "$*"
}

warn() {
    checked=$((checked + 1))
    warnings=$((warnings + 1))
    printf '  WARN  %s\n' "$*"
}

fail() {
    _what=$1
    _fix=$2
    checked=$((checked + 1))
    problems=$((problems + 1))
    printf '  FAIL  %s\n' "$_what"
    [ -n "$_fix" ] && hints="${hints}  - $_what
    fix: $_fix
"
}

have() { command -v "$1" >/dev/null 2>&1; }

echo "gl-e5800-dashboard doctor"
echo "========================="

# --------------------------------------------------------------- the device
echo
echo "Device"

if [ -r /tmp/sysinfo/model ]; then
    _model=$(tr -d '\n' < /tmp/sysinfo/model)
    case "$_model" in
        *E5800*) pass "model: $_model" ;;
        *)       warn "model: $_model (this build targets the GL-E5800; display paths may differ)" ;;
    esac
else
    warn "model: /tmp/sysinfo/model not readable"
fi

if [ -r /etc/glversion ]; then
    pass "GL firmware: $(tr -d '\n' < /etc/glversion)"
else
    warn "GL firmware version not found at /etc/glversion"
fi

# ------------------------------------------------------------ Python runtime
echo
echo "Python"

if have python3; then
    pass "python3: $(python3 -V 2>&1 | tr -d '\n')"
else
    fail "python3 is not installed" "opkg update && opkg install python3"
fi

if python3 -c 'import numpy' >/dev/null 2>&1; then
    pass "numpy: present"
else
    fail "numpy is missing (the dashboard imports it at startup)" "opkg install python3-numpy"
fi

# Pillow is the one that bites: it is deliberately absent from the package's
# Depends because python3-pillow ships a libfreetype that gl-sdk4-screen-large
# already owns, so opkg refuses the file conflict unless --nodeps is used.
if _pil=$(python3 -c 'import PIL; print(PIL.__version__)' 2>/dev/null); then
    pass "Pillow: $_pil"
    if ! opkg list-installed 2>/dev/null | grep -q '^gl-sdk4-screen-large '; then
        warn "gl-sdk4-screen-large is not installed; the stock screen it provides is the fallback UI"
    fi
else
    fail "Pillow is missing -- every screen is drawn with it" "opkg install --nodeps python3-pillow"
fi

# The clock's city picker spans all five tzdata regions, and this firmware
# ships them as separate packages, so a partial install crash-loops the
# dashboard the first time someone picks an out-of-region city.
if have python3; then
    _tz=""
    for _zone in Europe/London Asia/Shanghai America/Toronto Australia/Sydney Pacific/Auckland; do
        python3 -c "from zoneinfo import ZoneInfo; ZoneInfo('$_zone')" 2>/dev/null || _tz="$_tz $_zone"
    done
    if [ -z "$_tz" ]; then
        pass "zoneinfo: all 5 regions present"
    else
        fail "zoneinfo regions missing:$(printf '%s' "$_tz" | sed 's/ $//')" \
             "opkg install zoneinfo-europe zoneinfo-asia zoneinfo-america zoneinfo-australia-nz zoneinfo-pacific"
    fi
fi

# --------------------------------------------------------------- the display
echo
echo "Display"

if [ -c /dev/fb0 ] && [ -r /dev/fb0 ] && [ -w /dev/fb0 ]; then
    if [ -r /sys/class/graphics/fb0/virtual_size ]; then
        pass "framebuffer: /dev/fb0 ($(tr -d '\n' < /sys/class/graphics/fb0/virtual_size) px)"
    else
        pass "framebuffer: /dev/fb0"
    fi
else
    fail "/dev/fb0 is missing or not readable/writable" "the dashboard drives the panel directly; check the kernel driver for this model"
fi

if [ -w /sys/class/backlight/soc:backlight/brightness ]; then
    pass "backlight: soc:backlight"
else
    fail "backlight control not writable at /sys/class/backlight/soc:backlight/brightness" \
         "sleep/wake and the screen's own dimming will not work; check the panel driver"
fi

if [ -c /dev/input/event0 ]; then
    pass "touchscreen: /dev/input/event0"
else
    fail "/dev/input/event0 (touchscreen) is missing" "input events will not arrive; check the touch driver"
fi

if [ -c /dev/input/event1 ]; then
    pass "power key: /dev/input/event1"
else
    fail "/dev/input/event1 (power key) is missing" "tap-to-sleep and hold-to-switch will not work"
fi

if [ -d /etc/gl_screen/language/ttf ]; then
    pass "fonts: /etc/gl_screen/language/ttf"
else
    warn "font directory /etc/gl_screen/language/ttf is missing; CJK text will not render"
fi

# ---------------------------------------------------------------- the install
echo
echo "Install"

if [ -f "$DASH_HOME/dashboard.py" ]; then
    _v=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$DASH_HOME/dashboard.py" 2>/dev/null | head -1)
    pass "files: $DASH_HOME"
    [ -n "$_v" ] && pass "dashboard version: $_v"
else
    fail "$DASH_HOME/dashboard.py is missing" "reinstall: wget -qO- https://raw.githubusercontent.com/$REPO/main/install-router.sh | sh"
fi

if opkg list-installed 2>/dev/null | grep -q '^gl-e5800-dashboard '; then
    _pkgv=$(opkg list-installed gl-e5800-dashboard 2>/dev/null | awk '{print $3}')
    pass "opkg: gl-e5800-dashboard $_pkgv"
else
    warn "not installed via opkg (manual install, or removed while files remain)"
fi

if [ -x "$DASH_HOME/toggle.sh" ] && [ -x "$DASH_HOME/run.sh" ]; then
    pass "switch scripts: executable"
else
    fail "toggle.sh or run.sh is not executable" "chmod +x $DASH_HOME/*.sh $DASH_HOME/*.py"
fi

# ------------------------------------------------------------------ services
echo
echo "Services"

for svc in homebutton citydash gl_screen; do
    if [ -x "$INITD_DIR/$svc" ]; then
        _state=""
        "$INITD_DIR/$svc" enabled 2>/dev/null && _state="enabled" || _state="disabled"
        if "$INITD_DIR/$svc" running 2>/dev/null; then
            _state="$_state, running"
        else
            _state="$_state, stopped"
        fi
        pass "$svc: $_state"
    else
        if [ "$svc" = "gl_screen" ]; then
            fail "gl_screen init script missing" "the stock UI is the fallback; without it the screen has nothing to fall back to"
        else
            fail "$svc init script missing" "reinstall the package"
        fi
    fi
done

# The stock UI and this dashboard must not both be enabled: they fight over
# the framebuffer and the winner is whichever started last.
if [ -x "$INITD_DIR/citydash" ] && [ -x "$INITD_DIR/gl_screen" ]; then
    _c=0; _g=0
    "$INITD_DIR/citydash" enabled 2>/dev/null && _c=1
    "$INITD_DIR/gl_screen" enabled 2>/dev/null && _g=1
    if [ "$_c" -eq 1 ] && [ "$_g" -eq 1 ]; then
        fail "both citydash and gl_screen are enabled at boot" "run $DASH_HOME/toggle.sh on (or off) to make the choice consistent"
    fi
fi

# -------------------------------------------------------------------- storage
echo
echo "Storage"

_kb=$(df -k / 2>/dev/null | awk 'NR==2 {print $4}')
if [ -n "$_kb" ] && [ "$_kb" -lt 2048 ]; then
    warn "only ${_kb}KB free on / -- previews and caches write there"
else
    pass "disk: ${_kb:-unknown}KB free on /"
fi

# --------------------------------------------------------------- feed version
if [ "$ONLINE" -eq 1 ]; then
    echo
    echo "Updates"
    _latest=$(wget -q -T 15 -O - "$FEED_BASE/VERSION" 2>/dev/null | tr -d ' \t\r\n')
    _installed=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$DASH_HOME/dashboard.py" 2>/dev/null | head -1)
    if [ -z "$_latest" ]; then
        warn "could not reach $FEED_BASE/VERSION (offline?)"
    elif [ "$_latest" = "$_installed" ]; then
        pass "up to date ($_latest)"
    else
        warn "installed $_installed, latest $_latest -- upgrade with: wget -qO- https://raw.githubusercontent.com/$REPO/main/install-router.sh | sh"
    fi
fi

# -------------------------------------------------------------------- summary
echo
if [ "$problems" -eq 0 ] && [ "$warnings" -eq 0 ]; then
    echo "$checked checks, no problems."
    exit 0
fi

echo "$checked checks: $problems problem(s), $warnings warning(s)."
if [ -n "$hints" ]; then
    printf '\nWhat to do:\n%s' "$hints"
fi
[ "$problems" -eq 0 ] && exit 0
exit 1
