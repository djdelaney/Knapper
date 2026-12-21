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
#           Retention (apply mode only, UPDATE_PRUNE=no turns it off): at
#           the end of an install THIS run verified — and at no other time —
#           release directories and tarballs OLDER than the new release are
#           removed, except the one it replaced. It runs only when
#           <base>/previous names exactly the release this run switched away
#           from and that release is still whole; otherwise nothing is
#           deleted and the report says why. Never anything newer than what
#           is running (a release somebody is in the middle of deploying),
#           never after a rollback, never on a run that installed nothing,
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
# A newer MINOR is never taken here, so while one waits the verdict is "up to
# date" and would mail nothing — and the fixes that follow it are patches of
# THAT minor, which this host will not see either. So each minor is announced
# once, by itself or in the subject of a mail going out anyway.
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

# One run at a time: two would unpack into the same staging directory. Where
# flock(1) exists the state directory itself is locked, which has no window
# between taking the lock and saying who holds it; the directory lock below
# is what remains where it does not.
if command -v flock >/dev/null 2>&1; then
    exec 8<"$STATE_DIR" && flock -n 8 || { echo "knapper-update: another run holds $STATE_DIR" >&2; exit 3; }
fi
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
NEWER_MINOR=
FOOTER="$MODE mode: nothing was installed, switched or restarted"
# finish <exit> <verdict-key> <headline> — the ONE way out after the lock.
finish() {
    STATUS=$1; VERDICT=$2
    say ""
    say "verdict   $3"
    [ -z "$FOOTER" ] || say "          $FOOTER"
    # Two records: what the last run CONCLUDED, and what a person was last
    # TOLD. A mail that failed, or a run made with --no-mail, has told nobody,
    # so the next run still owes the mail. (A host that only has the first
    # record was told it: that is what the file meant before there were two.)
    [ -e "$STATE_DIR/last-notified" ] || cp "$STATE_DIR/last-verdict" "$STATE_DIR/last-notified" 2>/dev/null \
        || : > "$STATE_DIR/last-notified"
    printf '%s\n' "$VERDICT" > "$STATE_DIR/last-verdict"
    _told=$(cat "$STATE_DIR/last-notified" 2>/dev/null || true)
    # A waiting minor, keyed by MAJOR.MINOR: 1.5.1 is not news to somebody
    # told about 1.5.0. It rides in the subject of a mail that is going out
    # anyway, or gets one of its own, and is recorded like the verdict: only
    # once a person has been told.
    _minor=${NEWER_MINOR%.*}
    [ "$_minor" != "$(cat "$STATE_DIR/last-minor" 2>/dev/null || true)" ] || _minor=
    _news="$NEWER_MINOR is out and needs a guided deploy"
    if [ "$VERDICT" != "$_told" ]; then
        if notify "$3${_minor:+ — also, $_news}"; then
            printf '%s\n' "$VERDICT" > "$STATE_DIR/last-notified"
            [ -z "$_minor" ] || printf '%s\n' "$_minor" > "$STATE_DIR/last-minor"
        fi
    elif [ -n "$_minor" ] && notify "$_news"; then
        printf '%s\n' "$_minor" > "$STATE_DIR/last-minor"
    fi
    exit "$STATUS"
}
refuse()    { say "  REFUSED $1"; finish 1 "refused ${CAND_TAG:-host}: $1" "REFUSED — a person is needed: $1"; }
transient() { say "  ??      $1"; finish 3 "$(cat "$STATE_DIR/last-verdict" 2>/dev/null || true)" "could not find out: $1"; }

# Mail on a CHANGED verdict only. A transient failure keeps the previous
# verdict (above), so a GitHub outage does not mail, and neither does the
# same refusal every morning.
# Returns 0 when a person has been told as well as this host can tell them,
# 1 when the mail is still owed (it failed, or --no-mail held it back).
notify() {
    [ "$MAIL" -eq 1 ] || return 1
    [ -n "$UPDATE_MAILTO" ] || return 0
    _subject="[knapper-update] $(hostname 2>/dev/null || echo host): $1"
    if command -v sendmail >/dev/null 2>&1; then
        { printf 'To: %s\nSubject: %s\n\n' "$UPDATE_MAILTO" "$_subject"; cat "$REPORT"; } | sendmail -t \
            || { say "  (mail to $UPDATE_MAILTO FAILED — it will be tried again on the next run)"; return 1; }
    elif command -v mail >/dev/null 2>&1; then
        mail -s "$_subject" "$UPDATE_MAILTO" < "$REPORT" \
            || { say "  (mail to $UPDATE_MAILTO FAILED — it will be tried again on the next run)"; return 1; }
    else
        say "  (no sendmail or mail on this host — the report is in the journal only)"
    fi
    return 0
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

# prune_old <installed-version> <replaced-version> — see "Retention" at the
# top. Called only at the end of an install this run verified.
prune_old() {
    [ "$MODE" = apply ] || return 0
    case "$UPDATE_PRUNE" in yes) ;; *) return 0 ;; esac
    _cur=$(readlink "$BASE/current" 2>/dev/null || true); _cur=${_cur#releases/}
    _prev=$(readlink "$BASE/previous" 2>/dev/null || true); _prev=${_prev#releases/}
    # Deleting is only safe while the rollback is known and present. Anything
    # else — a link that names some other release, or none, or a release that
    # is no longer whole — and every older release is somebody's only way back.
    if [ "$_cur" != "$1" ] || [ "$_prev" != "$2" ] || [ "$_prev" = "$_cur" ]; then
        say "  kept    every older release: current is '${_cur:-not a link}' and previous is '${_prev:-not a link}', expected $1 and $2"
        return 0
    fi
    if [ ! -x "$BASE/releases/$_prev/mcp/Knapper.Mcp" ] || [ ! -x "$BASE/releases/$_prev/cli/knapper" ]; then
        say "  kept    every older release: the rollback releases/$_prev is not a complete release"
        return 0
    fi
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

# check-installed.sh proves the unit files; it does not judge the VALUES in
# the site drop-in. site-conf.sh does: unit + drop-in must reproduce the
# environment the service is running with. Without it, a drop-in somebody
# edited and never restarted into would be put into effect by this script's
# restart, under a report that says nothing changed.
site_conf_check() {
    set -- check
    [ -z "$SYSTEMD_DIR" ] || set -- "$@" --systemd-dir "$SYSTEMD_DIR"
    [ -z "$ENVIRON_FILE" ] || set -- "$@" --environ "$ENVIRON_FILE"
    sh "$BASE/current/ops/site-conf.sh" "$@"
}
site_conf_check >"$STATE_DIR/site-conf-running.txt" 2>&1 \
    || refuse "the site drop-in does not reproduce the environment the service is running with (site-conf.sh check exit $?; output in $STATE_DIR/site-conf-running.txt) — a restart would change the service's configuration, and that is a person's decision"
ok "unit + site drop-in reproduce the running service's environment"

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
# Everything above took a while (a download, an attestation, a doctor). The
# decision was made about the host as it was THEN: look again before acting.
_h=$(curl -fsS -m 5 "$HEALTH_URL" 2>/dev/null) || _h=
[ "$(printf '%s' "$_h" | jq -r '.version // empty' 2>/dev/null)" = "$RUNNING" ] \
    && [ "$(readlink "$BASE/current" 2>/dev/null)" = "releases/$RUNNING" ] \
    || refuse "the host changed while this run was checking $NEW_VER: it is no longer running $RUNNING from $BASE/current (another deploy?) — nothing was switched"

trap '' INT TERM
# The marker is what makes an interrupted apply visible to the next run. No
# marker, no switch.
printf '%s -> %s at %s\n' "$RUNNING" "$NEW_VER" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$STATE_DIR/applying.tmp" \
    && mv "$STATE_DIR/applying.tmp" "$STATE_DIR/applying" && [ -s "$STATE_DIR/applying" ] \
    || { rm -f "${STATE_DIR:?}/applying.tmp" "${STATE_DIR:?}/applying"; trap 'exit 3' INT TERM; refuse "could not write $STATE_DIR/applying — without that record an interrupted install would go unnoticed, so nothing was switched"; }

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
    _marked=1
    printf '%s: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" > "$STATE_DIR/failed-$NEW_VER" 2>/dev/null \
        && [ -s "$STATE_DIR/failed-$NEW_VER" ] || _marked=0
    sh "$BASE/releases/$RUNNING/ops/activate-release.sh" --base "$BASE" "$RUNNING" >"$STATE_DIR/activate-rollback.txt" 2>&1
    if [ "$(readlink "$BASE/current" 2>/dev/null)" = "releases/$RUNNING" ] \
        && systemctl restart knapper.service && wait_health "$RUNNING"; then
        ok "rolled back: /health reports $RUNNING, status ok"
        FOOTER="apply mode: $NEW_VER was installed, failed its checks and was ROLLED BACK; $RUNNING is running"
        if [ "$_marked" -eq 0 ]; then
            # Nothing remembers that this release failed, so tomorrow would
            # install it again. The in-progress marker is left to stop that.
            say "  FAILED  could not write $STATE_DIR/failed-$NEW_VER"
            finish 1 "apply-failed-unrecorded $NEW_VER" "ROLLED BACK — $NEW_VER failed after install ($1), and that could NOT be recorded. Every run refuses until a person fixes $STATE_DIR and removes $STATE_DIR/applying"
        fi
        rm -f "${STATE_DIR:?}/applying"
        finish 1 "apply-failed $NEW_VER" "ROLLED BACK — $NEW_VER failed after install: $1"
    fi
    # The marker stays: the next run refuses instead of guessing.
    FOOTER="apply mode: the rollback did NOT restore a healthy $RUNNING — the service may be down"
    finish 1 "rollback-failed $NEW_VER" "ROLLBACK FAILED — $NEW_VER failed ($1) and $RUNNING did not come back healthy. Act now: runbook §10.4"
}

# Switch only if current is STILL the release this run examined, and accept
# the switch only if the way back was recorded: `previous` must name exactly
# the release being left. Nothing has been restarted yet, so every way out of
# this block that is not a clean switch puts the link back and stops.
sh "$BASE/current/ops/activate-release.sh" --base "$BASE" --expect-current "$RUNNING" "$NEW_VER" >"$STATE_DIR/activate.txt" 2>&1; _arc=$?
_c=$(readlink "$BASE/current" 2>/dev/null || true); _p=$(readlink "$BASE/previous" 2>/dev/null || true)
if [ "$_arc" -ne 0 ] || [ "$_c" != "releases/$NEW_VER" ] || [ "$_p" != "releases/$RUNNING" ]; then
    if [ "$_c" != "releases/$NEW_VER" ] && [ "$_c" != "releases/$RUNNING" ]; then
        # Neither the release this run was leaving nor the one it was
        # installing: somebody else switched this host. Not ours to undo.
        rm -f "${STATE_DIR:?}/applying"; trap 'exit 3' INT TERM
        refuse "the host changed while this run was checking $NEW_VER: $BASE/current is now '${_c:-not a link}', not releases/$RUNNING (another deploy?) — this run switched nothing and restarted nothing"
    fi
    if [ "$_c" = "releases/$NEW_VER" ]; then
        sh "$BASE/releases/$RUNNING/ops/activate-release.sh" --base "$BASE" "$RUNNING" >>"$STATE_DIR/activate.txt" 2>&1
        _c=$(readlink "$BASE/current" 2>/dev/null || true)
    fi
    if [ "$_c" = "releases/$RUNNING" ]; then
        rm -f "${STATE_DIR:?}/applying"; trap 'exit 3' INT TERM
        refuse "the switch to $NEW_VER did not complete with its rollback recorded (activate-release.sh exit $_arc, previous is '${_p:-not a link}'; output in $STATE_DIR/activate.txt) — current is on $RUNNING, nothing was restarted"
    fi
    # The marker stays: the links are not what any run can reason about.
    FOOTER="apply mode: nothing was restarted — the service still runs $RUNNING — but $BASE/current is '${_c:-not a link}'"
    finish 1 "links-inconsistent $NEW_VER" "REFUSED — the switch to $NEW_VER failed and current could not be put back. Do NOT restart knapper.service; fix $BASE/current and $BASE/previous by hand (activate-release.sh --show), then remove $STATE_DIR/applying"
fi
ok "current -> releases/$NEW_VER, previous -> releases/$RUNNING"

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

site_conf_check >"$STATE_DIR/site-conf-after.txt" 2>&1 \
    || rollback "the site drop-in does not reproduce the environment $NEW_VER is running with (output in $STATE_DIR/site-conf-after.txt)"
ok "unit + site drop-in reproduce the running service's environment"

rm -f "${STATE_DIR:?}/applying"
prune_old "$NEW_VER" "$RUNNING"
FOOTER="apply mode: $NEW_VER is running; rollback: sh $BASE/current/ops/activate-release.sh --previous && systemctl restart knapper.service   (back to $RUNNING)"
# Keyed as "current": tomorrow's "up to date" is the same answer, not news.
finish 0 "current $CAND" "INSTALLED $NEW_VER over $RUNNING — verified after restart"
