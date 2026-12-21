#!/bin/sh
# Does /etc still match what shipped? Runs INSIDE CT 106, from the unpacked
# artifact:
#
#   pct exec 106 -- sh /opt/knapper/current/ops/check-installed.sh
#
# The deploy-time twin of publish.sh's coverage gate. That gate closed one half
# of this failure class at BUILD time — a file in the repo that never reaches
# the archive. This closes the other half at DEPLOY time: a file in the archive
# that never reaches /etc, or one in /etc that no longer matches the release
# just installed. Both halves are the same bug — a hand-maintained list that
# must agree with the set of files that ship, with nothing enforcing it.
#
# It shipped as an enumerated list in the runbook and was wrong the first time
# it was run for real (2026-08-13): six units ship, four were named. The two
# omissions happened to be byte-identical in that release, which is luck, not
# process. So the set is DERIVED here — from the files present in the artifact,
# never from a list anyone has to remember to update.
#
# It walks BOTH directions, and the second direction is the younger half. Going
# artifact → /etc answers "did everything this release ships get installed?".
# It cannot answer "is anything in /etc that this release does NOT ship?" —
# a unit a later release stops shipping keeps running, with no counterpart to
# compare it against and so no line in the report. Same for a `.d` drop-in
# directory, which overrides the very unit the report just called identical.
# Both were invisible here until 0.5.1, and both reported as clean, which is
# the failure mode this script exists to close, arriving from the other side.
#
# Exit codes, ordered by how much they should worry you:
#
#   0  every shipped file is installed and identical, and /etc holds nothing
#      this release does not account for — nothing to do. This is the NORMAL
#      state of a configured deployment since 0.18.0: its site values live in
#      the drop-in knapper.service.d/site.conf, which no release ships and
#      this report names without counting (it is checked for holding
#      Environment= lines only). An unattended updater can therefore treat
#      anything but 0 as "needs a person".
#   1  some installed file DIFFERS, or /etc holds something ORPHANED or an
#      override drop-in other than the site one. Read each one. Every state at
#      this level means "a human decides", not "wrong" — and nothing here is
#      ever removed for you: /etc is authoritative, and an orphan may be
#      deliberate.
#      A deployment that still keeps its site values edited INTO
#      knapper.service (every one before 0.18.0) sits here permanently: the
#      unit differs by those edits, and copying the shipped unit over them
#      reverts them all at once, silently, into a service that still starts.
#      For that state the SUMMARY at the bottom is the line to read first. It
#      reports what the line classifier recognised and what it did not — never
#      that the recognised ones are fine, which would be a safety claim resting
#      on SITE_KEYS being complete, and SITE_KEYS is deliberately allowed not
#      to be. `site-conf.sh plan` prints the drop-in that ends that state.
#   2  something shipped is NOT INSTALLED, or this script could not do its job.
#      This is the one that is never expected: a release that adds a unit
#      installs nothing by itself, and the missing unit is invisible until the
#      thing it was for does not happen.
#
# 2 outranks 1 when both occur.
#
# Deliberately NOT automatic: it reports and exits, it never copies. Reconciling
# a diff means merging this deployment's edits with the release's, and a script
# that guessed would be the exact accident the runbook's "reconcile BY HAND"
# warning exists to prevent.
set -u

# The release this copy of the script belongs to: it ships in <root>/ops/, and
# what it compares /etc against is the tree beside it. Derived, so the same
# file answers for /opt/knapper/current, for a release staged but not yet
# active (/opt/knapper/releases/<version>), and for an in-place install.
ROOT=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
SYSTEMD_DIR=/etc/systemd/system
LOGROTATE_DIR=/etc/logrotate.d

while [ $# -gt 0 ]; do
    case "$1" in
        --root) ROOT="${2:-}"; shift 2 ;;
        --systemd-dir) SYSTEMD_DIR="${2:-}"; shift 2 ;;
        --logrotate-dir) LOGROTATE_DIR="${2:-}"; shift 2 ;;
        -h|--help)
            echo "usage: check-installed.sh [--root DIR] [--systemd-dir DIR] [--logrotate-dir DIR]"
            exit 0 ;;
        *) echo "check-installed: unknown argument '$1'" >&2; exit 2 ;;
    esac
done

# A source directory that is not there means the artifact is not unpacked where
# this thinks it is — and every file would then read as "shipped: none", which
# is a clean run reporting nothing. Refuse instead.
if [ ! -d "$ROOT/ops/systemd" ]; then
    echo "check-installed: $ROOT/ops/systemd does not exist — is the artifact unpacked at $ROOT?" >&2
    exit 2
fi

DIFFERS=0
MISSING=0
ORPHANED=0
# Set when knapper.service.d/site.conf is present and well-formed.
SITE_DROPIN=0
# Files carrying at least one differing line that matched NO known site-config
# key. Only ever counts what the classifier did not recognise — never asserts
# that the recognised ones are fine. See the summary at the bottom.
UNCLASSIFIED=0

# Settings a deployment sets for itself. They belong in the site drop-in; a
# deployment that predates it has them edited into knapper.service instead,
# and this list exists to read THAT diff. Used ONLY to classify the lines of a
# diff, never to suppress one.
#
# ⚠️ This list is allowed to be incomplete, and the direction of its
# incompleteness is the whole reason it is safe: a key missing from it lands in
# "OUTSIDE known site config — read this", which is MORE reading, never less.
# It must never grow a rule that moves a line the other way. Note this is not
# the hand-maintained-list failure this script exists to close — that one is a
# list of FILES that must agree with what ships, where an omission means a file
# is never looked at. Here an omission means a line is looked at harder.
SITE_KEYS='Mcp__AllowedHosts__|Mcp__Access__|Sync__MaxAgeSeconds|Sync__MaxFileBytes|Vault__RootPath|Vault__LockDirectory|Vault__AuditLogPath|Vault__MetricsPath|Vault__CommitStampPath|Vault__ArchivedPrefixes__|Conventions__|Mcp__VaultName|Mcp__ReadOnly|Vault__HealthScanBudgetMs|Transfer__|Download__|Upload__'

# Compare one shipped file against its installed counterpart. Reports every
# file, including the identical ones: the value of this script is the claim
# "every shipped file was looked at", and a report that prints only problems
# cannot distinguish "checked, fine" from "never checked".
compare() {
    _shipped="$1"
    _installed="$2"
    # Templates pass a label naming BOTH ends: the shipped file and the
    # installed file have different names there, and "knapper-smoke.service
    # .example: identical" leaves the reader to guess which unit on the box
    # that sentence is about.
    _label="${3:-$(basename "$_shipped")}"

    if [ ! -e "$_installed" ]; then
        echo "=== $_label: NOT INSTALLED  ($_installed)"
        MISSING=$((MISSING + 1))
        return
    fi
    if diff -q "$_installed" "$_shipped" >/dev/null 2>&1; then
        echo "=== $_label: identical"
        return
    fi
    # ── Say what the diff MEANS before showing it ──────────────────────────
    #
    # The orientation is right (installed on the left, shipped on the right),
    # but `-`/`+` reads as removed/added to anyone not parsing the file
    # headers, and the expensive misreading is
    #
    #   +Environment=Mcp__AllowedHosts__0=mcp.example.com
    #     → "the new release wants this, I should apply it"
    #
    # which is how a deployment reverts its own hostname to the shipped
    # placeholder — the exact silent revert the DIFFERS state exists to
    # prevent, arriving through the report that was supposed to prevent it.
    # So the legend goes in plain language, above the diff, at the moment it is
    # most expensive to get wrong.
    echo "=== $_label: DIFFERS"
    _body=$(diff -u "$_installed" "$_shipped")
    # `tail -n +3` drops diff's own --- / +++ file headers by POSITION. Matching
    # them by prefix would also eat a removed content line beginning "-- ",
    # which renders as "--- " and is indistinguishable from a header.
    _changed=$(printf '%s\n' "$_body" | tail -n +3 | grep -E '^[-+]')
    _total=$(printf '%s\n' "$_changed" | grep -c '[^[:space:]]')
    _offsite=$(printf '%s\n' "$_changed" | grep -vE "$SITE_KEYS" | grep -c '[^[:space:]]')
    echo "    '-' = what is RUNNING here      ($_installed)"
    echo "    '+' = what this release SHIPS   ($_shipped)"
    echo "    A '+' line is NOT an instruction to apply it. /etc is authoritative for this"
    echo "    deployment's site config, and copying a shipped placeholder over a real value"
    echo "    reverts it silently into a service that still starts."
    if [ "$_offsite" -eq 0 ]; then
        echo "    → all $_total differing line(s) are known site config — expected; keep what /etc has."
    else
        # Deliberately not phrased as "merge those". On 0.5.0 this line read
        # "13 of 24" and all thirteen were COMMENTS — the correct action was
        # to merge nothing, while the naive reading (replace the block the
        # lines sit in) would have commented out the whole Access config and
        # collapsed the deployment to a single application. The count says
        # where to look; only reading them says what to do.
        echo "    → $_offsite of $_total differing line(s) are OUTSIDE known site config — that is what"
        echo "      this release changed. Review them before merging anything: they may be comments"
        echo "      only, and the rest is yours to keep."
        UNCLASSIFIED=$((UNCLASSIFIED + 1))
    fi
    printf '%s\n' "$_body"
    DIFFERS=$((DIFFERS + 1))
}

for f in "$ROOT"/ops/systemd/*.service "$ROOT"/ops/systemd/*.timer; do
    [ -f "$f" ] || continue
    compare "$f" "$SYSTEMD_DIR/$(basename "$f")"
done

# Templates (*.example) are installed BY HAND under the name minus the suffix —
# knapper-smoke.service.example → knapper-smoke.service — at §8b, and removed
# again at §9. They were excluded from this report entirely until 0.5.1, on the
# reasoning that a template has no installed counterpart and would read NOT
# INSTALLED forever. True for most of the deployment's life, and wrong exactly
# when it matters: while §8b is live, the smoke instance is the ONLY place a
# real MCP client is attached to Knapper before cutover, so its unit is the one
# gathering the evidence — and a release that changed the template said nothing.
#
# So: compare when installed, and when not installed say so as a plain fact
# with no counter behind it. NOT the MISSING state — nothing is wrong with a
# template that is not deployed, and a permanent red line is how a check stops
# being read.
for f in "$ROOT"/ops/systemd/*.example; do
    [ -f "$f" ] || continue
    _installs_as=$(basename "${f%.example}")
    if [ -e "$SYSTEMD_DIR/$_installs_as" ]; then
        compare "$f" "$SYSTEMD_DIR/$_installs_as" "$(basename "$f") → $_installs_as"
    else
        echo "=== $(basename "$f"): template, not installed as $_installs_as — nothing to compare"
    fi
done

# The logrotate drop-in is in here for the same reason the timers are in the
# runbook's diff list: it looks inert and it is not. ob holds sync.log open, so
# a drop-in that loses `copytruncate` leaves ob writing to the rotated inode
# while sync.log stays empty — and the heartbeat starves, which blocks every
# mutation.
if [ -d "$ROOT/ops/logrotate" ]; then
    for f in "$ROOT"/ops/logrotate/*; do
        [ -f "$f" ] || continue
        compare "$f" "$LOGROTATE_DIR/$(basename "$f")"
    done
fi

# ── The other direction: what is in /etc that this release does not ship? ──
#
# Everything above walks artifact → /etc, and by construction it can only ever
# report on files the release knows about. A unit a LATER release stops
# shipping keeps running under systemd with nothing left to compare it to, so
# it drops out of the report entirely — and the report still ends "every
# shipped unit is installed and identical", which is true and reads as clean.
#
# Scoped to our own names: /etc/systemd/system belongs to the host, and a
# report that listed every unrelated unit as an orphan would be noise nobody
# finishes reading. Names are NOT prescriptive about removal — /etc is
# authoritative, an orphan may be a deliberate local unit, and the decision is
# the operator's.
# knapper.service.d/ is where a deployment's own values live: site.conf, which
# no release ships. It is the one override this report expects, so it is named
# and NOT counted — but only while it is what it claims to be. Two things keep
# it honest:
#   - only site.conf. Any other file in the directory is an override nobody
#     accounted for, exactly as before.
#   - only Environment= lines. A site.conf that set ExecStart= or loosened
#     ReadWritePaths= would be a second unit hiding behind the word "site",
#     under a report that called knapper.service identical. That is counted.
# Its VALUES are not judged here — there is nothing to compare them with, and
# `site-conf.sh check` is the proof that unit + drop-in give the service the
# environment it is actually running with.
site_dropin() {
    _sd="$1"
    _seen=0
    for _sf in "$_sd"/* "$_sd"/.[!.]*; do
        [ -e "$_sf" ] || continue
        _seen=1
        _sn=$(basename "$_sf")
        if [ "$_sn" != site.conf ]; then
            echo "=== knapper.service.d/$_sn: OVERRIDE — a drop-in for knapper.service that is not"
            echo "    site.conf, shipped by no file in this release. systemd applies every *.conf here"
            echo "    on top of the unit. Site values go in site.conf; anything else is unaccounted for."
            ORPHANED=$((ORPHANED + 1))
            continue
        fi
        _other=$(awk '
            {
                line = $0
                sub(/^[ \t]+/, "", line); sub(/[ \t\r]+$/, "", line)
                if (line == "" || line ~ /^[#;]/ || line == "[Service]" || line ~ /^Environment=/) next
                printf "        line %d: %s\n", FNR, line
            }
        ' "$_sf")
        if [ -n "$_other" ]; then
            echo "=== knapper.service.d/site.conf: SITE DROP-IN HOLDS MORE THAN ENVIRONMENT —"
            echo "    it may carry Environment= lines only. These change the unit itself, under a"
            echo "    report that compares knapper.service with the release and finds it identical:"
            printf '%s\n' "$_other"
            ORPHANED=$((ORPHANED + 1))
            continue
        fi
        _envs=$(grep -cE '^[[:space:]]*Environment=' "$_sf")
        echo "=== knapper.service.d/site.conf: site drop-in — $_envs Environment= line(s), this deployment's"
        echo "    own values. Shipped by no release, by design, so there is nothing to compare it"
        echo "    with; \`site-conf.sh check\` proves unit + drop-in match the running service."
        SITE_DROPIN=1
    done
    if [ "$_seen" -eq 0 ]; then
        echo "=== knapper.service.d: empty override directory — harmless, and not the site drop-in"
        echo "    (that is knapper.service.d/site.conf)."
    fi
}

orphan_scan() {
    _dir="$1"
    _shipped_names="$2"
    shift 2
    for _prefix in "$@"; do
        for _found in "$_dir/$_prefix"*; do
            [ -e "$_found" ] || continue
            _name=$(basename "$_found")
            printf '%s\n' "$_shipped_names" | grep -Fxq "$_name" && continue
            # A `foo.service.d/` directory is not an orphan — it is an
            # OVERRIDE of a unit this report may have just called identical,
            # and systemd applies it on top. Worth its own words: "identical
            # unit + a drop-in nobody mentioned" is a config nobody has read
            # whole.
            if [ -d "$_found" ]; then
                case "$_name" in
                    knapper.service.d)
                        site_dropin "$_found"
                        continue ;;
                    *.d)
                        echo "=== $_name: OVERRIDE DIR — drop-ins here modify ${_name%.d}, and are shipped by"
                        echo "    no file in this release. systemd applies them on top of the unit above."
                        echo "    Contents: $(ls -A "$_found" 2>/dev/null | tr '\n' ' ')"
                        ORPHANED=$((ORPHANED + 1))
                        continue ;;
                esac
            fi
            echo "=== $_name: ORPHANED — installed at $_found, shipped by no file in this release."
            echo "    A unit a later release stopped shipping keeps running until someone stops it."
            echo "    This is a report, not an instruction: /etc is authoritative and it may be"
            echo "    deliberate. If it is not, systemctl disable --now it before removing the file."
            ORPHANED=$((ORPHANED + 1))
        done
    done
}

# What the release accounts for: every shipped unit, plus each template under
# the name it installs as (so §8b's live smoke unit is not called an orphan by
# the same release that ships its template).
SHIPPED_NAMES=$(
    for f in "$ROOT"/ops/systemd/*.service "$ROOT"/ops/systemd/*.timer "$ROOT"/ops/systemd/*.example; do
        [ -f "$f" ] || continue
        _b=$(basename "$f")
        printf '%s\n' "${_b%.example}"
    done
)
orphan_scan "$SYSTEMD_DIR" "$SHIPPED_NAMES" knapper obsidian-headless

if [ -d "$ROOT/ops/logrotate" ]; then
    LOGROTATE_NAMES=$(
        for f in "$ROOT"/ops/logrotate/*; do
            [ -f "$f" ] || continue
            basename "$f"
        done
    )
    orphan_scan "$LOGROTATE_DIR" "$LOGROTATE_NAMES" knapper obsidian
fi

echo
if [ "$MISSING" -ne 0 ]; then
    echo "check-installed: $MISSING shipped file(s) NOT INSTALLED, $DIFFERS differ(s)." >&2
    echo "  A shipped file with no installed counterpart is never expected: install it," >&2
    echo "  then systemctl daemon-reload." >&2
    exit 2
fi
if [ "$DIFFERS" -ne 0 ] || [ "$ORPHANED" -ne 0 ]; then
    # For a deployment that keeps its site values edited INTO knapper.service
    # (no site drop-in), exit 1 is permanent: the unit differs by those edits.
    # The exit code then cannot distinguish "the expected file" from "something
    # changed" — only this summary can, and it is the line an operator reads
    # first.
    #
    # ⚠️ It says UNCLASSIFIED, not "nothing to do", and the distinction is the
    # whole reason the exit code was left alone: "no decision needed" would be
    # a safety conclusion resting on SITE_KEYS being complete, and SITE_KEYS is
    # explicitly allowed to be incomplete. This reports what the classifier
    # recognised and what it did not. It never certifies the recognised ones.
    #
    # With a site drop-in present that reassurance is withheld altogether: the
    # unit is supposed to be AS SHIPPED, so a site value still sitting in it is
    # a half-finished migration, with the same key possibly set in two places.
    if [ "$DIFFERS" -ne 0 ] && [ "$SITE_DROPIN" -eq 1 ]; then
        echo "check-installed: $DIFFERS file(s) differ while a site drop-in is installed. With" >&2
        echo "  knapper.service.d/site.conf in place every unit is installed AS SHIPPED — site" >&2
        echo "  values go in the drop-in. Move what is left, then compare again." >&2
    elif [ "$DIFFERS" -ne 0 ] && [ "$UNCLASSIFIED" -eq 0 ] && [ "$ORPHANED" -eq 0 ]; then
        echo "check-installed: $DIFFERS file(s) differ, 0 orphaned. Nothing UNCLASSIFIED:" >&2
        echo "  every differing line matched a known site-config key, which is the expected state" >&2
        echo "  of a configured deployment — /etc holds real values where the release ships" >&2
        echo "  placeholders. Reconcile BY HAND if that ever changes." >&2
        echo "  To end this state: \`site-conf.sh plan\` prints the site drop-in that moves those" >&2
        echo "  values out of the unit, after which the unit is installed as shipped and this" >&2
        echo "  check can exit 0." >&2
    elif [ "$DIFFERS" -ne 0 ] && [ "$UNCLASSIFIED" -eq 0 ]; then
        # Same classification, but orphans are outstanding — so the reassuring
        # half is withheld. "The expected state of a configured deployment" is
        # a sentence about the whole box, and it is not true while something in
        # /etc is shipped by nothing.
        echo "check-installed: $DIFFERS file(s) differ, none with line(s) outside known site config." >&2
        echo "  See the ORPHANED/OVERRIDE finding(s) above — those are the open items." >&2
    elif [ "$DIFFERS" -ne 0 ]; then
        echo "check-installed: $DIFFERS file(s) differ, $UNCLASSIFIED with line(s) OUTSIDE known" >&2
        echo "  site config — reconcile BY HAND, then systemctl daemon-reload." >&2
        echo "  /etc carries this deployment's edits; copying the shipped file over them reverts" >&2
        echo "  every one of them silently into a service that still starts." >&2
    fi
    if [ "$ORPHANED" -ne 0 ]; then
        echo "check-installed: $ORPHANED file(s) in /etc are shipped by nothing in this release." >&2
        echo "  Reported, never removed: /etc is authoritative and an orphan may be deliberate." >&2
    fi
    exit 1
fi
echo "check-installed: every shipped unit and drop-in is installed and identical,"
echo "                 and /etc holds nothing this release does not account for"
if [ "$SITE_DROPIN" -eq 1 ]; then
    echo "                 (site values: knapper.service.d/site.conf, Environment= lines only)"
fi
