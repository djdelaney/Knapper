#!/bin/sh
# The patch-release rule, checked at release time.
#
# A PATCH release is one a host may take unattended: new binaries over the
# same units, the same host-side scripts and the same dependencies. So a patch
# must not change anything a person has to install by hand:
#
#   ops/systemd/    units live in /etc/systemd/system; extracting a release
#   ops/logrotate/  never writes /etc, so ANY change here (a comment too)
#                   leaves the installed copy different from the shipped one
#                   until someone reconciles it
#   ops/monitor/    installed on the Proxmox host, which no CT-side update
#                   reaches at all
#   the ripgrep floor (RipgrepVersion.MinimumMajor)
#                   a raised floor needs a new rg binary on the host first
#
# Any of those needs a MINOR release, which is installed by the guided deploy.
# Comment-only changes count: the comparison is bytes, deliberately. A rule
# that ignored comments would need the same normalising in every consumer
# (this script, check-installed.sh, the host's updater), and /etc would drift
# from what ships with nothing reporting it.
#
# Why a script and not a sentence in the release notes: 5 of the first 21
# patch releases changed a unit file, and one patch (0.16.1) changed the
# monitor. Nobody decided to break the rule; nothing checked it.
#
# What this does NOT check, because nothing mechanical can: an MCP
# tool-surface change, a config knob deployments must set, a changed persisted
# format outside the vault. Those stay a judgment made when choosing --minor.
#
# Usage:
#   ops/release-rule.sh <new-version> [<ref>]     ref defaults to HEAD
#
# Compares <ref> with the nearest earlier v* tag reachable from it (the tag
# v<new-version> itself is ignored, so this gives the same answer before the
# tag exists and after). Exit 0 = allowed, 1 = refused, 2 = usage.
#
# FAIL-CLOSED: a patch whose predecessor cannot be found, or whose ripgrep
# floor cannot be read at either end, is refused. A pattern that stopped
# matching would otherwise compare two empty strings and pass forever.
set -eu

cd "$(dirname "$0")/.."

PROTECTED="ops/systemd ops/logrotate ops/monitor"
FLOOR_FILE=src/Knapper.Core/Query/RipgrepVersion.cs

usage() {
    echo "usage: $0 <new-version MAJOR.MINOR.PATCH> [<ref>]" >&2
    exit 2
}

[ $# -ge 1 ] && [ $# -le 2 ] || usage
NEW=$1
REF=${2:-HEAD}

printf '%s' "$NEW" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || usage
NEW_MM=${NEW%.*}
NEW_PATCH=${NEW##*.}

# x.y.0 is a minor or major release: installed by the guided deploy, where a
# person reconciles units and dependencies. Nothing to hold it to here.
if [ "$NEW_PATCH" -eq 0 ]; then
    echo "release-rule: ${NEW} is not a patch release; nothing to check"
    exit 0
fi

refuse() {
    echo "release-rule REFUSED: $1" >&2
    exit 1
}

git rev-parse --verify --quiet "${REF}^{commit}" >/dev/null ||
    refuse "'${REF}' is not a commit"

# The nearest earlier release. --exclude drops v<NEW> itself: release.yml runs
# this with the new tag already on the commit, release.sh before it exists.
BASE=$(git describe --tags --abbrev=0 --match 'v[0-9]*' --exclude "v${NEW}" "$REF" 2>/dev/null) ||
    refuse "no earlier v* tag is reachable from ${REF}, so ${NEW} cannot be shown to be a safe patch (a shallow clone without tags looks like this too)"

BASE_VERSION=${BASE#v}
printf '%s' "$BASE_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
    refuse "the nearest earlier tag is '${BASE}', which is not vMAJOR.MINOR.PATCH"

# A patch is a patch OF something. 0.18.1 with no 0.18.x before it would be
# compared against the previous minor line, and every unit change that line
# never had would be waved through as "already released".
[ "${BASE_VERSION%.*}" = "$NEW_MM" ] ||
    refuse "${NEW} is a patch, but the nearest earlier release is ${BASE} — there is no ${NEW_MM}.x to be a patch of. Release ${NEW_MM}.0 first."

PROBLEMS=0

# Word-splitting PROTECTED is the point: three pathspecs.
# shellcheck disable=SC2086
CHANGED=$(git diff --name-only "$BASE" "$REF" -- $PROTECTED)
if [ -n "$CHANGED" ]; then
    PROBLEMS=1
    echo "release-rule: changed since ${BASE}, and a patch release may not change them:" >&2
    printf '%s\n' "$CHANGED" | sed 's/^/    /' >&2
fi

# floor <rev> → the one integer MinimumMajor is assigned at that revision.
# Runs in $(…), so it cannot refuse by itself: it prints nothing on any
# failure and the shape check below is what stops the release.
floor() {
    git show "$1:$FLOOR_FILE" 2>/dev/null |
        sed -n 's/^[[:space:]]*public const int MinimumMajor = \([0-9][0-9]*\);.*/\1/p'
}
is_int() { printf '%s' "$1" | grep -Eq '^[0-9]+$'; }

BASE_FLOOR=$(floor "$BASE")
REF_FLOOR=$(floor "$REF")
if ! is_int "$BASE_FLOOR" || ! is_int "$REF_FLOOR"; then
    refuse "could not read exactly one 'public const int MinimumMajor = N;' from ${FLOOR_FILE} at ${BASE} ('${BASE_FLOOR}') and at ${REF} ('${REF_FLOOR}'). If the constant moved, update ops/release-rule.sh with it."
fi
if [ "$REF_FLOOR" -gt "$BASE_FLOOR" ]; then
    PROBLEMS=1
    echo "release-rule: the ripgrep floor rose from ${BASE_FLOOR} to ${REF_FLOOR} since ${BASE}; a host must install the new rg before this build passes doctor." >&2
fi

if [ "$PROBLEMS" -ne 0 ]; then
    refuse "${NEW} cannot be a patch release. Cut it as a minor (ops/release.sh --minor), or take the change out."
fi

echo "release-rule: ${NEW} is a safe patch of ${BASE} (units, logrotate, monitor and the ripgrep floor unchanged)"
