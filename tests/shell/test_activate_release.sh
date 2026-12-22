#!/bin/sh
# ops/activate-release.sh moves <base>/current between unpacked releases. It
# is the whole of "switch version" and of "roll back", and it will be run by
# an unattended updater, so what is pinned here is what it must never do:
# activate something that cannot run, replace something that is not its own
# link, lose the way back, or touch anything but the two links.
set -u

SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/ops/activate-release.sh"
FAILURES=0
TMPROOT=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMPROOT"' EXIT

fail() {
    echo "   FAIL: $1" >&2
    FAILURES=$((FAILURES + 1))
}

A=1.2.3+g0123456
B=1.2.4+gabcdef0
C=1.3.0+g7777777

# release <base> <version> — an unpacked release that can run.
release() {
    _d="$1/releases/$2"
    mkdir -p "$_d/mcp" "$_d/cli" "$_d/ops/systemd"
    printf '#!/bin/sh\n' > "$_d/mcp/Knapper.Mcp"; chmod +x "$_d/mcp/Knapper.Mcp"
    printf '#!/bin/sh\n' > "$_d/cli/knapper";     chmod +x "$_d/cli/knapper"
    : > "$_d/ops/systemd/knapper.service"
    cp "$SCRIPT" "$_d/ops/activate-release.sh"
}
new_base() {
    BASE="$TMPROOT/$1"
    mkdir -p "$BASE/releases"
}
run() {
    OUT=$("$SCRIPT" --base "$BASE" "$@" 2>&1); STATUS=$?
}
link() { readlink "$BASE/$1" 2>/dev/null || echo "(none)"; }
# Everything under the base except the two links — must never change.
snapshot() { (cd "$BASE" && find . ! -name current ! -name previous | sort | xargs ls -ld 2>/dev/null | awk '{print $1, $NF}'); }

# ---- 1. first activation: current set, no previous invented --------------
new_base first; release "$BASE" "$A"
before=$(snapshot)
run "$A"
[ "$STATUS" -eq 0 ] || fail "first activation exited $STATUS: $OUT"
[ "$(link current)" = "releases/$A" ] || fail "current is '$(link current)', expected releases/$A"
[ "$(link previous)" = "(none)" ] || fail "a first activation recorded a previous: $(link previous)"
[ "$(snapshot)" = "$before" ] || fail "activation changed something other than the links"
# The link is RELATIVE: the base can be moved, or mounted elsewhere, intact.
case "$(link current)" in /*) fail "current is an absolute link" ;; esac

# ---- 2. upgrade: current moves, previous is what it left ------------------
release "$BASE" "$B"
run "$B"
[ "$STATUS" -eq 0 ] || fail "upgrade exited $STATUS: $OUT"
[ "$(link current)" = "releases/$B" ] || fail "current did not move to $B: $(link current)"
[ "$(link previous)" = "releases/$A" ] || fail "previous is '$(link previous)', expected releases/$A"
# The new link did not land INSIDE the old release's directory (what a plain
# `mv newlink current` does when current resolves to a directory).
[ -z "$(find "$BASE/releases" -type l)" ] || fail "a link was created inside releases/: $(find "$BASE/releases" -type l)"
[ -x "$BASE/current/mcp/Knapper.Mcp" ] || fail "current does not resolve to a runnable release"

# ---- 3. rollback, and rollback of the rollback ----------------------------
run --previous
[ "$STATUS" -eq 0 ] || fail "--previous exited $STATUS: $OUT"
[ "$(link current)" = "releases/$A" ] || fail "--previous did not return to $A: $(link current)"
[ "$(link previous)" = "releases/$B" ] || fail "after a rollback, previous must be the release just left ($B): $(link previous)"
run --previous
[ "$(link current)" = "releases/$B" ] || fail "a second --previous did not roll forward again: $(link current)"

# ---- 4. re-activating the current release changes nothing -----------------
run "$B"
[ "$STATUS" -eq 0 ] || fail "re-activation exited $STATUS: $OUT"
case "$OUT" in *"already current"*) ;; *) fail "re-activation did not say so: $OUT" ;; esac
# previous must NOT become the current release: that would erase the rollback.
[ "$(link previous)" = "releases/$A" ] || fail "re-activation overwrote previous: $(link previous)"

# ---- 5. --show ------------------------------------------------------------
run --show
[ "$STATUS" -eq 0 ] || fail "--show exited $STATUS"
case "$OUT" in *"current   $B"*"previous  $A"*) ;; *) fail "--show output: $OUT" ;; esac

# ---- 6. a release that cannot run is refused, and nothing moves -----------
refused() { # refused <what> <fragment> <args...>
    _what=$1; _frag=$2; shift 2
    _c=$(link current); _p=$(link previous)
    run "$@"
    [ "$STATUS" -eq 1 ] || fail "$_what exited $STATUS, expected 1: $OUT"
    case "$OUT" in *"$_frag"*) ;; *) fail "$_what was refused without saying why ('$_frag'): $OUT" ;; esac
    [ "$(link current)" = "$_c" ] && [ "$(link previous)" = "$_p" ] || fail "$_what moved a link"
}
refused "a version with no directory" "no directory" "$C"
release "$BASE" "$C"; rm "$BASE/releases/$C/mcp/Knapper.Mcp"
refused "a release with no server binary" "Knapper.Mcp" "$C"
release "$BASE" "$C"; chmod -x "$BASE/releases/$C/cli/knapper"
refused "a release whose CLI is not executable" "cli/knapper" "$C"
release "$BASE" "$C"; rm "$BASE/releases/$C/ops/systemd/knapper.service"
refused "a release with no unit files" "knapper.service" "$C"
# Names that are not versions never reach a path.
mkdir -p "$BASE/releases/evil"
for bad in '../releases/'"$A" 'evil' '1.2.3+g0123456.dirty' '1.2' "$A/../$B" ''; do
    refused "the name '$bad'" "not a release version" "$bad"
done

# ---- 7. something that is not this script's link is never replaced --------
# An in-place install has a real directory tree at the base; a hand-made link
# may point anywhere. Neither is silently taken over.
new_base foreign_dir; release "$BASE" "$A"; mkdir "$BASE/current"
run "$A"
[ "$STATUS" -eq 1 ] || fail "a DIRECTORY named current was replaced (exit $STATUS)"
[ -d "$BASE/current" ] && [ ! -L "$BASE/current" ] || fail "the directory named current is gone"
new_base foreign_link; release "$BASE" "$A"; ln -s /somewhere/else "$BASE/current"
run "$A"
[ "$STATUS" -eq 1 ] || fail "a foreign link named current was replaced (exit $STATUS)"
[ "$(link current)" = "/somewhere/else" ] || fail "the foreign link was changed: $(link current)"
run --show
[ "$STATUS" -eq 1 ] || fail "--show did not flag a foreign current (exit $STATUS)"

# ---- 8. no previous → --previous refuses ----------------------------------
new_base noprev; release "$BASE" "$A"; run "$A"
run --previous
[ "$STATUS" -eq 1 ] || fail "--previous with nothing recorded exited $STATUS"
[ "$(link current)" = "releases/$A" ] || fail "--previous with nothing recorded moved current"
# A previous whose directory has since been pruned is refused like any
# incomplete release — current stays where it is.
release "$BASE" "$B"; run "$B"; rm -rf "$BASE/releases/$A"
run --previous
[ "$STATUS" -eq 1 ] || fail "--previous to a pruned release exited $STATUS"
[ "$(link current)" = "releases/$B" ] || fail "--previous to a pruned release moved current"

# ---- 9. the base is found from the script's own location ------------------
# No --base: run the copy inside a release, directly and through `current`.
new_base selfloc; release "$BASE" "$A"; release "$BASE" "$B"
OUT=$(sh "$BASE/releases/$A/ops/activate-release.sh" "$A" 2>&1) || fail "self-located activation failed: $OUT"
[ "$(link current)" = "releases/$A" ] || fail "self-located activation set '$(link current)'"
OUT=$(sh "$BASE/current/ops/activate-release.sh" "$B" 2>&1) || fail "activation through current/ failed: $OUT"
[ "$(link current)" = "releases/$B" ] || fail "activation through current/ set '$(link current)'"
[ "$(link previous)" = "releases/$A" ] || fail "activation through current/ lost previous"

# ---- 10. usage ------------------------------------------------------------
new_base usage; release "$BASE" "$A"
for args in "" "--show --previous" "$A $B" "--nonsense"; do
    # shellcheck disable=SC2086
    "$SCRIPT" --base "$BASE" $args >/dev/null 2>&1
    [ $? -eq 2 ] || fail "arguments [$args] did not exit 2"
done
"$SCRIPT" --base "$TMPROOT/absent" "$A" >/dev/null 2>&1
[ $? -eq 1 ] || fail "a base with no releases/ did not exit 1"

# ---- 11. it restarts nothing ----------------------------------------------
# The caller owns the restart. A switch that restarted could not stage one.
grep -nE '^[^#]*\b(systemctl|service|kill|pkill)\b' "$SCRIPT" | grep -v 'echo ' \
    && fail "activate-release.sh runs a service command — it must only move links"

# ---- 12. the shipped units run from current/ ------------------------------
# The layout only works if every unit names <base>/current/…; one left on the
# old in-place path keeps running a release that is no longer being updated.
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
stale=$(grep -nE '^(ExecStart|WorkingDirectory)=/opt/knapper/' "$REPO"/ops/systemd/*.service "$REPO"/ops/systemd/*.example \
    | grep -v '=/opt/knapper/current/' || true)
[ -z "$stale" ] || fail "a shipped unit does not run from /opt/knapper/current: $stale"

# ---- --expect-current: switch only from the release the caller looked at ----
new_base cas; release "$BASE" "$A"; release "$BASE" "$B"; release "$BASE" "$C"
run "$A"
run --expect-current "$A" "$B"
[ "$STATUS" -eq 0 ] || fail "--expect-current with the right release exited $STATUS: $OUT"
[ "$(link current)" = "releases/$B" ] && [ "$(link previous)" = "releases/$A" ] || fail "--expect-current with the right release did not switch"
run --expect-current "$A" "$C"
[ "$STATUS" -eq 1 ] || fail "--expect-current with a stale release exited $STATUS, expected 1"
case "$OUT" in *"not $A"*) ;; *) fail "a stale --expect-current did not say what it found: $OUT" ;; esac
[ "$(link current)" = "releases/$B" ] && [ "$(link previous)" = "releases/$A" ] || fail "a refused --expect-current moved a link"
run --expect-current "$A" --previous
[ "$STATUS" -eq 1 ] || fail "--expect-current is not honoured with --previous"
[ "$(link current)" = "releases/$B" ] || fail "a refused --previous moved current"
run --expect-current
[ "$STATUS" -eq 2 ] || fail "--expect-current without a value exited $STATUS, expected 2"

# ---- a switch whose rollback cannot be recorded is undone -------------------
new_base norec; release "$BASE" "$A"; release "$BASE" "$B"; release "$BASE" "$C"
run "$A"; run "$B"
STUB="$TMPROOT/stub-ln"; mkdir -p "$STUB"
cat > "$STUB/ln" <<'EOF'
#!/bin/sh
case "$*" in *previous.switch*) exit 1 ;; esac
exec /bin/ln "$@"
EOF
chmod +x "$STUB/ln"
_path=$PATH; PATH="$STUB:$PATH"; export PATH
run "$C"
PATH=$_path; export PATH
[ "$STATUS" -eq 1 ] || fail "a switch that could not record previous exited $STATUS, expected 1: $OUT"
[ "$(link current)" = "releases/$B" ] || fail "a switch that could not record previous was left in place: current=$(link current)"
[ "$(link previous)" = "releases/$A" ] || fail "a switch that could not record previous changed previous: $(link previous)"
case "$OUT" in *"put back"*) ;; *) fail "the undone switch did not say so: $OUT" ;; esac
run --previous
[ "$(link current)" = "releases/$A" ] || fail "after an undone switch, --previous does not lead to the recorded rollback"

# ---- the guided deploy uses both guards against the unattended updater -------
DEPLOY="$(dirname "$SCRIPT")/deploy.sh"
grep -q 'activate-release.sh --expect-current \$CUR_VER \$NEW_VER' "$DEPLOY" \
    || fail "deploy.sh switches with --expect-current: it does not pass the release it started from"
grep -q 'test ! -e /var/lib/knapper-update/applying' "$DEPLOY" \
    || fail "deploy.sh does not check for an unattended update that is mid-install before it switches"

if [ "$FAILURES" -ne 0 ]; then
    echo "activate-release: $FAILURES assertion(s) failed" >&2
    exit 1
fi
exit 0
