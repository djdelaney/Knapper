#!/bin/sh
# Site configuration for knapper.service lives in a drop-in:
#
#   /etc/systemd/system/knapper.service.d/site.conf
#
# and the unit itself is installed exactly as shipped. This script is for the
# two moments that arrangement needs proof. Runs INSIDE the service host, from
# the unpacked artifact, and WRITES NOTHING in either mode.
#
#   sh /opt/knapper/current/ops/site-conf.sh plan  > /root/site.conf.proposed
#   sh /opt/knapper/current/ops/site-conf.sh check
#
# plan   For a deployment whose site values are still edited INTO
#        /etc/systemd/system/knapper.service (every deployment before 0.18.0).
#        Prints, on stdout, the site.conf that — together with the shipped
#        unit — gives the service exactly the environment the installed unit
#        gives it today. The report goes to stderr, so stdout can be
#        redirected straight to a file.
#
# check  For a deployment that has the drop-in. Proves three things: the
#        installed unit is byte-identical to the shipped one, the drop-in
#        holds nothing but single-assignment Environment= lines, and unit +
#        drop-in reproduce the environment the RUNNING service has. Run it
#        after `systemctl daemon-reload` and BEFORE the restart: a yes means
#        the restart changes nothing.
#
# Why "reproduces the running environment" and not "looks right": the
# migration moves eighteen lines between two files by hand, and the failure
# is silent in the usual direction — a dropped Conventions__* or
# Vault__ArchivedPrefixes__0 line leaves a service that starts, passes doctor
# with an `ok ... (none)` line, passes verify, and has quietly stopped
# enforcing it. /proc/<MainPID>/environ is what the service actually runs
# with; comparing against it is the only check that cannot be fooled by two
# files that agree with each other and with nothing else.
#
# Exit codes:
#   0  plan: a site.conf was printed and it reproduces the installed unit's
#      environment. check: all three proofs hold.
#   1  the proof failed — a value would change, or the unit is not as shipped.
#      Every difference is named.
#   2  this script could not do its job: a file is missing, a line is in a
#      shape it will not guess about, or the deployment is in the other state
#      (plan with a drop-in present, check without one).
#
# What it refuses to guess about (exit 2, with the line): an Environment= line
# carrying more than one assignment, a backslash or an embedded quote, and a
# continuation line. systemd parses all of those; this does not try to, and a
# migration tool that mis-parsed one would produce exactly the silent
# difference it exists to rule out. Move such a line by hand, then `check`.
set -u

# The release this copy of the script belongs to: it ships in <root>/ops/, and
# what it compares /etc against is the tree beside it. Derived, so the same
# file answers for /opt/knapper/current, for a release staged but not yet
# active (/opt/knapper/releases/<version>), and for an in-place install.
ROOT=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
SYSTEMD_DIR=/etc/systemd/system
ENVIRON_FILE=
MODE=

usage() {
    echo "usage: site-conf.sh plan|check [--root DIR] [--systemd-dir DIR] [--environ FILE]" >&2
    exit 2
}

[ $# -ge 1 ] || usage
MODE=$1
shift
case "$MODE" in
    plan|check) ;;
    -h|--help) sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) usage ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --root) ROOT="${2:-}"; shift 2 ;;
        --systemd-dir) SYSTEMD_DIR="${2:-}"; shift 2 ;;
        # A file holding a process environment, NUL-separated like
        # /proc/<pid>/environ. For the tests; a real run reads the service's.
        --environ) ENVIRON_FILE="${2:-}"; shift 2 ;;
        *) usage ;;
    esac
done

SHIPPED="$ROOT/ops/systemd/knapper.service"
INSTALLED="$SYSTEMD_DIR/knapper.service"
DROPIN_DIR="$SYSTEMD_DIR/knapper.service.d"
DROPIN="$DROPIN_DIR/site.conf"

cannot() {
    echo "site-conf: $1" >&2
    exit 2
}

[ -f "$SHIPPED" ] || cannot "$SHIPPED does not exist — is the artifact unpacked at $ROOT?"
[ -f "$INSTALLED" ] || cannot "$INSTALLED does not exist — nothing is installed to compare"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/knapper-site-conf.XXXXXX") || cannot "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

# assignments <file>... → one line per ACTIVE Environment= assignment, in
# order, as  KEY <TAB> VALUE <TAB> the original line (trimmed).
# Exit 3, naming the line, on any shape it will not guess about.
assignments() {
    awk '
        function bad(why) {
            printf "site-conf: %s line %d: %s\n    %s\n", FILENAME, FNR, why, $0 > "/dev/stderr"
            failed = 1
        }
        {
            line = $0
            sub(/^[ \t]+/, "", line); sub(/[ \t\r]+$/, "", line)
            if (line == "" || line ~ /^[#;]/) next
            if (line ~ /\\$/) { bad("continuation lines are not supported"); next }
            if (line !~ /^Environment=/) next
            body = substr(line, 13)
            if (body ~ /^".*"$/) {
                body = substr(body, 2, length(body) - 2)
                if (body ~ /["\\]/) { bad("a quote or backslash inside the quoted value"); next }
            } else if (body ~ /[ \t"\\]/) {
                bad("more than one assignment on the line, or an unquoted space, quote or backslash"); next
            }
            eq = index(body, "=")
            key = substr(body, 1, eq - 1)
            if (eq == 0 || key !~ /^[A-Za-z_][A-Za-z0-9_]*$/) { bad("not a KEY=value assignment"); next }
            printf "%s\t%s\t%s\n", key, substr(body, eq + 1), line
        }
        END { exit failed ? 3 : 0 }
    ' "$@"
}

# effective < assignments → KEY <TAB> VALUE, last assignment of each key wins
# (systemd applies Environment= in order, and a drop-in after its unit),
# sorted by key.
effective() {
    awk -F '\t' '{ v[$1] = $2 } END { for (k in v) printf "%s\t%s\n", k, v[k] }' | LC_ALL=C sort
}

# directives <file> → every active line that is NOT an Environment= line, in
# order. Two units that agree here differ only in environment and comments.
directives() {
    awk '
        {
            line = $0
            sub(/^[ \t]+/, "", line); sub(/[ \t\r]+$/, "", line)
            if (line == "" || line ~ /^[#;]/ || line ~ /^Environment=/) next
            print line
        }
    ' "$1"
}

# The running service's environment as KEY <TAB> VALUE, sorted. Empty output
# (with a reason on stderr) when there is no running service to read.
running_environment() {
    _src=$ENVIRON_FILE
    if [ -z "$_src" ]; then
        _pid=$(systemctl show knapper.service -p MainPID --value 2>/dev/null) || _pid=0
        if [ "${_pid:-0}" -gt 0 ] 2>/dev/null; then
            _src="/proc/$_pid/environ"
        else
            echo "site-conf: knapper.service is not running (MainPID=${_pid:-?}) — there is no running environment to compare against" >&2
            return 0
        fi
    fi
    [ -r "$_src" ] || { echo "site-conf: cannot read $_src" >&2; return 0; }
    tr '\0' '\n' < "$_src" | awk '
        { eq = index($0, "="); if (eq > 1) printf "%s\t%s\n", substr($0, 1, eq - 1), substr($0, eq + 1) }
    ' | LC_ALL=C sort
}

# reproduces <effective-file> <label> — the file and the running environment
# must agree in BOTH directions:
#   - every KEY=VALUE in the file is in the running environment, same value;
#   - every application setting the running service has is in the file. That
#     is the direction a DROPPED line shows up in, and the one that matters:
#     the service would restart without a setting it has today.
# The process also carries what systemd adds (PATH, HOME, INVOCATION_ID, …),
# so the second direction is held to the application's own keys — the ones
# with a `__` in the name, which is how every Knapper setting is spelled
# (Section__Key) and how nothing systemd sets is.
# Names are printed, values are not: the report gets pasted places.
# Returns 0 = reproduces, 1 = differs, 2 = nothing to compare against.
reproduces() {
    running_environment > "$WORK/running"
    if [ ! -s "$WORK/running" ]; then
        echo "   NOT PROVEN: $2 could not be compared with a running service" >&2
        return 2
    fi
    awk -F '\t' '
        FNR == 1 { pass++ }
        pass == 1 { have[$1] = 1; val[$1] = $2; next }
        { want[$1] = 1 }
        !($1 in have) { printf "   NOT in the running service:        %s\n", $1; bad = 1; next }
        val[$1] != $2 { printf "   DIFFERENT in the running service:  %s\n", $1; bad = 1 }
        END {
            for (k in have) if (k ~ /__/ && !(k in want)) {
                printf "   running service has it, files do not: %s\n", k; bad = 1
            }
            exit bad ? 1 : 0
        }
    ' "$WORK/running" "$1" >&2
}

# ───────────────────────────── plan ─────────────────────────────
if [ "$MODE" = plan ]; then
    if [ -e "$DROPIN" ]; then
        cannot "$DROPIN already exists — this deployment has a site drop-in. Run 'site-conf.sh check' instead."
    fi

    assignments "$INSTALLED" > "$WORK/installed.a" || exit 2
    assignments "$SHIPPED" > "$WORK/shipped.a" || exit 2
    effective < "$WORK/installed.a" > "$WORK/installed.e"
    effective < "$WORK/shipped.a" > "$WORK/shipped.e"

    # Anything but environment that differs is not site config, and a drop-in
    # restricted to Environment= cannot carry it. Installing the shipped unit
    # would then CHANGE the service, so that is reconciled by a person first.
    directives "$INSTALLED" > "$WORK/installed.d"
    directives "$SHIPPED" > "$WORK/shipped.d"
    if ! cmp -s "$WORK/installed.d" "$WORK/shipped.d"; then
        echo "site-conf: the installed unit differs from the shipped one in more than Environment= lines:" >&2
        diff "$WORK/installed.d" "$WORK/shipped.d" | sed 's/^/    /' >&2
        echo "  ('<' is installed, '>' is shipped.) Installing the shipped unit would change these." >&2
        echo "  Reconcile them by hand first; a site drop-in holds environment only." >&2
        exit 1
    fi

    # A key the release sets and this deployment does NOT (the line was removed
    # or commented out here). Installing the shipped unit would bring it back,
    # and an Environment= drop-in cannot take it away again.
    awk -F '\t' 'NR == FNR { have[$1] = 1; next } !($1 in have) { print $1 }' \
        "$WORK/installed.e" "$WORK/shipped.e" > "$WORK/removed"
    if [ -s "$WORK/removed" ]; then
        echo "site-conf: the shipped unit sets key(s) this deployment's unit does not:" >&2
        sed 's/^/    /' "$WORK/removed" >&2
        echo "  Installing the shipped unit would turn them back on. Decide each by hand:" >&2
        echo "  either accept the shipped value, or keep editing the unit and do not migrate." >&2
        exit 1
    fi

    # The site lines: every key whose effective value here is not what the
    # shipped unit gives it. Emitted as the ORIGINAL line (quoting intact), in
    # the installed unit's order, once per key (its last assignment).
    # (The installed list is read twice — once to find each key's last line,
    # once to print — so the passes are counted, not told apart by file name.)
    awk -F '\t' '
        FNR == 1 { pass++ }
        pass == 1 { shipped[$1] = $2; isset[$1] = 1; next }
        pass == 2 { last[$1] = FNR; next }
        last[$1] == FNR && !(isset[$1] && shipped[$1] == $2) { print $3 }
    ' "$WORK/shipped.e" "$WORK/installed.a" "$WORK/installed.a" > "$WORK/site.lines"

    {
        echo "# Site configuration for knapper.service — this deployment's values."
        echo "# Applied on top of the unit, which is installed exactly as shipped."
        echo "# Only Environment= lines, one assignment each; nothing secret."
        echo "# (ops/systemd/knapper.service.d/site.conf.example explains each knob.)"
        echo "[Service]"
        cat "$WORK/site.lines"
    } > "$WORK/site.conf"

    # Prove it before printing it: shipped unit + this drop-in must give the
    # same effective environment as the installed unit does now.
    assignments "$SHIPPED" "$WORK/site.conf" > "$WORK/result.a" || exit 2
    effective < "$WORK/result.a" > "$WORK/result.e"
    if ! cmp -s "$WORK/result.e" "$WORK/installed.e"; then
        echo "site-conf: INTERNAL — the proposed drop-in does not reproduce the installed unit:" >&2
        diff "$WORK/installed.e" "$WORK/result.e" | cut -f1 | sed 's/^/    /' >&2
        exit 1
    fi

    cat "$WORK/site.conf"

    _n=$(grep -c . "$WORK/site.lines")
    {
        echo
        echo "site-conf plan: $_n site line(s) move to $DROPIN"
        echo "   shipped unit + that drop-in  ==  the installed unit's environment ($(grep -c . "$WORK/installed.e") keys): yes"
    } >&2
    reproduces "$WORK/result.e" "the proposed result"
    case $? in
        0) echo "   and it reproduces the RUNNING service's environment: yes" >&2 ;;
        1) echo "   ⚠️  the running service does NOT have that environment (above). The installed unit" >&2
           echo "      was edited since the service started, or it was never reloaded. Settle that first." >&2
           exit 1 ;;
        *) echo "      Start the service and re-run before applying: the file comparison above is" >&2
           echo "      only as good as the installed unit being what the service really runs with." >&2 ;;
    esac
    cat >&2 <<EOF

   Nothing was written. To apply (runbook §10.5):
     1. save the stdout of this command and read it
     2. back up $INSTALLED outside $SYSTEMD_DIR
     3. install it as $DROPIN (mode 644)
     4. cp $SHIPPED $INSTALLED
     5. systemctl daemon-reload            # restarts nothing
     6. sh $ROOT/ops/site-conf.sh check    # BEFORE any restart
EOF
    exit 0
fi

# ───────────────────────────── check ────────────────────────────
[ -f "$DROPIN" ] || cannot "$DROPIN does not exist — this deployment has no site drop-in. Run 'site-conf.sh plan' to see the one it needs."

PROBLEMS=0

if cmp -s "$INSTALLED" "$SHIPPED"; then
    echo "ok    $INSTALLED is byte-identical to the shipped unit"
else
    echo "FAIL  $INSTALLED differs from the shipped unit ($SHIPPED)"
    echo "      Site values belong in $DROPIN; the unit is installed as shipped."
    PROBLEMS=1
fi

# The drop-in holds environment and nothing else. A drop-in that changed
# ExecStart= or the hardening would be a second unit nobody reads whole.
_other=$(awk '
    {
        line = $0
        sub(/^[ \t]+/, "", line); sub(/[ \t\r]+$/, "", line)
        if (line == "" || line ~ /^[#;]/ || line == "[Service]" || line ~ /^Environment=/) next
        printf "      line %d: %s\n", FNR, line
    }
' "$DROPIN")
if [ -n "$_other" ]; then
    echo "FAIL  $DROPIN holds more than Environment= lines:"
    printf '%s\n' "$_other"
    PROBLEMS=1
fi
if assignments "$DROPIN" > "$WORK/dropin.a" && [ -z "$_other" ]; then
    echo "ok    $DROPIN holds only Environment= lines ($(grep -c . "$WORK/dropin.a"), one assignment each)"
else
    [ -z "$_other" ] && echo "FAIL  $DROPIN has a line this script will not guess about (above)"
    PROBLEMS=1
fi

# Unit + drop-in, as installed, against what the service is running with.
if assignments "$INSTALLED" "$DROPIN" > "$WORK/result.a" 2>/dev/null; then
    effective < "$WORK/result.a" > "$WORK/result.e"
    reproduces "$WORK/result.e" "unit + drop-in"
    case $? in
        0) echo "ok    unit + drop-in reproduce the running service's environment ($(grep -c . "$WORK/result.e") keys) — a restart changes nothing" ;;
        1) echo "FAIL  unit + drop-in do NOT reproduce the running service's environment (names above)."
           echo "      After a restart the service would run with different values. If that is the"
           echo "      intent (a knob just added), restart and run this again; if not, fix the drop-in."
           PROBLEMS=1 ;;
        *) echo "FAIL  nothing to compare against — start the service, or pass --environ"
           PROBLEMS=1 ;;
    esac
else
    echo "FAIL  could not read the environment out of $INSTALLED + $DROPIN"
    PROBLEMS=1
fi

[ "$PROBLEMS" -eq 0 ] || exit 1
echo
echo "site-conf check: the unit is as shipped and the drop-in carries this deployment's environment"
