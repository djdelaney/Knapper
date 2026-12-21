#!/bin/sh
# Unattended patch updates for a Knapper host.
#
#   sh /opt/knapper/current/ops/knapper-update.sh            # mode from the config file
#   sh /opt/knapper/current/ops/knapper-update.sh --report   # only look, whatever the config says
#   sh /opt/knapper/current/ops/knapper-update.sh --no-mail  # never mails
#
# Runs ON the host, as root, from the release that is running. It answers one
# question — "is there a newer PATCH of the running minor that this host could
# take with nobody watching?" — and proves the answer rather than assuming it.
#
# TWO MODES, chosen by UPDATE_MODE in the config file (default: report).
#
#   report  changes nothing the service uses. It does not touch
#           <base>/releases, <base>/current, /etc, or any unit, and restarts
#           nothing. It writes only inside its own state directory (downloads,
#           an unpacked copy of the candidate that is removed again, the last
#           verdict) — with one exception it inherits: the candidate's
#           `doctor` does what doctor always does, a create-and-remove write
#           probe in the vault root, as the service's user.
#
#   apply   does everything report does, and only if EVERY check passed goes
#           on to install the candidate the way ops/deploy.sh does:
#             unpack beside the running release -> move <base>/current ->
#             restart knapper.service -> wait for /health to report the new
#             build -> doctor -> verify through the public URL -> check-installed
#           Any failure after the link has moved ROLLS BACK: current goes back
#           to the release that was running, the service is restarted, and the
#           candidate is marked failed so it is not tried again tomorrow. A
#           person clears that mark (the report names the file).
#           It never edits /etc, never installs a unit, never takes a minor.
#
#           Retention (apply mode only, UPDATE_PRUNE=no turns it off): once
#           the host is PROVEN healthy on its release — after a verified
#           install, or on a run that finds nothing newer — release
#           directories and tarballs OLDER than the running version are
#           removed, except the one <base>/previous names. So the host keeps
#           the running release and its rollback, as ops/deploy.sh's retention
#           does. Never anything newer than what is running (that is a release
#           somebody is in the middle of deploying), never after a rollback,
#           never a name that is not exactly a release's.
#
# What "could take unattended" means — every line is a refusal if it fails:
#
#   the host is in a state to be updated at all
#     · /health answers ok, with no conflict files and mutations allowed
#     · <base>/current is the per-release layout and names the version /health
#       reports (an in-place install, or a switch that was never restarted
#       into, is a person's to sort out)
#     · /etc matches the RUNNING release (check-installed.sh exit 0): if it
#       does not, nothing here can tell a release's change from local drift
#   the candidate is the release it claims to be
#     · a published, non-draft, non-prerelease vMAJOR.MINOR.PATCH of the SAME
#       minor, higher than what is running — the highest such
#     · its tag resolves to a full 40-hex commit, and that commit is on main
#     · exactly one tarball carries its version, built from that commit, with
#       its .sha256 and its .sigstore.jsonl beside it
#     · the download matches the published sha256
#     · `gh attestation verify` passes: built by ci.yml on main, from that
#       commit, on a hosted runner. The commit is REQUIRED to be 40 hex first —
#       gh skips the digest check when --source-digest is empty, and every
#       push to main is signed, so an unresolved tag would otherwise verify
#       any build ever made
#     · the unpacked CLI reports exactly the version in the tarball's name
#   it is a patch in fact, not only in name
#     · nothing a host installs by hand differs: the candidate's own
#       check-installed.sh exits 0 against this /etc (units, logrotate), and
#       its ops/monitor is byte-identical to the running release's. ops/
#       release-rule.sh refuses such a release when it is cut; this is the
#       same rule, enforced by the party that would otherwise pay for it
#     · the candidate's `doctor` passes with the running service's own
#       environment (a raised dependency floor — ripgrep is the precedent —
#       shows up here, before anything is switched)
#
# Mail: one message when the VERDICT changes (a candidate appeared, it was
# installed, a refusal appeared or changed, it cleared), never a daily repeat
# of the same answer.
# Everything is also on stdout, i.e. in the unit's journal, every run.
#
# Configuration: /etc/knapper-update.conf (ops/update/knapper-update.conf.example).
#
# Exit status:
#   0  nothing newer in this minor; a candidate that passed every check
#      (report); or a candidate installed and verified (apply)
#   1  refused, or installed-then-rolled-back — a person is needed; the
#      report says why
#   2  usage or configuration
#   3  could not find out (GitHub unreachable, download failed) — transient
set -u

BASE=/opt/knapper
STATE_DIR=/var/lib/knapper-update
CONFIG=/etc/knapper-update.conf
HEALTH_URL=http://127.0.0.1:3535/health
SYSTEMD_DIR=
LOGROTATE_DIR=
ENVIRON_FILE=
MAIL=1
MODE_FLAG=

usage() {
    echo "usage: knapper-update.sh [--report|--apply] [--no-mail] [--config FILE] [--base DIR] [--state-dir DIR]" >&2
    exit 2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --report) MODE_FLAG=report; shift ;;
        --apply) MODE_FLAG=apply; shift ;;
        --no-mail) MAIL=0; shift ;;
        --config) CONFIG="${2:-}"; [ -n "$CONFIG" ] || usage; shift 2 ;;
        --base) BASE="${2:-}"; [ -n "$BASE" ] || usage; shift 2 ;;
        --state-dir) STATE_DIR="${2:-}"; [ -n "$STATE_DIR" ] || usage; shift 2 ;;
        # For the tests: where /health is, which /etc to compare with, and a
        # file holding the service's environment (NUL-separated, like
        # /proc/<pid>/environ) to run doctor with instead of the live one.
        --health-url) HEALTH_URL="${2:-}"; shift 2 ;;
        --systemd-dir) SYSTEMD_DIR="${2:-}"; shift 2 ;;
        --logrotate-dir) LOGROTATE_DIR="${2:-}"; shift 2 ;;
        --environ) ENVIRON_FILE="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        *) usage ;;
    esac
done

# ── configuration ───────────────────────────────────────────────────────────
UPDATE_REPO=
UPDATE_API=https://api.github.com
UPDATE_WEB=https://github.com
UPDATE_MAILTO=
UPDATE_CURL_TIMEOUT=30
UPDATE_DOWNLOAD_TIMEOUT=600
UPDATE_MODE=report
UPDATE_VERIFY_URL=
UPDATE_VERIFY_ENV=
UPDATE_HEALTH_WAIT=60
UPDATE_PRUNE=yes
[ -f "$CONFIG" ] || { echo "knapper-update: no configuration at $CONFIG — copy ops/update/knapper-update.conf.example there" >&2; exit 2; }
# shellcheck source=/dev/null
. "$CONFIG"
# OWNER/NAME, and nothing else: it is interpolated into URLs and into the
# certificate identity the attestation is checked against.
printf '%s\n' "$UPDATE_REPO" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$' \
    || { echo "knapper-update: UPDATE_REPO in $CONFIG must be OWNER/NAME, got '$UPDATE_REPO'" >&2; exit 2; }
for _u in "$UPDATE_API" "$UPDATE_WEB"; do
    case "$_u" in https://*[!/]) ;; *) echo "knapper-update: '$_u' in $CONFIG must be an https:// URL with no trailing slash" >&2; exit 2 ;; esac
done
MODE=${MODE_FLAG:-$UPDATE_MODE}
case "$MODE" in
    report) ;;
    apply)
        # Apply without a way to PROVE the result is not offered: the public
        # verify is the only check that goes through the tunnel and Access.
        case "$UPDATE_VERIFY_URL" in https://*) ;; *) echo "knapper-update: apply mode needs UPDATE_VERIFY_URL (the public https:// URL verify goes through) in $CONFIG" >&2; exit 2 ;; esac
        [ -r "$UPDATE_VERIFY_ENV" ] || { echo "knapper-update: apply mode needs UPDATE_VERIFY_ENV in $CONFIG to name a readable file holding verify's credentials" >&2; exit 2; }
        ;;
    *) echo "knapper-update: UPDATE_MODE in $CONFIG must be report or apply, got '$MODE'" >&2; exit 2 ;;
esac
for _tool in curl jq sha256sum tar gh; do
    command -v "$_tool" >/dev/null 2>&1 || { echo "knapper-update: $_tool is not installed (runbook §10.7)" >&2; exit 2; }
done

mkdir -p "$STATE_DIR" || { echo "knapper-update: cannot create $STATE_DIR" >&2; exit 2; }
STAGING="$STATE_DIR/staging"
REPORT="$STATE_DIR/report.txt"
: > "$REPORT"

# One run at a time: two would unpack into the same staging directory.
LOCK="$STATE_DIR/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
    _holder=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [ -n "$_holder" ] && kill -0 "$_holder" 2>/dev/null; then
        echo "knapper-update: another run (pid $_holder) holds $LOCK" >&2
        exit 3
    fi
    rm -rf "$LOCK"; mkdir "$LOCK" || exit 3
fi
echo $$ > "$LOCK/pid"
cleanup() { rm -rf "$STAGING/tree" "$LOCK"; }
trap cleanup EXIT
trap 'exit 3' INT TERM

# ── reporting ───────────────────────────────────────────────────────────────
say()  { printf '%s\n' "$*" | tee -a "$REPORT"; }
ok()   { say "  ok      $*"; }
VERDICT=
STATUS=0
FOOTER="$MODE mode: nothing was installed, switched or restarted"
# finish <exit> <verdict-key> <headline> — the ONE way out after the lock.
finish() {
    STATUS=$1; VERDICT=$2
    say ""
    say "verdict   $3"
    [ -z "$FOOTER" ] || say "          $FOOTER"
    _last=$(cat "$STATE_DIR/last-verdict" 2>/dev/null || true)
    if [ "$VERDICT" != "$_last" ]; then
        printf '%s\n' "$VERDICT" > "$STATE_DIR/last-verdict"
        notify "$3"
    fi
    exit "$STATUS"
}
refuse()    { say "  REFUSED $1"; finish 1 "refused ${CAND_TAG:-host}: $1" "REFUSED — a person is needed: $1"; }
transient() { say "  ??      $1"; finish 3 "$(cat "$STATE_DIR/last-verdict" 2>/dev/null || true)" "could not find out: $1"; }

# Mail on a CHANGED verdict only. A transient failure keeps the previous
# verdict (above), so a GitHub outage does not mail, and neither does the
# same refusal every morning.
notify() {
    [ "$MAIL" -eq 1 ] || return 0
    [ -n "$UPDATE_MAILTO" ] || return 0
    _subject="[knapper-update] $(hostname 2>/dev/null || echo host): $1"
    if command -v sendmail >/dev/null 2>&1; then
        { printf 'To: %s\nSubject: %s\n\n' "$UPDATE_MAILTO" "$_subject"; cat "$REPORT"; } | sendmail -t \
            || say "  (mail to $UPDATE_MAILTO FAILED)"
    elif command -v mail >/dev/null 2>&1; then
        mail -s "$_subject" "$UPDATE_MAILTO" < "$REPORT" || say "  (mail to $UPDATE_MAILTO FAILED)"
    else
        say "  (no sendmail or mail on this host — the report is in the journal only)"
    fi
}

api() { curl -fsS -m "$UPDATE_CURL_TIMEOUT" -H 'Accept: application/vnd.github+json' "$UPDATE_API/$1"; }

VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+\+g[0-9a-f]{7,40}$'

# older_than <version> <version> — true when the first is a strictly lower
# MAJOR.MINOR.PATCH than the second. Compared as numbers: 1.4.9 < 1.4.10.
older_than() {
    printf '%s %s\n' "${1%%+*}" "${2%%+*}" | awk '{
        split($1, a, "."); split($2, b, ".")
        for (i = 1; i <= 3; i++) { if (a[i] + 0 < b[i] + 0) exit 0; if (a[i] + 0 > b[i] + 0) exit 1 }
        exit 1 }'
}

# prune_old <running-version> — see "Retention" at the top. Called only after
# this run has itself proven the host healthy on <running-version>.
prune_old() {
    [ "$MODE" = apply ] || return 0
    case "$UPDATE_PRUNE" in yes) ;; *) return 0 ;; esac
    _cur=$(readlink "$BASE/current" 2>/dev/null || true); _cur=${_cur#releases/}
    _prev=$(readlink "$BASE/previous" 2>/dev/null || true); _prev=${_prev#releases/}
    # The link and the proven version must agree, or nothing is known about
    # what is safe to remove.
    [ "$_cur" = "$1" ] || return 0
    for _p in "$BASE"/releases/*; do
        [ -d "$_p" ] && [ ! -L "$_p" ] || continue
        _v=${_p##*/}
        printf '%s\n' "$_v" | grep -Eq "$VERSION_RE" || continue
        [ "$_v" != "$_cur" ] && [ "$_v" != "$_prev" ] || continue
        older_than "$_v" "$_cur" || continue
        rm -rf "${BASE:?}/releases/${_v:?}" && say "  pruned  releases/$_v/"
    done
    for _p in "$BASE"/knapper-*-linux-x64.tar.gz; do
        [ -f "$_p" ] && [ ! -L "$_p" ] || continue
        _v=${_p##*/knapper-}; _v=${_v%-linux-x64.tar.gz}
        printf '%s\n' "$_v" | grep -Eq "$VERSION_RE" || continue
        [ "$_v" != "$_cur" ] && [ "$_v" != "$_prev" ] || continue
        older_than "$_v" "$_cur" || continue
        rm -f "${BASE:?}/knapper-${_v:?}-linux-x64.tar.gz" && say "  pruned  knapper-$_v-linux-x64.tar.gz"
    done
    return 0
}
CAND_TAG=

say "knapper-update $MODE   $(date -u '+%Y-%m-%dT%H:%M:%SZ')   releases: $UPDATE_REPO"
say ""

# An apply that died between moving the link and finishing its checks leaves
# this file. What is running then is not known to be verified, and guessing
# is how an unattended tool makes things worse.
if [ -e "$STATE_DIR/applying" ]; then
    say "  REFUSED an earlier apply did not finish: $(cat "$STATE_DIR/applying" 2>/dev/null)"
    finish 1 "interrupted-apply" "REFUSED — an earlier apply was interrupted. Check which release is running (activate-release.sh --show, /health), then remove $STATE_DIR/applying"
fi

# ── 1. the host ─────────────────────────────────────────────────────────────
HEALTH=$(curl -fsS -m "$UPDATE_CURL_TIMEOUT" "$HEALTH_URL" 2>/dev/null) \
    || refuse "/health did not answer at $HEALTH_URL — the service is down or not listening; nothing is updated under a service that is not healthy"
RUNNING=$(printf '%s' "$HEALTH" | jq -r '.version // empty' 2>/dev/null)
printf '%s\n' "$RUNNING" | grep -Eq "$VERSION_RE" \
    || refuse "/health reports version '$RUNNING', which is not a released build (MAJOR.MINOR.PATCH+g<ref>) — a .dirty or hand-built service is never updated unattended"
say "running   $RUNNING"
[ "$(printf '%s' "$HEALTH" | jq -r '.status')" = ok ] || refuse "/health status is not ok"
[ "$(printf '%s' "$HEALTH" | jq -r '.vault.conflictFiles | length')" = 0 ] \
    || refuse "the vault has conflict files — mutations are fail-closed until a person reconciles them"
[ "$(printf '%s' "$HEALTH" | jq -r '.sync.mutationsAllowed')" = true ] \
    || refuse "mutations are not allowed right now ($(printf '%s' "$HEALTH" | jq -r '.sync.blockedReason // "no reason given"')) — not a state to restart into a new build from"
ok "/health ok, no conflict files, mutations allowed"

LINK=$(readlink "$BASE/current" 2>/dev/null || true)
[ "$LINK" = "releases/$RUNNING" ] \
    || refuse "$BASE/current is '${LINK:-not a link}', but the service runs $RUNNING — an in-place install, or a switch that was never restarted into (runbook §10.6, §10.4)"
ok "$BASE/current -> $LINK"

set --
[ -z "$SYSTEMD_DIR" ] || set -- "$@" --systemd-dir "$SYSTEMD_DIR"
[ -z "$LOGROTATE_DIR" ] || set -- "$@" --logrotate-dir "$LOGROTATE_DIR"
sh "$BASE/current/ops/check-installed.sh" "$@" >"$STATE_DIR/check-running.txt" 2>&1 \
    || refuse "/etc does not match the RUNNING release (check-installed.sh exit $?; output in $STATE_DIR/check-running.txt) — with local drift present, a release's own change cannot be told from it"
ok "/etc matches the running release"

# ── 2. is there a newer patch of this minor? ────────────────────────────────
R_CORE=${RUNNING%%+*}
R_MAJOR=${R_CORE%%.*}; _rest=${R_CORE#*.}; R_MINOR=${_rest%%.*}; R_PATCH=${_rest#*.}

RELEASES=$(api "repos/$UPDATE_REPO/releases?per_page=100") || transient "the release list could not be fetched from $UPDATE_API"
printf '%s' "$RELEASES" | jq -e 'type == "array"' >/dev/null 2>&1 || transient "the release list was not a JSON array"
VERSIONS=$(printf '%s' "$RELEASES" | jq -r '
    [ .[] | select((.draft | not) and (.prerelease | not)) | .tag_name
      | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | ltrimstr("v") ] | .[]')
CAND=$(printf '%s\n' "$VERSIONS" | awk -F. -v M="$R_MAJOR" -v N="$R_MINOR" -v P="$R_PATCH" '
    $1 == M && $2 == N && $3 + 0 > P + 0 && $3 + 0 > best + 0 { best = $3; found = 1 }
    END { if (found) print M "." N "." best }')
NEWER_MINOR=$(printf '%s\n' "$VERSIONS" | awk -F. -v M="$R_MAJOR" -v N="$R_MINOR" '
    ($1 + 0 > M + 0) || ($1 == M && $2 + 0 > N + 0) {
        if (!found || $1 + 0 > a + 0 || ($1 == a && $2 + 0 > b + 0) || ($1 == a && $2 == b && $3 + 0 > c + 0)) { a = $1; b = $2; c = $3; found = 1 }
    }
    END { if (found) print a "." b "." c }')
[ -z "$NEWER_MINOR" ] || say "note      $NEWER_MINOR is out — a newer MINOR is never taken unattended (it may change units); guided deploy, runbook §10"

if [ -z "$CAND" ]; then
    say "candidate none — $R_CORE is the newest patch of $R_MAJOR.$R_MINOR"
    prune_old "$RUNNING"
    finish 0 "current $R_CORE" "up to date"
fi
CAND_TAG="v$CAND"
say "candidate $CAND   (tag $CAND_TAG)"

# ── 3. the candidate is the release it claims to be ─────────────────────────
COMMIT=$(api "repos/$UPDATE_REPO/commits/$CAND_TAG" | jq -r '.sha // empty' 2>/dev/null) || COMMIT=
[ -n "$COMMIT" ] || transient "tag $CAND_TAG could not be resolved to a commit"
printf '%s\n' "$COMMIT" | grep -Eq '^[0-9a-f]{40}$' \
    || refuse "tag $CAND_TAG resolved to '$COMMIT', not a 40-hex commit — an empty or short digest makes the attestation check accept any build"
ok "tag resolves to commit $COMMIT"

ON_MAIN=$(api "repos/$UPDATE_REPO/compare/$COMMIT...main" | jq -r '.status // empty' 2>/dev/null) || ON_MAIN=
case "$ON_MAIN" in
    ahead|identical) ok "that commit is on main" ;;
    "") transient "could not compare $CAND_TAG with main" ;;
    *) refuse "the commit of $CAND_TAG is not on main (compare status: $ON_MAIN) — a release cut from a branch is not one CI attested on main" ;;
esac

REL=$(api "repos/$UPDATE_REPO/releases/tags/$CAND_TAG") || transient "release $CAND_TAG could not be fetched"
NAMES=$(printf '%s' "$REL" | jq -r '.assets[].name')
TARBALL=; _count=0
for _n in $NAMES; do
    case "$_n" in "knapper-$CAND+g"*"-linux-x64.tar.gz") TARBALL=$_n; _count=$((_count + 1)) ;; esac
done
[ "$_count" -eq 1 ] || refuse "release $CAND_TAG carries $_count tarball(s) named knapper-$CAND+g<ref>-linux-x64.tar.gz, expected exactly 1"
REF=${TARBALL#"knapper-$CAND+g"}; REF=${REF%-linux-x64.tar.gz}
printf '%s\n' "$REF" | grep -Eq '^[0-9a-f]{7,40}$' && [ "${COMMIT#"$REF"}" != "$COMMIT" ] \
    || refuse "the tarball of $CAND_TAG was built from g$REF, which is not the tag's commit"
NEW_VER="$CAND+g$REF"
# A release that was installed here and rolled back is not tried again every
# morning: one restart pair per failure, not one per day.
if [ -e "$STATE_DIR/failed-$NEW_VER" ]; then
    say "  REFUSED $NEW_VER was applied here and rolled back: $(cat "$STATE_DIR/failed-$NEW_VER" 2>/dev/null)"
    finish 1 "apply-failed $NEW_VER" "REFUSED — $NEW_VER failed on this host and was rolled back. Fix the cause or wait for the next patch; remove $STATE_DIR/failed-$NEW_VER to retry"
fi
for _need in "$TARBALL.sha256" "$TARBALL.sigstore.jsonl"; do
    printf '%s\n' "$NAMES" | grep -qxF "$_need" || refuse "release $CAND_TAG has no $_need"
done
ok "one tarball, built from the tag's commit, with its checksum and bundle: $TARBALL"

# Downloads are kept between runs (the candidate is ~90 MB and the answer is
# asked daily); anything staged for another tag is dropped first.
DL="$STAGING/$CAND_TAG"
mkdir -p "$DL"
for _d in "$STAGING"/*; do
    [ -d "$_d" ] || continue
    [ "$_d" = "$DL" ] || rm -rf "$_d"
done
fetch() { # fetch <asset-name> — only from this repo's own release download path
    _url=$(printf '%s' "$REL" | jq -r --arg n "$1" '.assets[] | select(.name == $n) | .browser_download_url')
    # GitHub percent-encodes the "+" of the version in this URL (%2B). Both
    # spellings of the ONE expected address are accepted, and nothing else.
    _want="$UPDATE_WEB/$UPDATE_REPO/releases/download/$CAND_TAG/$1"
    case "$_url" in
        "$_want"|"$(printf '%s' "$_want" | sed 's/+/%2B/g')") ;;
        *) refuse "asset $1 points at '$_url', not at this repository's release download path" ;;
    esac
    curl -fsSL -m "$UPDATE_DOWNLOAD_TIMEOUT" -o "$DL/$1.part" "$_url" && mv "$DL/$1.part" "$DL/$1"
}
fetch "$TARBALL.sha256" || transient "download of $TARBALL.sha256 failed"
# The checksum file must name THIS tarball: `sha256sum -c` verifies whatever
# file the list names, and would pass on a list that named another.
[ "$(awk 'NF { n++; f = $2 } END { sub(/^\*/, "", f); if (n == 1) print f }' "$DL/$TARBALL.sha256")" = "$TARBALL" ] \
    || refuse "$TARBALL.sha256 does not consist of one line naming $TARBALL"
if ! ( cd "$DL" && [ -f "$TARBALL" ] && sha256sum -c "$TARBALL.sha256" >/dev/null 2>&1 ); then
    fetch "$TARBALL" || transient "download of $TARBALL failed"
    ( cd "$DL" && sha256sum -c "$TARBALL.sha256" >/dev/null 2>&1 ) \
        || refuse "the downloaded $TARBALL does not match its published sha256"
fi
ok "sha256 matches the published checksum"
fetch "$TARBALL.sigstore.jsonl" || transient "download of $TARBALL.sigstore.jsonl failed"

# gh keeps state under HOME; give it this script's own, not root's.
mkdir -p "$STATE_DIR/gh"
if ! HOME="$STATE_DIR/gh" GH_CONFIG_DIR="$STATE_DIR/gh/config" GH_NO_UPDATE_NOTIFIER=1 \
    gh attestation verify "$DL/$TARBALL" \
        --bundle "$DL/$TARBALL.sigstore.jsonl" \
        --repo "$UPDATE_REPO" \
        --cert-identity "$UPDATE_WEB/$UPDATE_REPO/.github/workflows/ci.yml@refs/heads/main" \
        --source-ref refs/heads/main --source-digest "$COMMIT" \
        --deny-self-hosted-runners >"$STATE_DIR/attestation.txt" 2>&1; then
    refuse "attestation verify FAILED for $TARBALL — not built by ci.yml on main from $COMMIT (gh $(gh --version 2>/dev/null | awk 'NR == 1 { print $3 }'); output in $STATE_DIR/attestation.txt)"
fi
ok "attestation verified: ci.yml on main, that commit, hosted runner"

# ── 4. unpack a private copy and ask the candidate itself ───────────────────
TREE="$STAGING/tree"
rm -rf "$TREE"; mkdir -p "$TREE"
tar --no-same-owner -xzf "$DL/$TARBALL" -C "$TREE" 2>/dev/null || refuse "$TARBALL did not unpack"
for _need in cli/knapper mcp/Knapper.Mcp ops/check-installed.sh ops/activate-release.sh; do
    [ -f "$TREE/$_need" ] || refuse "the unpacked candidate has no $_need"
done
GOT=$("$TREE/cli/knapper" version 2>/dev/null | head -1 | awk '{ print $NF }')
[ "$GOT" = "$NEW_VER" ] || refuse "the unpacked CLI reports version '$GOT', but the tarball is named for $NEW_VER"
ok "the unpacked CLI reports $NEW_VER"

# ── 5. a patch in fact: nothing a host installs by hand ─────────────────────
set --
[ -z "$SYSTEMD_DIR" ] || set -- "$@" --systemd-dir "$SYSTEMD_DIR"
[ -z "$LOGROTATE_DIR" ] || set -- "$@" --logrotate-dir "$LOGROTATE_DIR"
sh "$TREE/ops/check-installed.sh" "$@" >"$STATE_DIR/check-candidate.txt" 2>&1 \
    || refuse "$CAND_TAG changes a unit or the logrotate file (its check-installed.sh exits $? against this /etc; output in $STATE_DIR/check-candidate.txt) — that needs a guided deploy, whatever the version number says"
if [ -d "$BASE/current/ops/monitor" ] || [ -d "$TREE/ops/monitor" ]; then
    diff -r "$BASE/current/ops/monitor" "$TREE/ops/monitor" >"$STATE_DIR/monitor-diff.txt" 2>&1 \
        || refuse "$CAND_TAG changes ops/monitor, which is installed by hand on the monitoring host (diff in $STATE_DIR/monitor-diff.txt) — guided deploy"
fi
ok "units, logrotate and the monitor kit are identical to the running release"

# doctor, as the service: its user, its environment, nothing of root's.
# run_doctor <cli> <output-file>
run_doctor() {
    if [ -n "$ENVIRON_FILE" ]; then
        xargs -0 sh -c 'cli=$1; shift; exec env -i "$@" "$cli" doctor' sh "$1" < "$ENVIRON_FILE" >"$2" 2>&1
        return $?
    fi
    _pid=$(systemctl show knapper.service -p MainPID --value 2>/dev/null || echo 0)
    if [ "${_pid:-0}" -gt 0 ] && [ -r "/proc/$_pid/environ" ]; then
        xargs -0 -a "/proc/$_pid/environ" sh -c 'cli=$1; shift; exec runuser -u knapper -- env -i "$@" "$cli" doctor' sh "$1" >"$2" 2>&1
        return $?
    fi
    echo "knapper.service has no running main process to take an environment from" >"$2"
    return 1
}
run_doctor "$TREE/cli/knapper" "$STATE_DIR/doctor.txt"; _rc=$?
[ "$_rc" -eq 0 ] || refuse "the candidate's doctor did not pass with the running service's environment (exit $_rc; output in $STATE_DIR/doctor.txt) — a dependency this host does not meet"
ok "the candidate's doctor passes with the service's environment ($(grep -c '^ok' "$STATE_DIR/doctor.txt") ok)"

if [ "$MODE" = report ]; then
    finish 0 "would-install $NEW_VER" "WOULD INSTALL $NEW_VER over $RUNNING — every check an unattended install relies on passed"
fi

# ── 6. apply ────────────────────────────────────────────────────────────────
# Everything above was the argument for doing this. From here the order is
# ops/deploy.sh's, and each step that can fail before the link moves is a
# plain refusal: nothing running has been touched yet.
say ""
say "apply     $NEW_VER over $RUNNING"

# The restart must bring up what the link points at. A unit that names any
# other path would restart the OLD build with the link already moved.
_exec=$(systemctl show knapper.service -p ExecStart --value 2>/dev/null || true)
case "$_exec" in
    *"path=$BASE/current/mcp/Knapper.Mcp "*) ok "knapper.service runs from $BASE/current/" ;;
    *) refuse "the loaded knapper.service does not run $BASE/current/mcp/Knapper.Mcp — a restart would not load the new release" ;;
esac

# Room for the unpacked release and its tarball, with as much again to spare.
_need_kb=$(( $(du -sk "$TREE" | awk '{ print $1 }') * 2 + $(du -sk "$DL/$TARBALL" | awk '{ print $1 }') * 2 ))
_free_kb=$(df -Pk "$BASE" | awk 'NR == 2 { print $4 }')
[ "${_free_kb:-0}" -ge "$_need_kb" ] || refuse "not enough free space under $BASE to install ($_free_kb KiB free, $_need_kb KiB wanted) — prune older releases (runbook §10.2)"

DEST="$BASE/releases/$NEW_VER"
if [ -e "$DEST" ]; then
    # Left by an earlier attempt or a person. It is used only if it is, file
    # for file, the tree that was just verified.
    diff -r "$TREE" "$DEST" >/dev/null 2>&1 \
        || refuse "$DEST already exists and is not identical to the verified release — remove it or deploy by hand"
    ok "$DEST is already unpacked and identical to the verified release"
else
    rm -rf "${DEST:?}.partial"
    mkdir -p "$DEST.partial" && tar --no-same-owner -xzf "$DL/$TARBALL" -C "$DEST.partial" 2>/dev/null \
        && diff -r "$TREE" "$DEST.partial" >/dev/null 2>&1 && mv "$DEST.partial" "$DEST" \
        || { rm -rf "${DEST:?}.partial"; refuse "could not unpack $NEW_VER into $BASE/releases/"; }
    ok "unpacked beside the running release: $DEST"
fi
# The tarball is kept next to the releases, where ops/deploy.sh keeps them
# and where its retention and rollback checks look.
cp "$DL/$TARBALL" "$BASE/$TARBALL.part" && mv "$BASE/$TARBALL.part" "$BASE/$TARBALL" \
    || { rm -f "${BASE:?}/${TARBALL:?}.part"; refuse "could not copy $TARBALL into $BASE"; }

# ── point of no return ──────────────────────────────────────────────────────
# From the link move until the checks finish, a signal must not leave the
# host on a release nobody verified with no record of it.
trap '' INT TERM
printf '%s -> %s at %s\n' "$RUNNING" "$NEW_VER" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$STATE_DIR/applying"

# wait_health <version> — /health answers ok AND reports that build.
wait_health() {
    _n=0
    while [ "$_n" -lt "$UPDATE_HEALTH_WAIT" ]; do
        _h=$(curl -fsS -m 5 "$HEALTH_URL" 2>/dev/null) || _h=
        if [ -n "$_h" ] && [ "$(printf '%s' "$_h" | jq -r '.version // empty' 2>/dev/null)" = "$1" ] \
            && [ "$(printf '%s' "$_h" | jq -r '.status // empty' 2>/dev/null)" = ok ]; then
            return 0
        fi
        _n=$((_n + 2)); sleep "${UPDATE_HEALTH_POLL:-2}"
    done
    return 1
}

# rollback <why> — back to the release that was running, and say so. The one
# way out of a failed apply.
rollback() {
    say "  FAILED  $1"
    say "rollback  to $RUNNING"
    printf '%s: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" > "$STATE_DIR/failed-$NEW_VER"
    if sh "$BASE/releases/$RUNNING/ops/activate-release.sh" --base "$BASE" "$RUNNING" >"$STATE_DIR/activate-rollback.txt" 2>&1 \
        && systemctl restart knapper.service && wait_health "$RUNNING"; then
        ok "rolled back: /health reports $RUNNING, status ok"
        rm -f "${STATE_DIR:?}/applying"
        FOOTER="apply mode: $NEW_VER was installed, failed its checks and was ROLLED BACK; $RUNNING is running"
        finish 1 "apply-failed $NEW_VER" "ROLLED BACK — $NEW_VER failed after install: $1"
    fi
    # The marker stays: the next run refuses instead of guessing.
    FOOTER="apply mode: the rollback did NOT restore a healthy $RUNNING — the service may be down"
    finish 1 "rollback-failed $NEW_VER" "ROLLBACK FAILED — $NEW_VER failed ($1) and $RUNNING did not come back healthy. Act now: runbook §10.4"
}

sh "$BASE/current/ops/activate-release.sh" --base "$BASE" "$NEW_VER" >"$STATE_DIR/activate.txt" 2>&1 \
    || { rm -f "${STATE_DIR:?}/applying"; trap 'exit 3' INT TERM; refuse "activate-release.sh refused $NEW_VER (output in $STATE_DIR/activate.txt) — the link was not moved"; }
[ "$(readlink "$BASE/current")" = "releases/$NEW_VER" ] || rollback "current did not move to releases/$NEW_VER"
ok "current -> releases/$NEW_VER"

systemctl restart knapper.service || rollback "systemctl restart knapper.service failed"
wait_health "$NEW_VER" || rollback "/health did not report $NEW_VER with status ok within ${UPDATE_HEALTH_WAIT}s of the restart"
ok "restarted; /health reports $NEW_VER, status ok"

run_doctor "$BASE/current/cli/knapper" "$STATE_DIR/doctor-after.txt" \
    || rollback "doctor failed on the running $NEW_VER (output in $STATE_DIR/doctor-after.txt)"
ok "doctor passes on the running release ($(grep -c '^ok' "$STATE_DIR/doctor-after.txt") ok)"

# Through the public URL: the tunnel, both Access policies, origin validation.
# A skip is a check that silently did not run, so it fails like a failure.
( set -a; . "$UPDATE_VERIFY_ENV"; set +a
  exec "$BASE/current/cli/knapper" verify --url "$UPDATE_VERIFY_URL" --expect-this-version --expect-access ) >"$STATE_DIR/verify.txt" 2>&1 \
    && grep -Eq '^[0-9]+ ok, 0 failed, 0 skipped' "$STATE_DIR/verify.txt" \
    || rollback "verify through the public URL did not pass cleanly (output in $STATE_DIR/verify.txt)"
ok "verify through the public URL: $(grep -E '^[0-9]+ ok, ' "$STATE_DIR/verify.txt" | head -1)"

set --
[ -z "$SYSTEMD_DIR" ] || set -- "$@" --systemd-dir "$SYSTEMD_DIR"
[ -z "$LOGROTATE_DIR" ] || set -- "$@" --logrotate-dir "$LOGROTATE_DIR"
sh "$BASE/current/ops/check-installed.sh" "$@" >"$STATE_DIR/check-after.txt" 2>&1 \
    || rollback "check-installed.sh failed on the running $NEW_VER (output in $STATE_DIR/check-after.txt)"
ok "/etc matches the running release"

rm -f "${STATE_DIR:?}/applying"
prune_old "$NEW_VER"
FOOTER="apply mode: $NEW_VER is running; rollback: sh $BASE/current/ops/activate-release.sh --previous && systemctl restart knapper.service   (back to $RUNNING)"
# Keyed as "current": tomorrow's "up to date" is the same answer, not news.
finish 0 "current $CAND" "INSTALLED $NEW_VER over $RUNNING — verified after restart"
