#!/bin/sh
# Point <base>/current at one unpacked release — the whole of "switching
# version" on a host, and of rolling back.
#
#   sh <release>/ops/activate-release.sh <version>     # e.g. 0.19.0+g1a2b3c4
#   sh /opt/knapper/current/ops/activate-release.sh --previous
#   sh /opt/knapper/current/ops/activate-release.sh --show
#
# Layout (runbook §10):
#   <base>/releases/<version>/{cli,mcp,ops}   one directory per release, never
#                                             written to after it is unpacked
#   <base>/current  -> releases/<version>     what the units run
#   <base>/previous -> releases/<version>     what `current` pointed at before
#                                             the last switch: the rollback
#
# The units name <base>/current/…, so a release is installed by unpacking it
# BESIDE the running one and moving one symlink. Unpacking over the running
# tree (the layout before 0.19.0) replaced a live process's files under it,
# left behind whatever the new release no longer shipped, and made rollback a
# second unpack of an older tarball over the newer one.
#
# This script moves the symlink and NOTHING ELSE. It does not restart a
# service, reload systemd or touch /etc: a running process keeps the files it
# started from until whoever called this restarts it. That is deliberate — the
# caller (ops/deploy.sh, an updater, a person) owns the restart and the checks
# around it, and a switch that also restarted could not be used to stage one.
#
# The switch is atomic (a rename over the old link), so there is no moment at
# which <base>/current does not resolve — a timer firing mid-switch runs one
# release or the other, never a missing path.
#
# Exit status:
#   0  switched (or already active), or --show printed
#   1  refused: the release is missing or incomplete, or there is no previous
#   2  usage
set -u

# <base> is two levels above the release this copy ships in:
# <base>/releases/<version>/ops/activate-release.sh. Resolved physically, so
# it is the same answer when reached through <base>/current (a logical `cd`
# of current/ops/../../.. would land one directory too high).
BASE=$(cd -P "$(dirname "$0")" 2>/dev/null && cd ../../.. && pwd -P)
MODE=
VERSION=

usage() {
    echo "usage: activate-release.sh [--base DIR] <version> | --previous | --show" >&2
    exit 2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --base) BASE="${2:-}"; [ -n "$BASE" ] || usage; shift 2 ;;
        --previous) [ -z "$MODE" ] || usage; MODE=previous; shift ;;
        --show) [ -z "$MODE" ] || usage; MODE=show; shift ;;
        -h|--help) sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        -*) usage ;;
        *) [ -z "$MODE" ] || usage; MODE=version; VERSION=$1; shift ;;
    esac
done
[ -n "$MODE" ] || usage
[ -d "$BASE/releases" ] || {
    echo "activate-release: $BASE/releases does not exist — is this copy inside <base>/releases/<version>/ops? (or pass --base)" >&2
    exit 1
}

# The version a link points at, or nothing. Only a link of exactly the shape
# this script writes counts: anything else is somebody else's and is reported,
# never followed.
target_of() {
    [ -L "$1" ] || return 0
    _t=$(readlink "$1")
    case "$_t" in
        releases/*/*|releases/) ;;
        releases/*) printf '%s\n' "${_t#releases/}" ;;
    esac
}

# A version is a directory NAME under releases/, and it is interpolated into
# paths: MAJOR.MINOR.PATCH with an optional +g<hex> build ref, nothing else.
# A .dirty build is refused by name — it cannot be reproduced from any tag.
valid_version() {
    printf '%s\n' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(\+g[0-9a-f]{7,40})?$'
}

# What makes a directory a release that can be run: the two executables the
# units start, and the unit files check-installed.sh compares /etc against.
# A half-unpacked tree fails here, not at the next restart.
incomplete() {
    _d="$BASE/releases/$1"
    [ -d "$_d" ] || { echo "no directory $_d"; return 0; }
    [ -x "$_d/mcp/Knapper.Mcp" ] || { echo "$_d/mcp/Knapper.Mcp is missing or not executable"; return 0; }
    [ -x "$_d/cli/knapper" ] || { echo "$_d/cli/knapper is missing or not executable"; return 0; }
    [ -f "$_d/ops/systemd/knapper.service" ] || { echo "$_d/ops/systemd/knapper.service is missing"; return 0; }
    return 1
}

# Replace a symlink atomically: make the new link beside it, rename over.
# `mv -T` (GNU) refuses to move INTO a directory the old link resolves to;
# BSD spells that -h. Without either flag the new link would land inside the
# old release's directory and `current` would not change.
set_link() {
    _tmp="$1.switch.$$"
    rm -f "$_tmp"
    ln -s "$2" "$_tmp" || return 1
    if mv -T "$_tmp" "$1" 2>/dev/null || mv -fh "$_tmp" "$1" 2>/dev/null; then
        return 0
    fi
    rm -f "$_tmp"
    return 1
}

CUR=$(target_of "$BASE/current")
PREV=$(target_of "$BASE/previous")

if [ "$MODE" = show ]; then
    echo "current   ${CUR:-(none)}"
    echo "previous  ${PREV:-(none)}"
    if { [ -e "$BASE/current" ] || [ -L "$BASE/current" ]; } && [ -z "$CUR" ]; then
        echo "activate-release: $BASE/current exists but is not a link to releases/<version>" >&2
        exit 1
    fi
    exit 0
fi

if [ "$MODE" = previous ]; then
    [ -n "$PREV" ] || { echo "activate-release: there is no previous release recorded at $BASE/previous" >&2; exit 1; }
    VERSION=$PREV
fi

valid_version "$VERSION" || {
    echo "activate-release: '$VERSION' is not a release version (MAJOR.MINOR.PATCH[+g<ref>])" >&2
    exit 1
}
if _why=$(incomplete "$VERSION"); then
    echo "activate-release: refusing $VERSION — $_why" >&2
    exit 1
fi
# Something that is not this script's link sits where the link goes (an
# in-place install's directory, a hand-made link): never replaced silently.
if [ -e "$BASE/current" ] || [ -L "$BASE/current" ]; then
    if [ -z "$CUR" ]; then
        echo "activate-release: $BASE/current exists but is not a link to releases/<version> — move it aside by hand" >&2
        exit 1
    fi
fi

if [ "$CUR" = "$VERSION" ]; then
    echo "activate-release: $VERSION is already current (previous: ${PREV:-none})"
    exit 0
fi

set_link "$BASE/current" "releases/$VERSION" || {
    echo "activate-release: could not switch $BASE/current — nothing changed" >&2
    exit 1
}
# Recorded AFTER the switch succeeded, so `previous` never names a release the
# host did not actually just leave. On the first activation there is none.
if [ -n "$CUR" ]; then
    set_link "$BASE/previous" "releases/$CUR" \
        || echo "activate-release: switched, but could not record $CUR as previous — roll back by naming it" >&2
fi

echo "activate-release: current -> $VERSION${CUR:+   (was $CUR; \`--previous\` switches back)}"
echo "   Nothing was restarted. The running services keep the release they started from until:"
echo "     systemctl daemon-reload && systemctl restart knapper.service"
exit 0
