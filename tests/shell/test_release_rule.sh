#!/bin/sh
# ops/release-rule.sh decides whether a version may be cut as a PATCH — the
# kind of release a host takes unattended. If it passes something it should
# refuse, nothing else notices: the release publishes, the host's updater
# either stops (the good case) or installs binaries over units that no longer
# match them.
#
# Every case runs the REAL script inside a throwaway git repository, because
# the script's whole job is reading tags and diffs. Each refusal is paired
# with a passing twin, so a script that refused everything would fail too.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FAILURES=0

fail() {
    echo "   FAIL: $1" >&2
    FAILURES=$((FAILURES + 1))
}

command -v git >/dev/null 2>&1 || { echo "   SKIP: git is not installed"; exit 0; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/knapper-release-rule.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# The developer's own git configuration (signing, hooks, templates) must not
# reach the fixture: a commit that asks for a GPG passphrase hangs the suite.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

FLOOR=src/Knapper.Core/Query/RipgrepVersion.cs
N=0

# new_repo → a fresh repository at $REPO holding the real script, one unit,
# one logrotate file, one monitor script and a floor of 15, tagged v0.2.0.
new_repo() {
    N=$((N + 1))
    REPO="$WORK/repo$N"
    mkdir -p "$REPO/ops/systemd" "$REPO/ops/logrotate" "$REPO/ops/monitor" "$REPO/$(dirname "$FLOOR")" "$REPO/src/app"
    cp "$ROOT/ops/release-rule.sh" "$REPO/ops/release-rule.sh"
    printf '# a unit\n[Service]\nExecStart=/bin/true\n' > "$REPO/ops/systemd/knapper.service"
    printf '/var/log/x { weekly }\n' > "$REPO/ops/logrotate/knapper-sync-log"
    printf '#!/bin/sh\nexit 0\n' > "$REPO/ops/monitor/knapper-monitor.sh"
    printf 'public static class RipgrepVersion\n{\n    public const int MinimumMajor = 15;\n}\n' > "$REPO/$FLOOR"
    echo one > "$REPO/src/app/code.cs"
    git -C "$REPO" init -q -b main
    git -C "$REPO" add -A
    git -C "$REPO" commit -q -m initial
    git -C "$REPO" tag -a v0.2.0 -m "0.2.0"
}

commit() {
    git -C "$REPO" add -A
    git -C "$REPO" commit -q -m "$1"
}

# expect <label> <want-exit> <want-in-output|-> <version> [<ref>]
expect() {
    label=$1 want=$2 needle=$3
    shift 3
    out=$(sh "$REPO/ops/release-rule.sh" "$@" 2>&1)
    got=$?
    if [ "$got" -ne "$want" ]; then
        fail "$label: exit $got, wanted $want. Output: $out"
        return
    fi
    if [ "$needle" != "-" ] && ! printf '%s' "$out" | grep -Fq -- "$needle"; then
        fail "$label: output does not mention '$needle'. Output: $out"
    fi
}

# --- the plain cases ---------------------------------------------------------
new_repo
echo two > "$REPO/src/app/code.cs"; commit "code only"
expect "patch with only code changed" 0 "safe patch of v0.2.0" 0.2.1

new_repo
printf '# a unit, better described\n[Service]\nExecStart=/bin/true\n' > "$REPO/ops/systemd/knapper.service"
commit "comment-only unit change"
expect "patch with a COMMENT-ONLY unit change" 1 "ops/systemd/knapper.service" 0.2.1
expect "the same change as a minor" 0 "not a patch release" 0.3.0

new_repo
printf '/var/log/x { daily }\n' > "$REPO/ops/logrotate/knapper-sync-log"; commit "logrotate"
expect "patch with a logrotate change" 1 "ops/logrotate/knapper-sync-log" 0.2.1

new_repo
printf '#!/bin/sh\nexit 1\n' > "$REPO/ops/monitor/knapper-monitor.sh"; commit "monitor"
expect "patch with a monitor change" 1 "ops/monitor/knapper-monitor.sh" 0.2.1

new_repo
echo new > "$REPO/ops/systemd/knapper-extra.timer"; commit "new unit"
expect "patch that ADDS a unit" 1 "ops/systemd/knapper-extra.timer" 0.2.1

new_repo
git -C "$REPO" rm -q ops/monitor/knapper-monitor.sh; commit "remove monitor"
expect "patch that REMOVES a protected file" 1 "ops/monitor/knapper-monitor.sh" 0.2.1

# A sibling of the protected directories is not protected: the pathspecs must
# not have widened to all of ops/.
new_repo
echo x > "$REPO/ops/deploy.sh"; commit "another ops script"
expect "patch that changes ops/ outside the three directories" 0 "safe patch" 0.2.1

# --- the ripgrep floor -------------------------------------------------------
new_repo
sed 's/MinimumMajor = 15/MinimumMajor = 16/' "$REPO/$FLOOR" > "$REPO/$FLOOR.new" && mv "$REPO/$FLOOR.new" "$REPO/$FLOOR"
commit "raise the floor"
expect "patch that raises the ripgrep floor" 1 "rose from 15 to 16" 0.2.1
expect "the raised floor as a minor" 0 "not a patch release" 0.3.0

new_repo
sed 's/MinimumMajor = 15/MinimumMajor = 14/' "$REPO/$FLOOR" > "$REPO/$FLOOR.new" && mv "$REPO/$FLOOR.new" "$REPO/$FLOOR"
commit "lower the floor"
expect "patch that LOWERS the floor (no host needs anything)" 0 "safe patch" 0.2.1

# The constant renamed or moved: the script must refuse, not compare two
# empty strings and pass.
new_repo
sed 's/MinimumMajor/OldestMajor/' "$REPO/$FLOOR" > "$REPO/$FLOOR.new" && mv "$REPO/$FLOOR.new" "$REPO/$FLOOR"
commit "rename the constant"
expect "floor constant no longer readable" 1 "could not read" 0.2.1

new_repo
git -C "$REPO" rm -q "$FLOOR"; commit "delete the floor file"
expect "floor file gone" 1 "could not read" 0.2.1

# --- which release it compares against ---------------------------------------
# v0.2.1 already shipped a unit change (the rule was broken once). That must
# not block 0.2.2 forever: the comparison is against the NEAREST release.
new_repo
echo changed >> "$REPO/ops/systemd/knapper.service"; commit "unit change"
git -C "$REPO" tag -a v0.2.1 -m "0.2.1"
echo three > "$REPO/src/app/code.cs"; commit "code only"
expect "patch after an earlier bad patch" 0 "safe patch of v0.2.1" 0.2.2

# release.yml runs this with the new tag ALREADY on the commit. Without
# --exclude the nearest tag is the release itself, the diff is empty, and
# every release passes.
new_repo
echo changed >> "$REPO/ops/systemd/knapper.service"; commit "unit change"
git -C "$REPO" tag -a v0.2.1 -m "0.2.1"
expect "tag already on the commit, unit changed" 1 "ops/systemd/knapper.service" 0.2.1
new_repo
echo two > "$REPO/src/app/code.cs"; commit "code only"
git -C "$REPO" tag -a v0.2.1 -m "0.2.1"
expect "tag already on the commit, code only" 0 "safe patch of v0.2.0" 0.2.1

# A lightweight tag is still a release boundary.
new_repo
echo two > "$REPO/src/app/code.cs"; commit "code"
git -C "$REPO" tag v0.2.1
echo changed >> "$REPO/ops/logrotate/knapper-sync-log"; commit "logrotate"
expect "lightweight predecessor tag" 1 "since v0.2.1" 0.2.2

# An explicit ref, not HEAD.
new_repo
echo two > "$REPO/src/app/code.cs"; commit "code only"
GOOD=$(git -C "$REPO" rev-parse HEAD)
echo changed >> "$REPO/ops/systemd/knapper.service"; commit "unit change"
expect "explicit ref before the unit change" 0 "safe patch" 0.2.1 "$GOOD"
expect "HEAD after the unit change" 1 "ops/systemd/knapper.service" 0.2.1

# --- fail closed -------------------------------------------------------------
new_repo
git -C "$REPO" tag -d v0.2.0 >/dev/null
expect "patch with no earlier tag" 1 "no earlier v* tag" 0.2.1

# 0.3.1 with no 0.3.0: there is no 0.3.x to be a patch of.
new_repo
echo two > "$REPO/src/app/code.cs"; commit "code only"
expect "patch of a minor line that was never released" 1 "Release 0.3.0 first" 0.3.1

new_repo
expect "ref that is not a commit" 1 "is not a commit" 0.2.1 no-such-ref

# --- usage -------------------------------------------------------------------
new_repo
expect "no arguments" 2 "usage:"
expect "version with a v prefix" 2 "usage:" v0.2.1
expect "two-part version" 2 "usage:" 0.2
expect "too many arguments" 2 "usage:" 0.2.1 HEAD extra

# --- the callers -------------------------------------------------------------
# The script only works if something runs it. Both release paths must: the
# bump (so a mistake is caught before the commit and the tag exist) and the
# tag workflow (so a hand-cut tag is held to the same rule).
grep -q 'ops/release-rule.sh' "$ROOT/ops/release.sh" ||
    fail "ops/release.sh no longer runs ops/release-rule.sh"
grep -q 'ops/release-rule.sh' "$ROOT/.github/workflows/release.yml" ||
    fail ".github/workflows/release.yml no longer runs ops/release-rule.sh"

# And the real repository must still be readable by it: the floor constant is
# matched by shape, so a reformat of RipgrepVersion.cs would otherwise surface
# only when the next patch release is refused.
real_floor=$(sed -n 's/^[[:space:]]*public const int MinimumMajor = \([0-9][0-9]*\);.*/\1/p' "$ROOT/$FLOOR")
printf '%s' "$real_floor" | grep -Eq '^[0-9]+$' ||
    fail "$FLOOR no longer holds exactly one 'public const int MinimumMajor = N;' line (found '$real_floor')"

[ "$FAILURES" -eq 0 ]
