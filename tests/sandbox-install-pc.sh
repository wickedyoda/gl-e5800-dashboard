#!/bin/sh
# Sandbox test for install.sh (the laptop-side entry point).
#
# Proves the parts that are easy to break and impossible to eyeball: the
# package is built, copied with the right flags, and the router-side installer
# is fed over stdin with the right arguments. Real ssh/scp are replaced by
# stubs, because the point of this test is argument plumbing, not OpenSSH.
#
#   tests/sandbox-install-pc.sh

set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
FAKE="$TMP/root"
mkdir -p "$TMP/bin" "$FAKE/root/dashboard" "$FAKE/etc/init.d" "$FAKE/var/lib/opkg" \
         "$FAKE/etc/opkg" "$TMP/remote-tmp"
REMOTE_TMP="$TMP/remote-tmp"
export REMOTE_TMP

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$*"; }
check() { _m=$1; shift; if "$@" >/dev/null 2>&1; then ok "$_m"; else bad "$_m"; fi; }

OUT="$TMP/out.txt"
OPKG_LOG="$TMP/opkg.log"
SSH_LOG="$TMP/ssh.log"
SCP_LOG="$TMP/scp.log"
: > "$OPKG_LOG"; : > "$SSH_LOG"; : > "$SCP_LOG"

# shellcheck disable=SC2317,SC2329  # only ever called via trap
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM

# ------------------------------------------------------------- stubs
cat > "$TMP/bin/ssh" <<'STUB'
#!/bin/sh
echo "ssh $*" >> "$SSH_LOG"
for last in "$@"; do :; done
case "$last" in
    true|"rm -f "*) exit 0 ;;
    "sh -s -- "*)
        # feed the piped installer to a local shell, exactly as ssh would on
        # the router, with the sandbox's paths in place of the real ones
        args=$(printf '%s' "$last" | sed 's/^sh -s -- //' | sed "s|/tmp/|$REMOTE_TMP/|g")
        exec sh -s -- $args ;;
esac
exit 0
STUB

cat > "$TMP/bin/scp" <<'STUB'
#!/bin/sh
echo "scp $*" >> "$SCP_LOG"
# last two args: source, user@host:/path
for a in "$@"; do dest=$a; done
src=""
for a in "$@"; do
    case "$a" in
        *:*) : ;;
        *) [ -f "$a" ] && src=$a ;;
    esac
done
[ -n "$src" ] || exit 1
# "router:/tmp/x" -> "$REMOTE_TMP/x", so the handed-over path resolves
dest_path=$(printf '%s' "$dest" | sed 's/^[^:]*://' | sed "s|^/tmp/|$REMOTE_TMP/|")
mkdir -p "$(dirname "$dest_path")"
cp "$src" "$dest_path"
STUB
chmod +x "$TMP/bin/ssh" "$TMP/bin/scp"

# opkg stub, as in sandbox-install.sh
cat > "$TMP/bin/opkg" <<'STUB'
#!/bin/sh
echo "opkg $*" >> "$OPKG_LOG"
DB="$FAKE_ROOT/var/lib/opkg/status"
case "$1" in
    update|upgrade) exit 0 ;;
    list-installed)
        if [ $# -ge 2 ]; then
            awk -v p="$2" '/^Package:/{cur=$2} /^Version:/{if (cur==p) print cur" - "$2}' "$DB" 2>/dev/null
        else
            awk '/^Package:/ {p=$2} /^Version:/ {print p" - "$2}' "$DB" 2>/dev/null
        fi
        exit 0 ;;
    install)
        shift
        for arg in "$@"; do
            case "$arg" in
                --nodeps|--force-*) continue ;;
                *.ipk)
                    w="$FAKE_ROOT/.t.$$"
                    rm -rf "$w"; mkdir -p "$w"
                    tar -xzf "$arg" -C "$w"
                    tar -xzf "$w/data.tar.gz" -C "$FAKE_ROOT"
                    tar -xzf "$w/control.tar.gz" -O ./control > "$w/c"
                    printf 'Package: %s\nVersion: %s\n' \
                        "$(sed -n 's/^Package: //p' "$w/c")" \
                        "$(sed -n 's/^Version: //p' "$w/c")" >> "$DB"
                    rm -rf "$w" ;;
            esac
        done
        exit 0 ;;
    remove) rm -rf "$FAKE_ROOT/root/dashboard"; : > "$DB"; exit 0 ;;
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

# The installer probes Pillow with python3; make that consistently missing.
REAL_PYTHON=$(command -v python3)
printf '#!/bin/sh\ncase "\\$*" in *PIL*) exit 1;; esac\nexec %s "\\$@"\n' "$REAL_PYTHON" > "$TMP/bin/python3"
chmod +x "$TMP/bin/python3"

run_pc() {
    PATH="$TMP/bin:$PATH" \
    SSH_LOG="$SSH_LOG" SCP_LOG="$SCP_LOG" REMOTE_TMP="$REMOTE_TMP" \
    OPKG_LOG="$OPKG_LOG" FAKE_ROOT="$FAKE" \
    DASH_HOME="$FAKE/root/dashboard" INITD_DIR="$FAKE/etc/init.d" \
    OPKG_CONF="$FAKE/etc/opkg/customfeeds.conf" \
    REPO="test/test" FEED_BASE="http://127.0.0.1:1" \
    sh "$HERE/install.sh" --host router.test --force "$@"
}

echo "1. --help works without touching anything"
run_pc --help > "$OUT" 2>&1 || true
check "prints usage" grep -q "Usage: ./install.sh" "$OUT"
check "no ssh attempted" test ! -s "$SSH_LOG"

echo
echo "2. install with a prebuilt package"
mkdir -p "$TMP/dist"
(cd "$HERE/packages" && ./build.sh "$TMP/dist") > /dev/null
run_pc --ipk "$TMP/dist/gl-e5800-dashboard_3.3.0_all.ipk" > "$OUT" 2>&1 || {
    bad "install.sh exited non-zero"; sed 's/^/    /' "$OUT"; }
check "connected over ssh" grep -q "ssh .*router.test" "$SSH_LOG"
check "copied the package to /tmp" grep -q "gl-e5800-dashboard_3.3.0_all.ipk" "$SCP_LOG"
check "used -O for dropbear compatibility" grep -q -- "-O" "$SCP_LOG"
check "handed the installer over stdin with --ipk" grep -q "sh -s -- --ipk /tmp/gl-e5800-dashboard_3.3.0_all.ipk" "$SSH_LOG"
check "installer actually ran remotely" grep -q "opkg install .*\.ipk" "$OPKG_LOG"
check "payload landed" test -f "$FAKE/root/dashboard/dashboard.py"
check "uploaded package cleaned up" grep -q "rm -f /tmp/gl-e5800-dashboard_3.3.0_all.ipk" "$SSH_LOG"

echo
echo "3. --uninstall needs no upload"
: > "$SCP_LOG"
run_pc --uninstall > "$OUT" 2>&1 || true
check "no scp for uninstall" test ! -s "$SCP_LOG"
check "removal script ran" grep -q "opkg remove gl-e5800-dashboard" "$OPKG_LOG"

echo
echo "4. --dry-run is passed through to the device script"
: > "$OPKG_LOG"
run_pc --ipk "$TMP/dist/gl-e5800-dashboard_3.3.0_all.ipk" --dry-run > "$OUT" 2>&1 || true
check "dry run did not install" test ! -s "$OPKG_LOG"
check "dry run reported the plan" grep -q "would run: opkg install" "$OUT"

echo
echo "5. unreachable host fails with a message, not a stack of nothing"
cat > "$TMP/bin/ssh" <<'STUB'
#!/bin/sh
exit 255
STUB
chmod +x "$TMP/bin/ssh"
rc=0
run_pc --ipk "$TMP/dist/gl-e5800-dashboard_3.3.0_all.ipk" > "$OUT" 2>&1 || rc=$?
check "exits non-zero (exit $rc)" test "$rc" -ne 0
check "says the SSH connection failed" grep -q "cannot SSH to" "$OUT"

echo
if [ "$fail" -eq 0 ]; then
    echo "all $pass checks passed"
    exit 0
fi
echo "$pass passed, $fail failed"
exit 1
