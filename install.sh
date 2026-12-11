#!/bin/sh
# Runs on a laptop with SSH access to the router (not on the router itself).
#
# Builds the .ipk, copies it over, and hands off to install-router.sh on the
# device -- so there is exactly one implementation of the install logic
# whether you start from the router or from your laptop.
#
#   ./install.sh                      # default host 192.168.8.1, user root
#   ./install.sh 192.168.8.1 --switch
#   ./install.sh --host 10.0.0.1 --port 122 --key ~/.ssh/id_ed25519
#   ./install.sh --uninstall | --doctor | --feed
#
# Options:
#   --host HOST     router address (default 192.168.8.1)
#   --port PORT     SSH port (default 22)
#   --user USER     SSH user (default root; the installer needs root)
#   --key FILE      identity file
#   --ipk FILE      use an existing package instead of building one
#   --switch        switch the physical screen over after installing
#   --uninstall     remove the dashboard (no upload needed)
#   --doctor        run the on-device dependency checks
#   --feed          add the opkg feed to the router and update it
#   --dry-run       show what would happen; change nothing
#   -h, --help      this text
#
# On the device: a quick tap on the power button sleeps/wakes the screen, a
# ~1s hold switches between this dashboard and the stock UI.

set -eu

DIR=$(cd "$(dirname "$0")" && pwd)
HOST=192.168.8.1
PORT=22
USER_NAME=root
KEY=""
IPK=""
REMOTE_ARGS=""
ACTION=install

say()  { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: ./install.sh [host] [options]

Builds the .ipk, copies it to the router and installs it over SSH.

  --host HOST     router address (default 192.168.8.1)
  --port PORT     SSH port (default 22)
  --user USER     SSH user (default root; the installer needs root)
  --key FILE      identity file
  --ipk FILE      use an existing package instead of building one
  --switch        switch the physical screen over after installing
  --force         allow a model other than the GL-E5800
  --version X.Y.Z pin a version when installing from the feed
  --uninstall     remove the dashboard (no upload needed)
  --doctor        run the on-device dependency checks
  --feed          add the opkg feed to the router and update it
  --dry-run       show what would happen; change nothing
  -h, --help      this text
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --host)      HOST=${2:?--host needs a value}; shift 2 ;;
        --port)      PORT=${2:?--port needs a value}; shift 2 ;;
        --user)      USER_NAME=${2:?--user needs a value}; shift 2 ;;
        --key)       KEY=${2:?--key needs a value}; shift 2 ;;
        --ipk)       IPK=${2:?--ipk needs a path}; shift 2 ;;
        --switch)    REMOTE_ARGS="$REMOTE_ARGS --switch"; shift ;;
        --dry-run)   REMOTE_ARGS="$REMOTE_ARGS --dry-run"; shift ;;
        --force)     REMOTE_ARGS="$REMOTE_ARGS --force"; shift ;;
        --version)   REMOTE_ARGS="$REMOTE_ARGS --version ${2:?--version needs a value}"; shift 2 ;;
        --uninstall) ACTION=uninstall; shift ;;
        --doctor)    ACTION=doctor; shift ;;
        --feed)      ACTION=feed; shift ;;
        -h|--help)   usage; exit 0 ;;
        -*)          die "unknown option: $1 (try --help)" ;;
        *)           HOST=$1; shift ;;
    esac
done

# ssh takes -p for the port; scp takes -P. One shared block, two port flags,
# so a non-default port cannot silently become "preserve times" on scp.
SSH_COMMON="-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10"
[ -n "$KEY" ] && SSH_COMMON="$SSH_COMMON -i $KEY"
SSH_OPTS="$SSH_COMMON -p $PORT"
SCP_OPTS="$SSH_COMMON -P $PORT"
TARGET="$USER_NAME@$HOST"

# scp on OpenSSH 9+ defaults to the SFTP protocol, which dropbear on the router
# does not speak; -O forces the legacy scp protocol. Try that first, then plain
# scp for older/newer clients that reject the flag.
scp_to() {
    # shellcheck disable=SC2086
    scp $SCP_OPTS -O "$1" "$TARGET:$2" 2>/dev/null || scp $SCP_OPTS "$1" "$TARGET:$2"
}

step "Checking SSH to $TARGET"
# shellcheck disable=SC2086
ssh $SSH_OPTS "$TARGET" true 2>/dev/null || die "cannot SSH to $TARGET (wrong host, no key, or SSH disabled on the router)"

# shellcheck disable=SC2086
remote_run() {
    # The installer is fed over stdin so the router needs no copy of it.
    # $1 is meant to expand here, not on the router -- that is how the option
    # string reaches the remote shell.
    # shellcheck disable=SC2086,SC2029
    ssh $SSH_OPTS "$TARGET" "sh -s -- $1" < "$DIR/install-router.sh"
}

case "$ACTION" in
    uninstall)
        step "Removing the dashboard"
        remote_run "--uninstall $REMOTE_ARGS"
        exit $?
        ;;
    doctor)
        step "Running on-device checks"
        remote_run "--doctor"
        exit $?
        ;;
    feed)
        step "Registering the opkg feed"
        remote_run "--feed $REMOTE_ARGS"
        exit $?
        ;;
esac

if [ -z "$IPK" ]; then
    step "Building the package"
    TMP_BUILD=$(mktemp -d)
    trap 'rm -rf "$TMP_BUILD"' EXIT INT TERM
    sh "$DIR/packages/build.sh" "$TMP_BUILD" >/dev/null || die "build failed"
    IPK=$(find "$TMP_BUILD" -maxdepth 1 -name '*.ipk' | head -1)
    [ -n "$IPK" ] || die "build produced no .ipk"
    say "built $(basename "$IPK")"
fi

[ -f "$IPK" ] || die "no such package: $IPK"

REMOTE_IPK="/tmp/$(basename "$IPK")"
step "Copying $(basename "$IPK") to $TARGET:$REMOTE_IPK"
scp_to "$IPK" "$REMOTE_IPK" || die "scp failed"

step "Installing"
if remote_run "--ipk $REMOTE_IPK $REMOTE_ARGS"; then
    rc=0
else
    rc=$?
fi

# The copied package is 100KB of flash; do not leave it behind either way.
# shellcheck disable=SC2086,SC2029
ssh $SSH_OPTS "$TARGET" "rm -f $REMOTE_IPK" || true
exit "$rc"
