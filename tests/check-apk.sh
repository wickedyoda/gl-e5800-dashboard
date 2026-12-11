#!/bin/sh
# Validates a built .apk the only way that means anything: install it into a
# real OpenWrt 25.12 userland with the real apk, resolving real dependencies
# from the official feeds, and then look at what landed.
#
#   tests/check-apk.sh [path/to/package.apk]
#
# `apk verify` alone proves the file is well formed. It does not prove the
# metadata names dependencies that exist, that arch "noarch" is accepted, that
# the install scripts run, or that the payload lands where the dashboard
# expects. All of those have been wrong in drafts of this package.
#
# Requires: docker, curl, and network access (the rootfs and the OpenWrt feeds
# are fetched once). The image is cached under the name in OWRT_IMAGE, so a
# second run is fast.
set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd)
APK=${1:-$(find "$HERE/dist" -maxdepth 1 -name '*.apk' | head -1)}
[ -n "$APK" ] || { echo "no .apk found; build one first" >&2; exit 1; }
[ -f "$APK" ] || { echo "no such file: $APK" >&2; exit 1; }
APK_DIR=$(cd "$(dirname "$APK")" && pwd)
APK_FILE=$(basename "$APK")

OWRT_IMAGE=${OWRT_IMAGE:-openwrt:25.12}
OWRT_ROOTFS=${OWRT_ROOTFS:-https://downloads.openwrt.org/releases/25.12.0/targets/x86/64/openwrt-25.12.0-x86-64-rootfs.tar.gz}

if ! docker image inspect "$OWRT_IMAGE" >/dev/null 2>&1; then
    echo "importing $OWRT_IMAGE from the OpenWrt 25.12 rootfs"
    CACHE=$(mktemp -d)
    curl -sSfL -o "$CACHE/rootfs.tar.gz" "$OWRT_ROOTFS"
    docker import -c 'CMD ["/bin/sh"]' "$CACHE/rootfs.tar.gz" "$OWRT_IMAGE" >/dev/null
    rm -rf "$CACHE"
fi

echo "installing $APK_FILE into $OWRT_IMAGE"
# /var/lock is a tmpfs on a device and absent in a bare container; without it
# procd's init scripts abort and a good package looks broken.
docker run --rm -v "$APK_DIR:/w:ro" "$OWRT_IMAGE" sh -c '
set -e
mkdir -p /var/lock
apk update >/dev/null 2>&1
apk add --allow-untrusted "/w/'"$APK_FILE"'" > /tmp/install.log 2>&1 || {
    echo "INSTALL FAILED"; cat /tmp/install.log; exit 1; }
grep -q "ERROR" /tmp/install.log && { echo "INSTALL REPORTED ERRORS"; cat /tmp/install.log; exit 1; }

fail=0
say_ok()  { printf "  ok   %s\n" "$1"; }
say_bad() { printf "  FAIL %s\n" "$1"; fail=$((fail + 1)); }

apk info -a gl-e5800-dashboard > /tmp/info.txt 2>&1
if apk list -v gl-e5800-dashboard | grep -q "noarch"; then
    say_ok "recorded as noarch"
else
    say_bad "not recorded as noarch (arch-independent packages must be noarch)"
fi

for dep in python3 python3-numpy libtiff6 zoneinfo-europe zoneinfo-asia \
           zoneinfo-america zoneinfo-australia-nz zoneinfo-pacific; do
    if grep -qx "$dep" /tmp/info.txt || apk info -a gl-e5800-dashboard | sed -n "/depends on/,/^$/p" | grep -qx "$dep"; then
        say_ok "depends on $dep"
    else
        say_bad "missing dependency declaration: $dep"
    fi
done

for f in dashboard.py run.sh toggle.sh doctor.sh button_watch.py no_pillow.rgb565; do
    if [ -f "/root/dashboard/$f" ]; then say_ok "payload: /root/dashboard/$f"; else say_bad "payload missing: /root/dashboard/$f"; fi
done
for f in citydash homebutton; do
    if [ -f "/etc/init.d/$f" ]; then say_ok "init script: /etc/init.d/$f"; else say_bad "init script missing: /etc/init.d/$f"; fi
done

if [ -x /root/dashboard/toggle.sh ] && [ -x /root/dashboard/doctor.sh ]; then
    say_ok "scripts are executable"
else
    say_bad "installed scripts lost their executable bit"
fi

# The install script must have run: it prints the on-device help text.
if grep -q "toggle.sh on" /tmp/install.log; then
    say_ok "post-install script ran"
else
    say_bad "post-install script did not run"
fi

# The version the package reports must match the file name.
installed=$(apk list -v gl-e5800-dashboard | head -1 | awk "{print \$1}" | sed "s/^gl-e5800-dashboard-//")
case "'"$APK_FILE"'" in
    *"$installed"*) say_ok "installed version $installed matches the file name" ;;
    *) say_bad "name/version mismatch: file '"$APK_FILE"' vs installed $installed" ;;
esac

echo
if [ "$fail" -eq 0 ]; then echo "apk check passed"; exit 0; fi
echo "$fail check(s) failed"; exit 1
'

rc=$?
if [ "$rc" -eq 0 ]; then
    echo "check-apk: $APK_FILE is installable on OpenWrt 25.12"
else
    echo "check-apk: $APK_FILE FAILED validation" >&2
fi
exit "$rc"
