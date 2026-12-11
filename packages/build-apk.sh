#!/bin/sh
# Builds the gl-e5800-dashboard .apk for OpenWrt 25.12 and newer (apk-tools 3).
#
# Usage: ./build-apk.sh [output-dir]        (default: the caller's cwd)
#
# Why this shells out to a container: an .apk in the APKv3 (ADB) format cannot
# be assembled with tar. `apk mkpkg` is the only tool that writes it correctly,
# and OpenWrt's own apk build ships without mkpkg, so the builder is the stock
# Alpine image (apk-tools 3.0.x, the same generation OpenWrt 25.12 uses). The
# result is validated against a real OpenWrt 25.12 userland by
# tests/check-apk.sh, not just by `apk verify`.
#
# Requires: docker, and network access the first time the image is pulled.
#
# Format notes, learned from real OpenWrt 25.12 packages rather than guessed:
#   - arch for an architecture-independent package is "noarch", not "all"
#   - version carries an -rN release component: 3.3.0 -> 3.3.0-r0
#   - repeated -I depends: keeps only the last value; dependencies must be one
#     space-separated list
#   - install scripts are pre-install/post-install/pre-deinstall/post-deinstall/
#     pre-upgrade/post-upgrade, not opkg's postinst/prerm/postrm
set -e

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
CODE_VERSION=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' ../src/dashboard.py | head -1)
if [ "$VERSION" != "$CODE_VERSION" ]; then
    echo "build-apk.sh: version mismatch" >&2
    echo "  control/control : $VERSION" >&2
    echo "  src/dashboard.py: ${CODE_VERSION:-<none>}" >&2
    exit 1
fi

# apk wants pkgver-rN. A version that already carries -rN is used as-is.
case "$VERSION" in
    *-r[0-9]*) APK_VERSION=$VERSION ;;
    *)         APK_VERSION="$VERSION-r0" ;;
esac

LICENSE=$(sed -n 's/^License: *//p' control/control)
[ -n "$LICENSE" ] || LICENSE=MIT
DEPENDS=$(sed -n 's/^Depends: *//p' control/control | tr ',' ' ' | tr -s ' ' | sed 's/^ //;s/ $//')
[ -n "$DEPENDS" ] || { echo "build-apk.sh: no Depends in control/control" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM
mkdir -p "$WORK/stage/root/dashboard" "$WORK/stage/etc/init.d" "$WORK/scripts"

# Same payload, same paths as the .ipk.
cp ../src/*.py ../src/*.sh "$WORK/stage/root/dashboard/"
[ -f ../src/no_pillow.rgb565 ] && cp ../src/no_pillow.rgb565 "$WORK/stage/root/dashboard/"
cp ../init.d/citydash ../init.d/homebutton "$WORK/stage/etc/init.d/"
chmod 755 "$WORK"/stage/root/dashboard/*.py "$WORK"/stage/root/dashboard/*.sh "$WORK"/stage/etc/init.d/*
[ -f "$WORK/stage/root/dashboard/no_pillow.rgb565" ] && \
    chmod 644 "$WORK/stage/root/dashboard/no_pillow.rgb565"

# opkg script names -> apk script types. post-install also runs on upgrade:
# the payload is replaced wholesale, so the chmod + service enable has to
# happen again, exactly as opkg's postinst would on an upgrade.
cp control/postinst "$WORK/scripts/post-install"
cp control/postinst "$WORK/scripts/post-upgrade"
cp control/prerm    "$WORK/scripts/pre-deinstall"
cp control/postrm   "$WORK/scripts/post-deinstall"
chmod 755 "$WORK"/scripts/*

OUT="$OUT_DIR/${PKG_NAME}-${APK_VERSION}.apk"
rm -f "$OUT"

# The container only assembles; nothing here needs root, so the output stays
# owned by whoever ran the build.
docker run --rm \
    -u "$(id -u):$(id -g)" \
    -e HOME=/tmp \
    -v "$WORK:/w" \
    -v "$OUT_DIR:/out" \
    "${APK_BUILDER_IMAGE:-alpine:3.23}" \
    apk mkpkg \
        --allow-untrusted \
        -I "name:$PKG_NAME" \
        -I "version:$APK_VERSION" \
        -I "arch:noarch" \
        -I "description:$(sed -n 's/^Description: *//p' control/control | head -1)" \
        -I "license:$LICENSE" \
        -I "url:https://github.com/robavionix/$PKG_NAME" \
        -I "origin:$PKG_NAME" \
        -I "maintainer:wickedyoda" \
        -I "depends:$DEPENDS" \
        -s post-install:/w/scripts/post-install \
        -s post-upgrade:/w/scripts/post-upgrade \
        -s pre-deinstall:/w/scripts/pre-deinstall \
        -s post-deinstall:/w/scripts/post-deinstall \
        --files /w/stage \
        -o "/out/$(basename "$OUT")"

[ -s "$OUT" ] || { echo "build-apk.sh: no package produced" >&2; exit 1; }
( cd "$OUT_DIR" && sha256sum "$(basename "$OUT")" > "$(basename "$OUT").sha256" )
echo "wrote $OUT"
