#!/bin/sh
# Moves the version forward in one place and keeps the two copies in step.
#
#   bump-version.sh                 next build: 3.4.01 -> 3.4.02
#   bump-version.sh --minor         new minor line: 3.4.02 -> 3.5.01
#   bump-version.sh --major         4.0.01
#   bump-version.sh --set 3.4.07    explicitly, for a re-cut
#   bump-version.sh --print         show the next version, change nothing
#
# The scheme is X.Y.ZZ: the last component is a two-digit build counter that is
# reset to 01 whenever Y changes. It is NOT semver -- patch releases in the
# usual sense (3.4.1, 3.4.2) are what this replaces, because a two-digit counter
# makes the build order obvious at a glance in a release list.
#
# Writes control/control (what opkg reports) and src/dashboard.py (what
# --version and doctor.sh report). build.sh and build-apk.sh both refuse to
# build when those two disagree, so this is the only supported way to move it.
set -eu

DIR=$(cd "$(dirname "$0")/.." && pwd)
CONTROL="$DIR/packages/control/control"
DASH="$DIR/src/dashboard.py"

current=$(awk -F': ' '/^Version:/ {print $2}' "$CONTROL")
[ -n "$current" ] || { echo "bump-version: no Version in $CONTROL" >&2; exit 1; }

mode=next
explicit=""
while [ $# -gt 0 ]; do
    case "$1" in
        --minor) mode=minor; shift ;;
        --major) mode=major; shift ;;
        --print) mode=print; shift ;;
        --set)
            mode="set"
            shift
            [ $# -gt 0 ] || { echo "bump-version: --set needs a version" >&2; exit 1; }
            explicit=$1
            shift ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "bump-version: unknown argument: $1" >&2; exit 1 ;;
    esac
done

# Split X.Y.ZZ. Anything unexpected is refused rather than guessed at: a
# malformed version is exactly the thing that should stop a release.
case "$current" in
    [0-9]*.[0-9]*.[0-9]*) : ;;
    *) echo "bump-version: cannot parse '$current' as X.Y.ZZ" >&2; exit 1 ;;
esac
major=${current%%.*}
rest=${current#*.}
minor=${rest%%.*}
build=${rest#*.}
case "$major$minor$build" in
    *[!0-9]*) echo "bump-version: '$current' is not purely numeric" >&2; exit 1 ;;
esac

# Keep the two-digit width the scheme uses, and never lose the padding.
pad2() {
    v=$1
    while [ "${#v}" -lt 2 ]; do v=0$v; done
    printf '%s' "$v"
}

case "$mode" in
    next)  next="$major.$minor.$(pad2 $((build + 1)))" ;;
    minor) next="$major.$((minor + 1)).01" ;;
    major) next="$((major + 1)).0.01" ;;
    set)   next=$explicit ;;
    print) printf '%s\n' "$current"; exit 0 ;;
esac

case "$next" in
    [0-9]*.[0-9]*.[0-9]*) : ;;
    *) echo "bump-version: '$next' is not X.Y.ZZ" >&2; exit 1 ;;
esac

if [ "$mode" != "set" ] && [ "$next" = "$current" ]; then
    echo "bump-version: refusing to stand still at $current" >&2
    exit 1
fi

# control/control: replace the Version line only.
sed -i "s/^Version: .*/Version: $next/" "$CONTROL"
# dashboard.py: replace the single VERSION assignment.
sed -i "s/^VERSION = \".*\"\$/VERSION = \"$next\"/" "$DASH"

check_ctrl=$(awk -F': ' '/^Version:/ {print $2}' "$CONTROL")
check_code=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$DASH" | head -1)
if [ "$check_ctrl" != "$next" ] || [ "$check_code" != "$next" ]; then
    echo "bump-version: failed to write $next consistently" >&2
    echo "  control: ${check_ctrl:-<none>}" >&2
    echo "  code   : ${check_code:-<none>}" >&2
    exit 1
fi

printf '%s -> %s\n' "$current" "$next"
