#!/bin/sh
# ops/site-conf.sh moves a deployment's site values out of knapper.service and
# into a drop-in, and then proves the move changed nothing. The failure it
# exists to prevent is silent in the worst direction: a dropped
# Vault__ArchivedPrefixes__0 or Conventions__* line leaves a service that
# starts, passes doctor and verify, and has stopped enforcing it. So what is
# tested here is the PROOF — that every way of losing or changing a value is
# refused, each beside a twin that passes.
set -u

SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/ops/site-conf.sh"
FAILURES=0
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

fail() {
    echo "   FAIL: $1" >&2
    FAILURES=$((FAILURES + 1))
}

SHIPPED_UNIT='# shipped
[Unit]
Description=x
[Service]
ExecStart=/opt/knapper/mcp/Knapper.Mcp
Environment=Vault__RootPath=/vault
Environment=Sync__MaxAgeSeconds=300
ProtectSystem=strict
[Install]
WantedBy=multi-user.target'

# A fake unpacked artifact + a fake /etc + a fake running environment.
#   new_case <name> <installed-unit-text> <running KEY=VALUE>...
new_case() {
    CASE="$TMPROOT/$1"
    ROOT="$CASE/opt"
    ETC="$CASE/etc"
    ENVIRON="$CASE/environ"
    mkdir -p "$ROOT/ops/systemd" "$ETC"
    printf '%s\n' "$SHIPPED_UNIT" > "$ROOT/ops/systemd/knapper.service"
    printf '%s\n' "$2" > "$ETC/knapper.service"
    shift 2
    # What systemd adds to every service; never a reason to fail.
    printf 'PATH=/usr/bin\0HOME=/home/knapper\0INVOCATION_ID=abc\0' > "$ENVIRON"
    for kv in "$@"; do printf '%s\0' "$kv" >> "$ENVIRON"; done
}

run() {
    "$SCRIPT" "$@" --root "$ROOT" --systemd-dir "$ETC" --environ "$ENVIRON" >"$CASE/stdout" 2>"$CASE/stderr"
    STATUS=$?
    STDOUT=$(cat "$CASE/stdout")
    STDERR=$(cat "$CASE/stderr")
}

# The two site lines every "good" case uses: one plain, one with spaces.
SITE_A='Environment=Mcp__VaultName=Notes'
SITE_B='Environment="Conventions__Style=terse lists, no prose"'
INSTALLED_GOOD="# installed, comments differ from shipped — that is fine
[Unit]
Description=x
[Service]
ExecStart=/opt/knapper/mcp/Knapper.Mcp
Environment=Vault__RootPath=/vault
$SITE_A
Environment=Sync__MaxAgeSeconds=300
$SITE_B
ProtectSystem=strict
[Install]
WantedBy=multi-user.target"
RUNNING_GOOD='Vault__RootPath=/vault|Sync__MaxAgeSeconds=300|Mcp__VaultName=Notes|Conventions__Style=terse lists, no prose'

good_case() {
    _name=$1
    _old_ifs=$IFS; IFS='|'
    # shellcheck disable=SC2086
    new_case "$_name" "$INSTALLED_GOOD" $RUNNING_GOOD
    IFS=$_old_ifs
}

# ───────────────────────────── plan ─────────────────────────────

# ---- 1. the plain migration ----------------------------------------------
good_case plan_good
before=$(ls -R "$ETC")
run plan
[ "$STATUS" -eq 0 ] || fail "plan on a clean deployment exited $STATUS, expected 0: $STDERR"
printf '%s\n' "$STDOUT" | grep -Fxq "$SITE_A" || fail "plan dropped the plain site line"
# The quoting must survive verbatim: unquoted, systemd reads four assignments.
printf '%s\n' "$STDOUT" | grep -Fxq "$SITE_B" || fail "plan did not carry the quoted line verbatim"
printf '%s\n' "$STDOUT" | grep -Fxq '[Service]' || fail "plan output has no [Service] header"
[ "$(printf '%s\n' "$STDOUT" | grep -c '^Environment=')" -eq 2 ] || fail "plan emitted the wrong number of lines: $STDOUT"
# A value the release already ships is NOT site config, and repeating it in
# the drop-in would pin it against the next release that changes it.
printf '%s\n' "$STDOUT" | grep -q 'Vault__RootPath\|Sync__MaxAgeSeconds' && fail "plan copied a shipped default into the drop-in"
printf '%s' "$STDERR" | grep -q "reproduces the RUNNING service's environment: yes" || fail "plan did not prove the result against the running service: $STDERR"
# plan WRITES NOTHING. It runs on a production host before anyone has decided.
[ "$(ls -R "$ETC")" = "$before" ] || fail "plan changed the systemd directory"

# ---- 2. plan's output, installed, passes check ---------------------------
mkdir "$ETC/knapper.service.d"
printf '%s\n' "$STDOUT" > "$ETC/knapper.service.d/site.conf"
cp "$ROOT/ops/systemd/knapper.service" "$ETC/knapper.service"
run check
[ "$STATUS" -eq 0 ] || fail "check on plan's own output exited $STATUS, expected 0: $STDOUT $STDERR"
printf '%s' "$STDOUT" | grep -q 'a restart changes nothing' || fail "check did not state the conclusion"

# ---- 3. a site value that OVERRIDES a shipped default --------------------
# The drop-in is applied after the unit, so repeating the key is how it wins.
good_case plan_override
sed 's/^Environment=Sync__MaxAgeSeconds=300$/Environment=Sync__MaxAgeSeconds=900/' "$ETC/knapper.service" > "$ETC/k" && mv "$ETC/k" "$ETC/knapper.service"
printf 'PATH=/usr/bin\0Vault__RootPath=/vault\0Sync__MaxAgeSeconds=900\0Mcp__VaultName=Notes\0Conventions__Style=terse lists, no prose\0' > "$ENVIRON"
run plan
[ "$STATUS" -eq 0 ] || fail "plan with an overridden default exited $STATUS, expected 0: $STDERR"
printf '%s\n' "$STDOUT" | grep -Fxq 'Environment=Sync__MaxAgeSeconds=900' || fail "plan lost a site override of a shipped default"

# ---- 4. the same key twice in the installed unit: the LAST one counts ----
good_case plan_duplicate
printf '%s\n' 'Environment=Mcp__VaultName=Old' "$(cat "$ETC/knapper.service")" > "$ETC/k"
# (the unit's own [Unit] header no longer leads the file; systemd would mind,
# this parser does not, and the point is only the ordering of the two lines)
mv "$ETC/k" "$ETC/knapper.service"
run plan
[ "$STATUS" -eq 0 ] || fail "plan with a duplicated key exited $STATUS, expected 0: $STDERR"
printf '%s\n' "$STDOUT" | grep -Fxq 'Environment=Mcp__VaultName=Notes' || fail "plan did not keep the last assignment of a duplicated key"
printf '%s\n' "$STDOUT" | grep -q 'VaultName=Old' && fail "plan kept an assignment systemd would have overridden"

# ---- 5. differences a drop-in cannot carry are refused -------------------
good_case plan_directive
sed 's/^ProtectSystem=strict$/ProtectSystem=full/' "$ETC/knapper.service" > "$ETC/k" && mv "$ETC/k" "$ETC/knapper.service"
run plan
[ "$STATUS" -eq 1 ] || fail "plan with a hand-edited directive exited $STATUS, expected 1"
printf '%s' "$STDERR" | grep -q 'ProtectSystem=full' || fail "plan did not show the directive that differs"
[ -z "$STDOUT" ] || fail "plan printed a drop-in it had just refused to stand behind"

# A shipped setting this deployment switched OFF: installing the shipped unit
# turns it back on, and an Environment= drop-in cannot take it away.
good_case plan_removed
grep -v 'Sync__MaxAgeSeconds' "$ETC/knapper.service" > "$ETC/k" && mv "$ETC/k" "$ETC/knapper.service"
run plan
[ "$STATUS" -eq 1 ] || fail "plan with a removed shipped key exited $STATUS, expected 1"
printf '%s' "$STDERR" | grep -q 'Sync__MaxAgeSeconds' || fail "plan did not name the key the deployment removed"
[ -z "$STDOUT" ] || fail "plan printed a drop-in despite a removed shipped key"

# ---- 6. line shapes it will not guess about → exit 2, line shown ---------
for odd in 'Environment=A__B=1 C__D=2' 'Environment="A__B=say \"hi\""' 'Environment=A__B=one\' 'Environment=' 'Environment="A__B=1" "C__D=2"'; do
    good_case plan_odd
    printf '%s\n' "$odd" >> "$ETC/knapper.service"
    run plan
    [ "$STATUS" -eq 2 ] || fail "plan with the line [$odd] exited $STATUS, expected 2"
    [ -z "$STDOUT" ] || fail "plan printed a drop-in despite the line [$odd]"
    printf '%s' "$STDERR" | grep -q 'line [0-9]' || fail "plan did not say which line it refused: [$odd]"
done

# ---- 7. the running service disagrees with the installed unit ------------
# The unit was edited after the service started (or never reloaded). Files
# that agree with each other prove nothing about what is running.
good_case plan_stale
printf 'PATH=/usr/bin\0Vault__RootPath=/vault\0Sync__MaxAgeSeconds=300\0Mcp__VaultName=Notes\0' > "$ENVIRON"
run plan
[ "$STATUS" -eq 1 ] || fail "plan against a service missing a value exited $STATUS, expected 1"
printf '%s' "$STDERR" | grep -q 'Conventions__Style' || fail "plan did not name the value the running service lacks"

# ---- 8. wrong state, missing files ---------------------------------------
good_case plan_already
mkdir "$ETC/knapper.service.d"; echo '[Service]' > "$ETC/knapper.service.d/site.conf"
run plan
[ "$STATUS" -eq 2 ] || fail "plan with a drop-in already present exited $STATUS, expected 2"

good_case plan_no_artifact
rm -rf "$ROOT/ops"
run plan
[ "$STATUS" -eq 2 ] || fail "plan with no unpacked artifact exited $STATUS, expected 2"

good_case plan_no_unit
rm "$ETC/knapper.service"
run plan
[ "$STATUS" -eq 2 ] || fail "plan with no installed unit exited $STATUS, expected 2"

# ───────────────────────────── check ────────────────────────────

# migrated <name> — the good deployment, already migrated.
migrated() {
    good_case "$1"
    cp "$ROOT/ops/systemd/knapper.service" "$ETC/knapper.service"
    mkdir "$ETC/knapper.service.d"
    printf '[Service]\n%s\n%s\n' "$SITE_A" "$SITE_B" > "$ETC/knapper.service.d/site.conf"
}

# ---- 9. the migrated deployment ------------------------------------------
migrated check_good
run check
[ "$STATUS" -eq 0 ] || fail "check on a migrated deployment exited $STATUS, expected 0: $STDOUT $STDERR"

# ---- 10. a DROPPED line — the failure the whole script is for -----------
migrated check_dropped
printf '[Service]\n%s\n' "$SITE_A" > "$ETC/knapper.service.d/site.conf"
run check
[ "$STATUS" -eq 1 ] || fail "check with a site line dropped exited $STATUS, expected 1"
printf '%s' "$STDERR" | grep -q 'Conventions__Style' || fail "check did not name the dropped setting"

# ---- 11. a CHANGED value — named, and the value itself not printed -------
migrated check_changed
printf '[Service]\nEnvironment=Mcp__VaultName=SomethingElse\n%s\n' "$SITE_B" > "$ETC/knapper.service.d/site.conf"
run check
[ "$STATUS" -eq 1 ] || fail "check with a changed value exited $STATUS, expected 1"
printf '%s' "$STDERR" | grep -q 'Mcp__VaultName' || fail "check did not name the changed setting"
printf '%s%s' "$STDOUT" "$STDERR" | grep -q 'SomethingElse\|=Notes' && fail "check printed a setting's VALUE — names only, the report gets pasted places"

# ---- 12. an ADDED line the service does not have yet ---------------------
# Not an error in intent (a knob just added), but not "a restart changes
# nothing" either, and that sentence is the one this command exists to say.
migrated check_added
printf 'Environment=Download__Enabled=true\n' >> "$ETC/knapper.service.d/site.conf"
run check
[ "$STATUS" -eq 1 ] || fail "check with a not-yet-running setting exited $STATUS, expected 1"
printf '%s' "$STDERR" | grep -q 'Download__Enabled' || fail "check did not name the setting the service lacks"

# ---- 13. the unit must be AS SHIPPED -------------------------------------
migrated check_unit_edited
printf '# a local note\n' >> "$ETC/knapper.service"
run check
[ "$STATUS" -eq 1 ] || fail "check with an edited unit exited $STATUS, expected 1"
printf '%s' "$STDOUT" | grep -q 'differs from the shipped unit' || fail "check did not say the unit differs"

# ---- 14. the drop-in holds environment only ------------------------------
migrated check_directive
printf 'ReadWritePaths=/etc\n' >> "$ETC/knapper.service.d/site.conf"
run check
[ "$STATUS" -eq 1 ] || fail "check with a non-Environment line in the drop-in exited $STATUS, expected 1"
printf '%s' "$STDOUT" | grep -q 'ReadWritePaths=/etc' || fail "check did not show the non-Environment line"

# ---- 15. nothing running to compare against is NOT a pass ---------------
migrated check_not_running
: > "$ENVIRON"
run check
[ "$STATUS" -eq 1 ] || fail "check with no running environment exited $STATUS, expected 1"
printf '%s' "$STDOUT" | grep -q 'nothing to compare against' || fail "check did not say it had nothing to compare against"

# ---- 16. wrong state, usage ---------------------------------------------
good_case check_unmigrated
run check
[ "$STATUS" -eq 2 ] || fail "check with no drop-in exited $STATUS, expected 2"
printf '%s' "$STDERR" | grep -q 'site-conf.sh plan' || fail "check with no drop-in did not point at plan"

"$SCRIPT" >/dev/null 2>&1; [ $? -eq 2 ] || fail "no mode did not exit 2"
"$SCRIPT" apply >/dev/null 2>&1; [ $? -eq 2 ] || fail "an unknown mode did not exit 2"

# ---- 17. the real shipped unit parses ------------------------------------
# Every Environment= line in the unit this repository ships must be in a shape
# the script reads; otherwise the first real `plan` stops at exit 2.
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CASE="$TMPROOT/real"; ROOT="$CASE/opt"; ETC="$CASE/etc"; ENVIRON="$CASE/environ"
mkdir -p "$ROOT/ops/systemd" "$ETC"
cp "$REPO/ops/systemd/knapper.service" "$ROOT/ops/systemd/knapper.service"
{ cat "$REPO/ops/systemd/knapper.service"; echo 'Environment=Mcp__VaultName=Notes'; } > "$ETC/knapper.service"
sed -n 's/^Environment=//p' "$ETC/knapper.service" | tr '\n' '\0' > "$ENVIRON"
run plan
[ "$STATUS" -eq 0 ] || fail "plan against the real shipped unit exited $STATUS, expected 0: $STDERR"
[ "$(printf '%s\n' "$STDOUT" | grep -c '^Environment=')" -eq 1 ] || fail "plan against the real shipped unit moved the wrong lines: $STDOUT"

if [ "$FAILURES" -ne 0 ]; then
    echo "site-conf: $FAILURES assertion(s) failed" >&2
    exit 1
fi
exit 0
