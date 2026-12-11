#!/bin/sh
# Builds the gl-e5800-dashboard .ipk directly from ../src and ../init.d --
# no OpenWrt SDK/cross-toolchain needed, since everything shipped is pure
# Python/shell with nothing to compile. Works with macOS's bsdtar or GNU
# tar (Linux, Git Bash on Windows) -- the flags differ, see below.
#
# Usage: ./build.sh [output-dir]     (default: this directory)
#
# Also writes <ipk>.sha256 next to the package, so the installer can verify a
# download. The release workflow uses this same script; nothing here is
# CI-specific.
#
# ipk format note: despite looking similar to a .deb, this is NOT an ar
# archive -- it's a plain gzip-compressed tar containing debian-binary,
# data.tar.gz, and control.tar.gz, in that order. Confirmed by pulling a
# real .ipk from GL.iNet's own opkg feed and inspecting it byte-for-byte;
# building it as an ar archive (the classic ipkg/dpkg convention many
# guides describe) makes real opkg reject it as "Malformed package file".
set -e
# Resolve the output directory against the caller's cwd before changing into the
# script's own directory -- `./packages/build.sh dist` must mean ./dist, not
# packages/dist.
CALLER_PWD=$(pwd)
OUT_DIR="${1:-$CALLER_PWD}"
case "$OUT_DIR" in
    /*) : ;;
    *) OUT_DIR="$CALLER_PWD/$OUT_DIR" ;;
esac
cd "$(dirname "$0")"
mkdir -p "$OUT_DIR"
OUT_DIR=$(cd "$OUT_DIR" && pwd)

PKG_NAME=gl-e5800-dashboard
VERSION=$(awk -F': ' '/^Version:/ {print $2}' control/control)
OUT="$OUT_DIR/${PKG_NAME}_${VERSION}_all.ipk"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The version lives in two places: the package metadata (what opkg reports) and
# the code (what `dashboard.py --version` and doctor.sh report). A mismatch
# ships a package that lies about itself, so refuse to build one.
CODE_VERSION=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' ../src/dashboard.py | head -1)
if [ "$VERSION" != "$CODE_VERSION" ]; then
    echo "build.sh: version mismatch" >&2
    echo "  control/control : $VERSION" >&2
    echo "  src/dashboard.py: ${CODE_VERSION:-<none>}" >&2
    echo "Bump both, then rebuild." >&2
    exit 1
fi

# The panel notice shown when Pillow is missing. It is rendered ahead of time
# because it has to appear precisely when Pillow cannot be imported. Regenerate
# only when it is absent and a host Pillow exists; otherwise ship the committed
# blob (so builds work on machines without Pillow).
NOTICE=../src/no_pillow.rgb565
if [ ! -f "$NOTICE" ] && python3 -c 'import PIL' >/dev/null 2>&1; then
    echo "generating $NOTICE"
    python3 make-notice.py "$NOTICE"
fi

mkdir -p "$WORK/data/root/dashboard" "$WORK/data/etc/init.d"
cp ../src/*.py ../src/*.sh "$WORK/data/root/dashboard/"
[ -f "$NOTICE" ] && cp "$NOTICE" "$WORK/data/root/dashboard/"
cp ../init.d/citydash ../init.d/homebutton "$WORK/data/etc/init.d/"
chmod 755 "$WORK/data/root/dashboard/"* "$WORK/data/etc/init.d/"*
# The blob is data, not a program.
[ -f "$WORK/data/root/dashboard/no_pillow.rgb565" ] && \
    chmod 644 "$WORK/data/root/dashboard/no_pillow.rgb565"

mkdir -p "$WORK/control"
cp control/control control/postinst control/prerm control/postrm "$WORK/control/"
chmod 644 "$WORK/control/control"
chmod 755 "$WORK/control/postinst" "$WORK/control/prerm" "$WORK/control/postrm"

echo "2.0" > "$WORK/debian-binary"

export COPYFILE_DISABLE=1
# Same archive format and root ownership either way, but the two tars
# spell it differently: bsdtar (macOS) wants --format=gnutar and
# --uid/--gid/--uname/--gname, GNU tar (Linux, Git Bash on Windows)
# rejects both and wants --format=gnu and --owner/--group.
if tar --version 2>/dev/null | grep -q "GNU tar"; then
    TAR_FLAGS="--format=gnu --owner=root:0 --group=root:0"
else
    TAR_FLAGS="--format=gnutar --uid=0 --gid=0 --uname=root --gname=root"
fi
# $TAR_FLAGS is a flag list and must split; everything else stays quoted.
tar_it() {
    # shellcheck disable=SC2086
    tar $TAR_FLAGS "$@"
}
tar_it -czf "$WORK/control.tar.gz" -C "$WORK/control" .
tar_it -czf "$WORK/data.tar.gz" -C "$WORK/data" .

rm -f "$OUT"
tar_it -czf "$OUT" -C "$WORK" debian-binary data.tar.gz control.tar.gz

# Sidecar checksum: the feed publishes this, and install-router.sh refuses a
# download whose hash does not match. A truncated .ipk that still unpacks is
# otherwise indistinguishable from a good one until opkg chokes on it.
( cd "$OUT_DIR" && sha256sum "${PKG_NAME}_${VERSION}_all.ipk" > "${PKG_NAME}_${VERSION}_all.ipk.sha256" )

echo "wrote $OUT"
