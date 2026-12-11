#!/bin/sh
# install-router.sh -- install, upgrade or remove the GL-E5800 touch dashboard.
#
# RUNS ON THE ROUTER. Needs nothing but busybox (sh, wget, tar, sha256sum)
# plus opkg (OpenWrt 24.10 and older) or apk (OpenWrt 25.12+). No git, no scp,
# no second machine:
#
#   wget -qO- https://raw.githubusercontent.com/wickedyoda/gl-e5800-dashboard/main/install-router.sh | sh
#
# That is the whole install. Add `-s -- --switch` to flip the physical screen
# over in the same run, or run it again later with `--switch`.
#
# Why a router-side script exists: the old install.sh had to run on a laptop
# with a clone and scp (dropbear needs `scp -O`), and the .ipk path left one
# manual `opkg install --nodeps python3-pillow` step that a LuCI-only user
# could not perform. This script closes both gaps: it is one command from the
# device itself, and it installs Pillow's --nodeps workaround before the
# package, so the dashboard is functional when the command finishes.
#
# Options (see --help):
#   --version X.Y.Z   pin a version instead of the feed's latest
#   --ipk PATH        install an already-downloaded .ipk (no network needed)
#   --switch          hand the physical screen over once installed
#   --uninstall       remove the package and its runtime state
#   --doctor          report environment/dependency problems and exit
#   --feed            add this project's feed (opkg customfeeds.conf or apk repositories.d)
#   --dry-run         print every action without changing anything
#   --force           proceed on a device that is not a GL-E5800
#
# POSIX sh on purpose: busybox ash has no bashisms, and neither should this.

set -u

# Where the package lands and what we call it. DASH_HOME is overridable only so
# the installer can be exercised in a sandbox; on a real device it is the
# path the .ipk payload uses.
PKG_NAME="${PKG_NAME:-gl-e5800-dashboard}"
DASH_HOME="${DASH_HOME:-/root/dashboard}"
INITD_DIR="${INITD_DIR:-/etc/init.d}"
OPKG_CONF="${OPKG_CONF:-/etc/opkg/customfeeds.conf}"
APK_REPO_CONF="${APK_REPO_CONF:-/etc/apk/repositories.d/gl-e5800-dashboard.list}"

# Download source. Overridable so a fork or a private mirror works without
# editing the script.
REPO="${REPO:-wickedyoda/gl-e5800-dashboard}"
FEED_BASE="${FEED_BASE:-https://raw.githubusercontent.com/$REPO/feed}"
FEED_NAME="${FEED_NAME:-gl-e5800-dashboard}"

# The dashboard drives this model's framebuffer, touchscreen, backlight and
# power key by name (see README "Adapting to another model"), so installing
# elsewhere is a warning, not a silent assumption.
EXPECTED_MODEL="${EXPECTED_MODEL:-E5800}"

# Two package managers are in the wild for this project: opkg on current
# GL.iNet firmware (OpenWrt 24.10 and older) and apk on OpenWrt 25.12 and
# newer. Detect, do not assume -- this script is the install path for both,
# so the alternative is a second installer that drifts.
if command -v apk >/dev/null 2>&1 && ! command -v opkg >/dev/null 2>&1; then
    PKGMGR=apk
elif command -v opkg >/dev/null 2>&1; then
    PKGMGR=opkg
else
    PKGMGR=""
fi

# apk needs a pkgver-rN release component; a version that already has one is
# used as-is. opkg's control file has no such concept, so only apk uses this.
APK_RELEASE="${APK_RELEASE:-r0}"

# All five zoneinfo packages are needed: the clock's city picker includes
# cities from every region, and this firmware splits tzdata per region. These
# are the fallback list used only when a downloaded .ipk's Depends cannot be
# read; normally the package's own control file drives dependency install so
# this list cannot drift away from it.
FALLBACK_DEPS="python3 python3-numpy libtiff6 zoneinfo-europe zoneinfo-asia zoneinfo-america zoneinfo-australia-nz zoneinfo-pacific"

WORKDIR="${TMPDIR:-/tmp}/gl-e5800-dashboard.$$"

VERSION=""
IPK=""
DO_SWITCH=0
DO_UNINSTALL=0
DO_DOCTOR=0
DO_FEED=0
DRY_RUN=0
FORCE=0

say()  { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# shellcheck disable=SC2317,SC2329  # only ever called via trap
cleanup() { [ -n "${WORKDIR:-}" ] && rm -rf "$WORKDIR" 2>/dev/null; }
trap cleanup EXIT INT TERM

usage() {
    cat <<'EOF'
Usage: install-router.sh [options]

Installs the GL-E5800 touch dashboard from this project's release feed.
Run it on the router itself; no laptop, clone or scp needed.

  --version X.Y.Z   install a specific version (default: latest in the feed)
  --ipk PATH        install a local .ipk instead of downloading one
  --switch          switch the physical screen to the dashboard when done
  --uninstall       remove the package, services and runtime state
  --doctor          check this device for missing dependencies and wiring
  --feed            add this project's package feed (opkg or apk), then print the install command
  --dry-run         show the plan, change nothing
  --force           allow installing on a model other than the GL-E5800
  -h, --help        this text

Nothing is switched automatically: after an install the stock GL.iNet screen
stays up until you pass --switch, run /root/dashboard/toggle.sh on, or hold
the power button for about a second.
EOF
}

# ---------------------------------------------------------------- environment

need_root() {
    [ "$(id -u)" = "0" ] || die "must run as root (this edits /etc and installs packages)"
}

have() { command -v "$1" >/dev/null 2>&1; }

check_tools() {
    missing=""
    for t in wget tar; do
        have "$t" || missing="$missing $t"
    done
    [ -n "$PKGMGR" ] || missing="$missing opkg-or-apk"
    [ -n "$missing" ] || return 0
    # --ipk / --uninstall / --doctor work offline; only downloads need wget.
    if [ -z "$IPK" ] && [ "$DO_UNINSTALL" -eq 0 ] && [ "$DO_DOCTOR" -eq 0 ] \
       && [ "$DO_FEED" -eq 0 ]; then
        die "missing required tool(s):$missing"
    fi
    return 0
}

model_of() {
    if [ -r /tmp/sysinfo/model ]; then
        tr -d '\n' < /tmp/sysinfo/model
    elif [ -r /etc/glversion ]; then
        printf 'GL.iNet (model unknown)'
    else
        printf 'unknown'
    fi
}

firmware_of() {
    if [ -r /etc/glversion ]; then
        tr -d '\n' < /etc/glversion
    else
        printf 'unknown'
    fi
}

check_model() {
    model=$(model_of)
    say "Device:   $model"
    say "Firmware: $(firmware_of)"
    case "$model" in
        *"$EXPECTED_MODEL"*) return 0 ;;
    esac
    if [ "$FORCE" -eq 1 ]; then
        warn "this device does not look like a GL-$EXPECTED_MODEL; continuing because --force was given"
        return 0
    fi
    die "this build targets the GL-$EXPECTED_MODEL (framebuffer, touch, backlight and power-key paths are model-specific).
Re-run with --force to try anyway -- it is safe to try: the stock screen stays
installed and switchable back at any time."
}

free_space_kb() {
    # df -k on busybox: "Filesystem 1024-blocks Used Available Capacity Mounted on"
    df -k "$1" 2>/dev/null | awk 'NR==2 {print $4}'
}

check_space() {
    avail_tmp=$(free_space_kb "${TMPDIR:-/tmp}")
    avail_root=$(free_space_kb /)
    for pair in "tmp:$avail_tmp" "root:$avail_root"; do
        where=${pair%%:*}
        kb=${pair#*:}
        case "$kb" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$kb" -lt 4096 ]; then
            warn "only ${kb}KB free on $where; the .ipk needs about 1MB"
        fi
    done
}

# ------------------------------------------------------------------- versions

# Read one field from an .ipk's control file. An .ipk is a gzip'd tar holding
# control.tar.gz, which holds ./control -- two unpack steps, no ar.
ipk_field() {
    _ipk=$1
    _field=$2
    _tmp="$WORKDIR/control.$$"
    rm -rf "$_tmp"
    mkdir -p "$_tmp" || return 1
    tar -xzf "$_ipk" -C "$_tmp" control.tar.gz 2>/dev/null || return 1
    tar -xzf "$_tmp/control.tar.gz" -C "$_tmp" 2>/dev/null || return 1
    [ -f "$_tmp/control" ] || return 1
    sed -n "s/^$_field: *//p" "$_tmp/control" | head -1
}

feed_version() {
    _v=$(wget -q -T 20 -O - "$FEED_BASE/VERSION" 2>/dev/null) || return 1
    _v=$(printf '%s' "$_v" | tr -d ' \t\r\n')
    [ -n "$_v" ] || return 1
    printf '%s' "$_v"
}

# Fallback for when the feed branch is unavailable but the release exists.
api_version() {
    _json=$(wget -q -T 20 -O - "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null) || return 1
    _v=$(printf '%s' "$_json" | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)
    [ -n "$_v" ] || return 1
    printf '%s' "$_v"
}

# ------------------------------------------------------------- package manager

# One vocabulary for the four operations that differ between opkg and apk, so
# the rest of the script never branches on the manager again.
pkg_manager_name() {
    case "$PKGMGR" in
        apk)  printf 'apk (OpenWrt 25.12+)' ;;
        opkg) printf 'opkg' ;;
        *)    printf 'unknown' ;;
    esac
}

pkg_update() {
    case "$PKGMGR" in
        apk)  apk update ;;
        opkg) opkg update ;;
    esac
}

pkg_installed() {
    case "$PKGMGR" in
        apk)  apk info -e "$1" >/dev/null 2>&1 ;;
        opkg) opkg list-installed 2>/dev/null | grep -q "^$1 " ;;
    esac
}

pkg_installed_version() {
    case "$PKGMGR" in
        apk)  apk list -v "$1" 2>/dev/null | head -1 | awk '{print $1}' | sed "s/^$1-//" ;;
        opkg) opkg list-installed "$1" 2>/dev/null | awk '{print $3}' ;;
    esac
}

# A locally downloaded file is untrusted by definition: it is not signed by
# OpenWrt's build keys, so apk needs --allow-untrusted or it refuses outright.
pkg_install_file() {
    _file=$1
    case "$PKGMGR" in
        apk)
            if apk add --allow-untrusted "$_file"; then
                return 0
            fi
            # Re-running on an installed version, or a file another package
            # also ships: overwrite rather than fail the run.
            if apk add --allow-untrusted --force-overwrite "$_file"; then
                say "(reinstalled over the existing copy)"
                return 0
            fi
            return 1
            ;;
        opkg)
            if opkg install "$_file"; then
                return 0
            fi
            if opkg install --force-reinstall "$_file"; then
                say "(reinstalled over the existing copy)"
                return 0
            fi
            return 1
            ;;
    esac
    return 1
}

pkg_remove() {
    case "$PKGMGR" in
        apk)  apk del "$1" ;;
        opkg) opkg remove "$1" ;;
    esac
}

pkg_install_deps() {
    # shellcheck disable=SC2086
    case "$PKGMGR" in
        apk)  apk add $1 ;;
        opkg) opkg install $1 ;;
    esac
}

# Pillow is the one dependency that needs a nudge on both managers: on opkg a
# file conflict with gl-sdk4-screen-large requires --nodeps, on apk the
# equivalent escape hatch is --force-overwrite.
pkg_install_pillow() {
    case "$PKGMGR" in
        apk)
            apk add python3-pillow && return 0
            apk add --force-overwrite python3-pillow
            ;;
        opkg)
            opkg install --nodeps python3-pillow
            ;;
    esac
}

resolve_version() {
    if [ -n "$VERSION" ]; then
        say "Version:  $VERSION (pinned)"
        return 0
    fi
    if [ -n "$IPK" ]; then
        VERSION=$(ipk_field "$IPK" Version) || VERSION=""
        [ -n "$VERSION" ] || die "could not read Version from $IPK"
        say "Version:  $VERSION (from $IPK)"
        return 0
    fi
    VERSION=$(feed_version) || VERSION=$(api_version) || VERSION=""
    [ -n "$VERSION" ] || die "could not determine the latest version from $FEED_BASE or the GitHub API (no network?)"
    say "Version:  $VERSION (latest)"
}

# Two places a release can live (the feed branch opkg/apk read, and the GitHub
# release itself), and two artefact names. A fork that has never run the
# release workflow has no feed branch; a feed rebuilt from scratch may not
# carry older assets. Trying both means "install the latest" works either way.
pkg_urls() {
    case "$PKGMGR" in
        apk)
            printf '%s/%s-%s-%s.apk\n' "$FEED_BASE" "$PKG_NAME" "$VERSION" "$APK_RELEASE"
            printf 'https://github.com/%s/releases/download/v%s/%s-%s-%s.apk\n' \
                "$REPO" "$VERSION" "$PKG_NAME" "$VERSION" "$APK_RELEASE"
            ;;
        *)
            printf '%s/%s_%s_all.ipk\n' "$FEED_BASE" "$PKG_NAME" "$VERSION"
            printf 'https://github.com/%s/releases/download/v%s/%s_%s_all.ipk\n' \
                "$REPO" "$VERSION" "$PKG_NAME" "$VERSION"
            ;;
    esac
}

# Where the downloaded file is written. Extension matters: opkg and apk both
# sniff by name before they sniff by content.
pkg_local_name() {
    case "$PKGMGR" in
        apk) printf '%s-%s-%s.apk' "$PKG_NAME" "$VERSION" "$APK_RELEASE" ;;
        *)   printf '%s_%s_all.ipk' "$PKG_NAME" "$VERSION" ;;
    esac
}

# ------------------------------------------------------------------ downloads

download_pkg() {
    if [ -n "$IPK" ]; then
        [ -f "$IPK" ] || die "no such file: $IPK"
        say "Package:  $IPK"
        return 0
    fi
    dest="$WORKDIR/$(pkg_local_name)"
    if [ "$DRY_RUN" -eq 1 ]; then
        for url in $(pkg_urls); do
            say "Package:  $url"
        done
        IPK="$dest"
        return 0
    fi
    mkdir -p "$WORKDIR" || die "cannot create $WORKDIR"

    url=""
    for candidate in $(pkg_urls); do
        say "Package:  $candidate"
        if wget -q -T 60 -O "$dest" "$candidate" 2>/dev/null && [ -s "$dest" ]; then
            url=$candidate
            break
        fi
        warn "no package at $candidate"
    done
    [ -n "$url" ] || die "could not download $PKG_NAME $VERSION for $(pkg_manager_name)"

    # Verify if the source publishes a sidecar hash. A truncated download that
    # still unpacks is the classic way to get a half-installed package, so a
    # mismatch is fatal rather than a warning.
    sum_url="$url.sha256"
    if expected=$(wget -q -T 20 -O - "$sum_url" 2>/dev/null); then
        expected=$(printf '%s' "$expected" | tr -d ' \t\r\n' | cut -c1-64)
        actual=$(sha256sum "$dest" | cut -d' ' -f1)
        if [ -n "$expected" ] && [ "$expected" != "$actual" ]; then
            die "checksum mismatch for $url
  expected $expected
  actual   $actual"
        fi
        say "Checksum: verified"
    fi
    IPK="$dest"
}

# --------------------------------------------------------------- dependencies

install_deps() {
    deps="$FALLBACK_DEPS"
    if [ -n "$IPK" ] && [ -f "$IPK" ]; then
        from_ipk=$(ipk_field "$IPK" Depends 2>/dev/null) || from_ipk=""
        [ -n "$from_ipk" ] && deps=$(printf '%s' "$from_ipk" | tr ',' ' ')
    fi
    say "Manager:  $(pkg_manager_name)"
    say "Dependencies: $(printf '%s' "$deps" | tr -s ' ')"
    if [ "$DRY_RUN" -eq 1 ]; then
        case "$PKGMGR" in
            apk)  say "  would run: apk update && apk add $deps" ;;
            *)    say "  would run: opkg update && opkg install $deps" ;;
        esac
    else
        pkg_update >/dev/null 2>&1 || warn "package index refresh failed; trying the install anyway"
        pkg_install_deps "$deps" || die "could not install dependencies: $deps"
    fi
}

# Pillow is the one dependency opkg cannot resolve for us: python3-pillow ships
# a libfreetype that gl-sdk4-screen-large already owns, so a normal Depends
# entry fails with a file conflict. `--nodeps` works because that file is
# already on disk (documented in packages/README.md). A package's own postinst
# cannot do this -- opkg holds a non-reentrant lock for the whole transaction --
# but a plain shell script running afterwards can, which is why this lives here
# and not in the package.
# Pillow is the one dependency neither manager resolves cleanly: opkg refuses
# it over a libfreetype file conflict with gl-sdk4-screen-large (hence
# --nodeps), and apk's analogue is --force-overwrite. A package's own postinst
# cannot do this -- the package manager holds its lock for the whole
# transaction -- but a plain shell script running afterwards can, which is why
# this lives here and not in the package.
ensure_pillow() {
    if python3 -c 'import PIL' >/dev/null 2>&1; then
        say "Pillow:   present"
        return 0
    fi
    say "Pillow:   missing (needed to draw every screen)"
    if [ "$DRY_RUN" -eq 1 ]; then
        case "$PKGMGR" in
            apk)  say "  would run: apk add --force-overwrite python3-pillow" ;;
            *)    say "  would run: opkg install --nodeps python3-pillow" ;;
        esac
        return 0
    fi
    if pkg_install_pillow; then
        say "Pillow:   installed"
        return 0
    fi
    warn "could not install python3-pillow automatically.
The dashboard will stay on the stock screen and show a notice instead of
starting. Fix it by hand once, then re-run this script:
  $(case "$PKGMGR" in apk) printf 'apk add --force-overwrite python3-pillow' ;; *) printf 'opkg install --nodeps python3-pillow' ;; esac)"
    return 1
}

# --------------------------------------------------------------------- actions

do_install() {
    step "Preparing"
    check_model
    check_space
    resolve_version
    download_pkg
    [ "$DRY_RUN" -eq 1 ] || mkdir -p "$WORKDIR"

    step "Installing dependencies"
    install_deps

    # Pillow first: the package's postinst checks for it, and there is no point
    # printing "Pillow is missing, install it by hand" for a problem this script
    # is about to fix itself.
    pillow_ok=1
    step "Making the dashboard able to draw"
    ensure_pillow || pillow_ok=0

    step "Installing $PKG_NAME $VERSION"
    if [ "$DRY_RUN" -eq 1 ]; then
        case "$PKGMGR" in
            apk)  say "  would run: apk add --allow-untrusted $IPK" ;;
            *)    say "  would run: opkg install $IPK" ;;
        esac
    else
        # Re-running on an installed version is a repair, not an error: both
        # managers refuse the "already installed" case, and pkg_install_file
        # retries with the appropriate force flag before giving up.
        pkg_install_file "$IPK" || die "package install failed: $IPK"
    fi

    if [ "$DRY_RUN" -eq 0 ]; then
        [ -x "$DASH_HOME/toggle.sh" ] || die "install reported success but $DASH_HOME/toggle.sh is missing"
        say "Installed: $DASH_HOME (version $(pkg_installed_version "$PKG_NAME"))"
    fi

    if [ "$DO_SWITCH" -eq 1 ]; then
        step "Switching the screen over"
        if [ "$DRY_RUN" -eq 1 ]; then
            say "  would run: $DASH_HOME/toggle.sh on"
        elif [ "$pillow_ok" -eq 0 ]; then
            warn "not switching: the dashboard cannot draw without Pillow.
Install Pillow, then re-run: $DASH_HOME/toggle.sh on"
        else
            "$DASH_HOME/toggle.sh" on || die "toggle.sh on failed"
        fi
    fi

    cat <<EOF

$(printf '%.0s-' $(seq 1 60) 2>/dev/null || printf -- '-----')
Done. The stock GL.iNet screen is still in place.

Preview it without touching the physical screen:
  python3 $DASH_HOME/dashboard.py --preview $DASH_HOME/preview
  (PNGs land in $DASH_HOME/preview; copy them off with scp)
EOF
    if [ "$DO_SWITCH" -eq 0 ]; then
        cat <<EOF

Go live when you are ready:
  $DASH_HOME/toggle.sh on
  -- or hold the power button for about a second on the device
     (More -> Return to Stock UI, or the same hold, goes back)
EOF
    fi
    cat <<EOF

Remove it completely:
  wget -qO- https://raw.githubusercontent.com/$REPO/main/install-router.sh | sh -s -- --uninstall
EOF
}

do_uninstall() {
    step "Removing $PKG_NAME"
    remove_manual=0
    if pkg_installed "$PKG_NAME"; then
        if [ "$DRY_RUN" -eq 1 ]; then
            say "  would run: $(pkg_manager_name) remove $PKG_NAME"
        else
            pkg_remove "$PKG_NAME" || die "package removal failed"
        fi
    elif [ -d "$DASH_HOME" ]; then
        say "Not installed via $(pkg_manager_name); cleaning up a manual install"
        remove_manual=1
    else
        say "Nothing to remove."
        return 0
    fi

    if [ "$remove_manual" -eq 1 ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            say "  would stop and remove $DASH_HOME and the two init scripts"
        else
            [ -x "$DASH_HOME/toggle.sh" ] && "$DASH_HOME/toggle.sh" off >/dev/null 2>&1
            "$INITD_DIR/homebutton" stop >/dev/null 2>&1
            "$INITD_DIR/homebutton" disable >/dev/null 2>&1
            rm -rf "$DASH_HOME" "$INITD_DIR/citydash" "$INITD_DIR/homebutton"
        fi
    fi

    if [ "$DRY_RUN" -eq 0 ]; then
        say "Removed. The stock gl_screen UI is enabled again."
        /etc/init.d/gl_screen start >/dev/null 2>&1 || true
    fi
}

do_doctor() {
    if [ -x "$DASH_HOME/doctor.sh" ]; then
        "$DASH_HOME/doctor.sh"
        return $?
    fi
    if [ -f "$DASH_HOME/doctor.sh" ]; then
        sh "$DASH_HOME/doctor.sh"
        return $?
    fi
    die "doctor.sh not found -- is the dashboard installed? Install it first, or run with --ipk."
}

do_feed() {
    step "package feed"
    case "$PKGMGR" in
        apk)
            # apk reads one repository per file in repositories.d. Our index is
            # unsigned, so every operation against it needs --allow-untrusted;
            # that is a property of self-built packages, not of this feed.
            line="$FEED_BASE/packages.adb"
            repo_file="$APK_REPO_CONF"
            say "Feed:  $line"
            if [ "$DRY_RUN" -eq 1 ]; then
                say "  would write $line to $repo_file if missing, then apk update --allow-untrusted"
                return 0
            fi
            mkdir -p "$(dirname "$repo_file")" 2>/dev/null || true
            if grep -qsF "$FEED_BASE" "$repo_file" 2>/dev/null; then
                say "Already configured in $repo_file"
            else
                printf '%s\n' "$line" >> "$repo_file" || die "cannot write $repo_file"
                say "Added to $repo_file"
            fi
            apk update --allow-untrusted || die "apk update failed"
            cat <<EOF

From now on, install and upgrade with plain apk:
  apk add --allow-untrusted $PKG_NAME
  apk add --allow-untrusted --upgrade $PKG_NAME

Pillow still needs one forced install (file conflict on firmware that ships
its own libfreetype). Let install-router.sh do it, or:
  apk add --force-overwrite python3-pillow
EOF
            ;;
        *)
            line="src/gz $FEED_NAME $FEED_BASE"
            repo_file="$OPKG_CONF"
            say "Feed:  $line"
            if [ "$DRY_RUN" -eq 1 ]; then
                say "  would append it to $repo_file if missing, then opkg update"
                return 0
            fi
            mkdir -p "$(dirname "$repo_file")" 2>/dev/null || true
            touch "$repo_file" || die "cannot write $repo_file"
            if grep -qsF "$FEED_BASE" "$repo_file"; then
                say "Already configured in $repo_file"
            else
                printf '%s\n' "$line" >> "$repo_file"
                say "Added to $repo_file"
            fi
            opkg update || die "opkg update failed"
            cat <<EOF

From now on, install and upgrade with plain opkg:
  opkg install $PKG_NAME
  opkg upgrade $PKG_NAME

The one thing opkg still cannot do for you is Pillow (file conflict with
gl-sdk4-screen-large). Run this once first, or let install-router.sh do it:
  opkg install --nodeps python3-pillow
EOF
            ;;
    esac
}

# ------------------------------------------------------------------------ main

while [ $# -gt 0 ]; do
    case "$1" in
        --version)   [ $# -ge 2 ] || die "--version needs a value"; VERSION=$2; shift 2 ;;
        --ipk)       [ $# -ge 2 ] || die "--ipk needs a path"; IPK=$2; shift 2 ;;
        --switch)    DO_SWITCH=1; shift ;;
        --uninstall) DO_UNINSTALL=1; shift ;;
        --doctor)    DO_DOCTOR=1; shift ;;
        --feed)      DO_FEED=1; shift ;;
        --dry-run)   DRY_RUN=1; shift ;;
        --force)     FORCE=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           die "unknown option: $1 (try --help)" ;;
    esac
done

need_root
check_tools
mkdir -p "$WORKDIR" 2>/dev/null || true

if [ "$DO_DOCTOR" -eq 1 ] || [ "$DO_UNINSTALL" -eq 1 ]; then
    say "Device:   $(model_of)"
fi

if [ "$DO_DOCTOR" -eq 1 ]; then
    do_doctor; exit $?
elif [ "$DO_UNINSTALL" -eq 1 ]; then
    do_uninstall; exit 0
elif [ "$DO_FEED" -eq 1 ]; then
    do_feed; exit 0
else
    do_install; exit 0
fi
