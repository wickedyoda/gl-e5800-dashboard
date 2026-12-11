#!/bin/sh
# Sandbox test for install-router.sh -- runs on a laptop or in CI, never on a
# router. Exercises the real script end to end against a local HTTP "feed" and
# a stub opkg, so the parts that are easy to get wrong (version resolution,
# checksum verification, dependency install, ipk install, uninstall, feed
# idempotency) are proven rather than assumed.
#
#   tests/sandbox-install.sh
#
# Requires: sh, tar, gzip, sha256sum, python3 (only for `http.server`), wget.

set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
PORT=${PORT:-8731}
FEED="http://127.0.0.1:$PORT"
# Read the version under test rather than hardcoding it: this test must not
# need editing every time the build number steps up.
VERSION=$(awk -F': ' '/^Version:/ {print $2}' "$HERE/packages/control/control")

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$*"; }

# check <message> <command...> -- no eval, so quoting stays honest.
check() {
    _msg=$1
    shift
    if "$@" >/dev/null 2>&1; then ok "$_msg"; else bad "$_msg"; fi
}

OUT="$TMP/out.txt"
server_pid=""
bad_pid=""
# shellcheck disable=SC2317,SC2329  # only ever called via trap
cleanup() {
    [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null
    [ -n "$bad_pid" ] && kill "$bad_pid" 2>/dev/null
    rm -rf "$TMP"
    return 0
}
trap cleanup EXIT INT TERM

echo "building the package"
mkdir -p "$TMP/feed"
(cd "$HERE/packages" && ./build.sh "$TMP/feed") >/dev/null
python3 "$HERE/packages/make-index.py" "$TMP/feed" >/dev/null

echo "starting a local feed on $FEED"
(cd "$TMP/feed" && python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
server_pid=$!
# Wait for the port rather than sleeping a guessed amount.
i=0
while [ "$i" -lt 50 ]; do
    if wget -q -T 1 -O /dev/null "$FEED/VERSION" 2>/dev/null; then break; fi
    i=$((i + 1))
    sleep 0.1
done
wget -q -O /dev/null "$FEED/VERSION" || { echo "feed did not come up" >&2; exit 1; }

# --------------------------------------------------------------- stub opkg
FAKE="$TMP/root"
mkdir -p "$TMP/bin" "$FAKE/etc/init.d" "$FAKE/root/dashboard" "$FAKE/var/lib/opkg"
OPKG_LOG="$TMP/opkg.log"
: > "$OPKG_LOG"

cat > "$TMP/bin/opkg" <<'STUB'
#!/bin/sh
# Stub opkg: records calls, "installs" .ipk payloads into $FAKE_ROOT, and
# reports an installed list. Enough surface for install-router.sh; no network.
echo "opkg $*" >> "$OPKG_LOG"
FAKE_ROOT=${FAKE_ROOT:?}
DB="$FAKE_ROOT/var/lib/opkg/status"

case "$1" in
    update|upgrade)
        exit 0 ;;
    list-installed)
        if [ $# -ge 2 ]; then
            awk -v p="$2" '/^Package:/{cur=$2} /^Version:/{if (cur==p) print cur" - "$2}' "$DB" 2>/dev/null
        else
            awk '/^Package:/ {p=$2} /^Version:/ {print p" - "$2}' "$DB" 2>/dev/null
        fi
        exit 0 ;;
    install)
        shift
        force=0
        for arg in "$@"; do
            [ "$arg" = "--force-reinstall" ] && force=1
        done
        for arg in "$@"; do
            case "$arg" in
                --nodeps|--force-*) continue ;;
                *.ipk)
                    work="$FAKE_ROOT/.tmp.$$"
                    rm -rf "$work"
                    mkdir -p "$work"
                    tar -xzf "$arg" -C "$work"
                    tar -xzf "$work/data.tar.gz" -C "$FAKE_ROOT"
                    tar -xzf "$work/control.tar.gz" -O ./control > "$work/control.file"
                    name=$(sed -n 's/^Package: //p' "$work/control.file")
                    ver=$(sed -n 's/^Version: //p' "$work/control.file")
                    # Real opkg refuses to install a version that is already
                    # there; the installer is expected to retry with
                    # --force-reinstall instead of failing the run.
                    if [ "$force" -eq 0 ] && grep -qx "Version: $ver" "$DB" 2>/dev/null \
                       && grep -qx "Package: $name" "$DB" 2>/dev/null; then
                        echo "Package $name ($ver) is already installed" >&2
                        rm -rf "$work"
                        exit 1
                    fi
                    printf 'Package: %s\nVersion: %s\n' "$name" "$ver" >> "$DB"
                    rm -rf "$work" ;;
            esac
        done
        exit 0 ;;
    remove)
        rm -rf "$FAKE_ROOT/root/dashboard"
        : > "$DB"
        exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/opkg"

# The installer refuses to run as non-root, correctly. CI runners are not root,
# so present a stub `id` that reports uid 0: the check under test is the one
# after it, and nothing here actually needs privileges.
cat > "$TMP/bin/id" <<'STUB'
#!/bin/sh
case "$1" in
    -u) echo 0 ;;
    *)  echo "uid=0(root) gid=0(root)" ;;
esac
STUB
chmod +x "$TMP/bin/id"

# Deterministic "Pillow is missing": the installer probes with
# `python3 -c 'import PIL'`, and a CI runner may or may not have Pillow. This
# stub fails only that probe, so the --nodeps path is exercised every run;
# everything else delegates to the real interpreter (absolute path, so the
# stub cannot exec itself).
REAL_PYTHON=$(command -v python3)
cat > "$TMP/bin/python3" <<PYSTUB
#!/bin/sh
case "\$*" in
    *PIL*) exit 1 ;;
esac
exec "$REAL_PYTHON" "\$@"
PYSTUB
chmod +x "$TMP/bin/python3"

run_installer() {
    PATH="$TMP/bin:$PATH" \
    FAKE_ROOT="$FAKE" OPKG_LOG="$OPKG_LOG" \
    TMPDIR="$TMP" \
    DASH_HOME="$FAKE/root/dashboard" \
    INITD_DIR="$FAKE/etc/init.d" \
    OPKG_CONF="$FAKE/etc/opkg/customfeeds.conf" \
    FEED_BASE="${FEED_OVERRIDE:-$FEED}" \
    REPO="test/test" \
    sh "$HERE/install-router.sh" --force "$@"
}

echo
echo "1. dry run changes nothing"
run_installer --dry-run > "$OUT" 2>&1 || true
check "stub opkg was not called" test ! -s "$OPKG_LOG"
check "dry run prints the install it would do" grep -q "would run: opkg install" "$OUT"
check "dry run names the feed package URL" grep -q "$FEED/gl-e5800-dashboard_${VERSION}_all.ipk" "$OUT"
check "and the release URL as the fallback" grep -q "github.com/test/test/releases/download/v${VERSION}/" "$OUT"
check "no files written" test ! -f "$FAKE/root/dashboard/dashboard.py"

echo
echo "2. real install"
if run_installer > "$OUT" 2>&1; then
    ok "installer exited zero"
else
    bad "installer exited non-zero"
    sed 's/^/    /' "$OUT"
fi
check "latest version resolved from the feed" grep -q "Version:  $VERSION" "$OUT"
check "opkg update ran" grep -q "opkg update" "$OPKG_LOG"
check "dependencies installed" grep -q "opkg install python3" "$OPKG_LOG"
check "package installed from the downloaded .ipk" grep -q "opkg install .*\.ipk" "$OPKG_LOG"
check "Pillow installed with --nodeps" grep -q -- "--nodeps python3-pillow" "$OPKG_LOG"
check "installer reports Pillow installed" grep -q "Pillow:   installed" "$OUT"
check "payload extracted" test -f "$FAKE/root/dashboard/dashboard.py"
check "Pillow notice shipped in the payload" test -f "$FAKE/root/dashboard/no_pillow.rgb565"
check "toggle.sh is executable" test -x "$FAKE/root/dashboard/toggle.sh"
check "doctor.sh is executable" test -x "$FAKE/root/dashboard/doctor.sh"
check "download checksum verified" grep -q "Checksum: verified" "$OUT"
check "next steps printed" grep -q "The stock GL.iNet screen is still in place" "$OUT"

echo
echo "3. version pinning"
run_installer --version "$VERSION" --dry-run > "$OUT" 2>&1 || true
check "--version is honoured" grep -q "$VERSION (pinned)" "$OUT"

echo
echo "4. checksum mismatch is fatal"
cp -R "$TMP/feed" "$TMP/badfeed"
printf 'junk' >> "$TMP/badfeed/gl-e5800-dashboard_${VERSION}_all.ipk"
(cd "$TMP/badfeed" && python3 -m http.server "$((PORT + 1))" --bind 127.0.0.1 >/dev/null 2>&1) &
bad_pid=$!
sleep 1
rc=0
FEED_OVERRIDE="http://127.0.0.1:$((PORT + 1))" run_installer > "$OUT" 2>&1 || rc=$?
check "installer refuses a corrupt download (exit $rc)" test "$rc" -ne 0
check "and says why" grep -q "checksum mismatch" "$OUT"

echo
echo "5. feed registration is idempotent"
run_installer --feed > /dev/null 2>&1
run_installer --feed > /dev/null 2>&1
n=$(grep -c "src/gz" "$FAKE/etc/opkg/customfeeds.conf" 2>/dev/null || echo 0)
check "feed line added once, not twice (found $n)" test "$n" -eq 1

echo
echo "6. re-running on an installed version is a repair, not an error"
rc=0
run_installer > "$OUT" 2>&1 || rc=$?
check "installer exits zero on the second run" test "$rc" -eq 0
check "it retried with --force-reinstall" grep -q -- "opkg install --force-reinstall" "$OPKG_LOG"
check "and said so" grep -q "reinstalled over the existing copy" "$OUT"

echo
echo "7. uninstall"
run_installer --uninstall > "$OUT" 2>&1 || true
check "opkg remove called" grep -q "opkg remove gl-e5800-dashboard" "$OPKG_LOG"
check "files removed" test ! -d "$FAKE/root/dashboard"

echo
if [ "$fail" -eq 0 ]; then
    echo "all $pass checks passed"
    exit 0
fi
echo "$pass passed, $fail failed"
exit 1
