#!/bin/sh
# Sandbox test for the apk side of install-router.sh -- the OpenWrt 25.12+
# path. Runs on a laptop or in CI, never on a router, and needs no docker: a
# stub `apk` stands in for the real manager and records what it was asked to do.
#
# What this proves is control flow: that the installer detects apk, resolves the
# apk artefact name, installs dependencies, forces Pillow, passes
# --allow-untrusted for a local unsigned file, removes via apk del, and writes a
# repositories.d entry. Whether the .apk file itself is valid is a different
# question, answered by tests/check-apk.sh against a real OpenWrt 25.12 userland.
#
#   tests/sandbox-install-apk.sh
#
# Requires: sh, tar, gzip, sha256sum, python3 (http.server), wget.
set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
PORT=${PORT:-8741}
FEED="http://127.0.0.1:$PORT"
VERSION=$(awk -F': ' '/^Version:/ {print $2}' "$HERE/packages/control/control")
CONTROL_VER=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$HERE/src/dashboard.py" | head -1)
FAKE="$TMP/root"
APK_LOG="$TMP/apk.log"
OUT="$TMP/out.txt"
INSTALLED="$TMP/installed.db"

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$*"; }
check() {
    _msg=$1
    shift
    if "$@" >/dev/null 2>&1; then ok "$_msg"; else bad "$_msg"; fi
}

server_pid=""
# shellcheck disable=SC2317,SC2329  # only ever called via trap
cleanup() {
    [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null
    rm -rf "$TMP"
    return 0
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/bin" "$TMP/feed" "$FAKE/root/dashboard" "$FAKE/etc/init.d"

# ---------------------------------------------------------------- stub apk
# Enough of apk to satisfy the installer: update, info -e, list -v, add, del.
# `add` with a local file records a fake installation so the installer's
# post-install assertion (that DASH_HOME/toggle.sh exists) can pass.
cat > "$TMP/bin/apk" <<STUB
#!/bin/sh
echo "apk \$*" >> "$APK_LOG"
cmd=\$1; shift
case "\$cmd" in
    update) exit 0 ;;
    info)
        case "\$1" in
            -e) shift; name=\$1
                [ -f "$INSTALLED" ] && grep -q "^\$name " "$INSTALLED" && exit 0
                exit 1 ;;
            *) exit 0 ;;
        esac ;;
    list)
        # apk list -v <name>
        shift 2>/dev/null || true
        name=\$1
        [ -f "$INSTALLED" ] || exit 1
        line=\$(grep "^\$name " "$INSTALLED" 2>/dev/null) || exit 1
        echo "\$line"
        exit 0 ;;
    add)
        file=""
        force=0
        pillow=0
        for a in "\$@"; do
            case "\$a" in
                --force-overwrite) force=1 ;;
                python3-pillow) pillow=1 ;;
                /*.apk) file=\$a ;;
            esac
        done
        # Firmware that ships its own libfreetype makes this a file conflict
        # unless the caller forces it -- the case the installer must survive.
        if [ "\$pillow" -eq 1 ] && [ "\$force" -eq 0 ]; then
            echo "ERROR: python3-pillow: trying to overwrite libfreetype" >&2
            exit 1
        fi
        if [ -n "\$file" ]; then
            if [ -f "$INSTALLED" ] && [ "\$force" -eq 0 ]; then
                echo "ERROR: already installed" >&2
                exit 1
            fi
            # Pretend the payload landed, exactly where the real package puts it.
            mkdir -p "$FAKE/root/dashboard" 2>/dev/null || true
            mkdir -p "$FAKE/root/dashboard" "\$(dirname "\$file")" 2>/dev/null || true
            : > "$FAKE/root/dashboard/dashboard.py"
            : > "$FAKE/root/dashboard/toggle.sh"
            chmod 755 "$FAKE/root/dashboard/toggle.sh" 2>/dev/null || true
            echo "gl-e5800-dashboard \$(basename "\$file" .apk | sed 's/^gl-e5800-dashboard-//') noarch {gl-e5800-dashboard} (MIT)" >> "$INSTALLED"
        fi
        exit 0 ;;
    del)
        name=\$1
        [ -f "$INSTALLED" ] && grep -v "^\$name " "$INSTALLED" > "$INSTALLED.tmp" 2>/dev/null
        [ -f "$INSTALLED.tmp" ] && mv "$INSTALLED.tmp" "$INSTALLED"
        exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/apk"

# opkg must be absent so detection has exactly one answer.
# id reports root, as in the opkg sandbox: CI runners are not root, and the
# privilege check is not what this test is about.
cat > "$TMP/bin/id" <<'STUB'
#!/bin/sh
case "$1" in
    -u) echo 0 ;;
    *)  echo "uid=0(root) gid=0(root)" ;;
esac
STUB
chmod +x "$TMP/bin/id"

REAL_PYTHON=$(command -v python3)
cat > "$TMP/bin/python3" <<PYSTUB
#!/bin/sh
case "\$*" in
    *PIL*) exit 1 ;;
esac
exec "$REAL_PYTHON" "\$@"
PYSTUB
chmod +x "$TMP/bin/python3"

# ------------------------------------------------------- feed with an .apk
echo "building the .apk"
if ! "$HERE/packages/build-apk.sh" "$TMP/feed" >/dev/null 2>&1; then
    echo "cannot build the .apk (docker required); skipping" >&2
    exit 0
fi
printf '%s\n' "$VERSION" > "$TMP/feed/VERSION"
APK_NAME="gl-e5800-dashboard-$VERSION-r0.apk"
cp "$TMP/feed/$APK_NAME" "$TMP/feed/latest.apk" 2>/dev/null || true

(cd "$TMP/feed" && "$REAL_PYTHON" -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
server_pid=$!
i=0
while [ "$i" -lt 50 ]; do
    wget -q -T 1 -O /dev/null "$FEED/VERSION" 2>/dev/null && break
    i=$((i + 1)); sleep 0.1
done
wget -q -O /dev/null "$FEED/VERSION" || { echo "feed did not come up" >&2; exit 1; }

run_installer() {
    PATH="$TMP/bin:/usr/bin:/bin" \
    FAKE_ROOT="$FAKE" APK_LOG="$APK_LOG" TMPDIR="$TMP" \
    DASH_HOME="$FAKE/root/dashboard" INITD_DIR="$FAKE/etc/init.d" \
    APK_REPO_CONF="$FAKE/etc/apk/repositories.d/gl.list" \
    FEED_BASE="$FEED" REPO="test/test" \
    sh "$HERE/install-router.sh" --force "$@"
}

echo
echo "1. detection and dry run"
run_installer --dry-run > "$OUT" 2>&1 || true
check "manager is reported as apk" grep -q "apk (OpenWrt 25.12+)" "$OUT"
check "the apk artefact name is used" grep -q "gl-e5800-dashboard-$VERSION-r0.apk" "$OUT"
check "the release fallback is offered" grep -q "releases/download/v$VERSION/" "$OUT"
check "nothing was installed" test ! -s "$APK_LOG"

echo
echo "2. real install"
if run_installer > "$OUT" 2>&1; then
    ok "installer exited zero"
else
    bad "installer exited non-zero"
    sed 's/^/    /' "$OUT"
fi
check "apk update ran" grep -q "apk update" "$APK_LOG"
check "dependencies installed via apk add" grep -q "apk add python3" "$APK_LOG"
check "Pillow forced with --force-overwrite" grep -q -- "--force-overwrite python3-pillow" "$APK_LOG"
check "package installed with --allow-untrusted" grep -q -- "--allow-untrusted .*$APK_NAME" "$APK_LOG"
check "installer reports the payload" test -f "$FAKE/root/dashboard/toggle.sh"

echo
echo "3. feed registration"
run_installer --feed > "$OUT" 2>&1 || true
check "repositories.d entry written" grep -q "$FEED/packages.adb" "$FAKE/etc/apk/repositories.d/gl.list"
run_installer --feed > "$OUT" 2>&1 || true
check "entry is idempotent" test "$(grep -c 'packages.adb' "$FAKE/etc/apk/repositories.d/gl.list")" -eq 1
check "apk update ran with --allow-untrusted" grep -q "apk update --allow-untrusted" "$APK_LOG"

echo
echo "4. removal"
run_installer --uninstall > "$OUT" 2>&1 || true
check "apk del called" grep -q "apk del gl-e5800-dashboard" "$APK_LOG"

echo
if [ "$VERSION" != "$CONTROL_VER" ]; then
    bad "control ($VERSION) and dashboard.py ($CONTROL_VER) versions disagree"
else
    ok "control and dashboard.py versions agree ($VERSION)"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "all $pass checks passed"
    exit 0
fi
echo "$pass passed, $fail failed"
exit 1
