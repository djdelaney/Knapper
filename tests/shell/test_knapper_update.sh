#!/bin/sh
# ops/knapper-update.sh decides, with nobody watching, whether a host may take
# a release. In report mode it installs nothing — so what is tested is the
# VERDICT: that every condition it claims to check really refuses when it
# fails (each beside the run that passes), that a refusal is told apart from
# "could not find out", and that nothing the service uses is ever written.
#
# The network and gh are stubbed on PATH; jq, tar and the real
# check-installed.sh are used as they are.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/ops/knapper-update.sh"
command -v jq >/dev/null 2>&1 || { echo "   SKIP: jq is not installed"; exit 0; }

FAILURES=0
TMPROOT=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMPROOT"' EXIT
fail() { echo "   FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }

RUN=1.4.2+g1111111
COMMIT=abcdef0123456789abcdef0123456789abcdef01
NEW=1.4.3+gabcdef0
TAR=knapper-$NEW-linux-x64.tar.gz

# ── stubs ───────────────────────────────────────────────────────────────────
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
# Serves $FIX/http/<key> for the URL asked for; exit 22 when there is none.
out=; url=
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -m|-H) shift 2 ;;
        http*) url=$1; shift ;;
        *) shift ;;
    esac
done
echo "$url" >> "$FIX/curl.log"
case "$url" in
    */health) key=health ;;
    */releases\?per_page=100) key=releases ;;
    */commits/*) key=commit ;;
    */compare/*) key=compare ;;
    */releases/tags/*) key=release ;;
    */releases/download/*) key="asset-$(printf '%s' "${url##*/}" | sed 's/%2B/+/g')" ;;
    *) exit 22 ;;
esac
[ -f "$FIX/http/$key" ] || exit 22
if [ -n "$out" ]; then cp "$FIX/http/$key" "$out"; else cat "$FIX/http/$key"; fi
EOF
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
[ "$1" = --version ] && { echo "gh version 9.9.9 (test)"; exit 0; }
printf '%s\n' "$*" >> "$FIX/gh.log"
exit "$(cat "$FIX/gh-rc" 2>/dev/null || echo 0)"
EOF
cat > "$BIN/sendmail" <<'EOF'
#!/bin/sh
{ echo "=== MESSAGE"; cat; } >> "$FIX/mailbox"
EOF
command -v sha256sum >/dev/null 2>&1 || cat > "$BIN/sha256sum" <<'EOF'
#!/bin/sh
exec shasum -a 256 "$@"
EOF
chmod +x "$BIN"/*

# ── fixtures ────────────────────────────────────────────────────────────────
# tree <dir> <version> — an unpacked release whose CLI is a script.
tree() {
    mkdir -p "$1/cli" "$1/mcp" "$1/ops/systemd" "$1/ops/logrotate" "$1/ops/monitor"
    printf '#!/bin/sh\ncase "$1" in version) echo %s ;; doctor) [ -n "${Vault__RootPath:-}" ] || { echo "FAIL  no environment"; exit 1; }; echo "ok    one"; echo "ok    two" ;; esac\n' "$2" > "$1/cli/knapper"
    printf '#!/bin/sh\n' > "$1/mcp/Knapper.Mcp"
    chmod +x "$1/cli/knapper" "$1/mcp/Knapper.Mcp"
    cp "$ROOT/ops/check-installed.sh" "$ROOT/ops/activate-release.sh" "$1/ops/"
    printf '[Service]\nExecStart=/x\n' > "$1/ops/systemd/knapper.service"
    printf 'rotate 4\n' > "$1/ops/logrotate/knapper-sync-log"
    printf 'monitor v1\n' > "$1/ops/monitor/knapper-monitor.sh"
}

# new_case <name> — a healthy host on $RUN with a good $NEW published.
new_case() {
    FIX="$TMPROOT/$1"; export FIX
    BASE="$FIX/opt"; ETC="$FIX/etc"; LR="$FIX/logrotate"; STATE="$FIX/state"
    mkdir -p "$FIX/http" "$BASE/releases" "$ETC" "$LR"
    tree "$BASE/releases/$RUN" "$RUN"
    ln -s "releases/$RUN" "$BASE/current"
    cp "$BASE/current/ops/systemd/knapper.service" "$ETC/"
    cp "$BASE/current/ops/logrotate/knapper-sync-log" "$LR/"
    printf 'UPDATE_REPO=owner/knapper\nUPDATE_MAILTO=ops@example.com\n' > "$FIX/conf"
    printf 'PATH=/usr/bin:/bin\0Vault__RootPath=/vault\0' > "$FIX/environ"
    printf '{"status":"ok","version":"%s","vault":{"conflictFiles":[]},"sync":{"mutationsAllowed":true,"blockedReason":null}}' "$RUN" > "$FIX/http/health"
    releases v1.4.2 v1.4.3
    printf '{"sha":"%s"}' "$COMMIT" > "$FIX/http/commit"
    printf '{"status":"ahead"}' > "$FIX/http/compare"
    candidate
}
# releases <tag>... — the release list ("tag:draft" / "tag:pre" mark those).
releases() {
    _j=
    for _t in "$@"; do
        _d=false; _p=false
        case "$_t" in *:draft) _d=true; _t=${_t%:draft} ;; *:pre) _p=true; _t=${_t%:pre} ;; esac
        _j="$_j${_j:+,}{\"tag_name\":\"$_t\",\"draft\":$_d,\"prerelease\":$_p}"
    done
    printf '[%s]' "$_j" > "$FIX/http/releases"
}
# candidate — (re)build the candidate tarball from $FIX/cand and publish it.
candidate() {
    [ -d "$FIX/cand" ] || tree "$FIX/cand" "$NEW"
    ( cd "$FIX/cand" && tar -czf "$FIX/http/asset-$TAR" . )
    ( cd "$FIX/http" && cp "asset-$TAR" "$TAR" && sha256sum "$TAR" > "asset-$TAR.sha256" && rm "$TAR" )
    echo '{"bundle":1}' > "$FIX/http/asset-$TAR.sigstore.jsonl"
    assets "$TAR" "$TAR.sha256" "$TAR.sigstore.jsonl"
}
# GitHub percent-encodes the "+" of the version in browser_download_url; the
# fixtures do too, because the first run against real releases refused a
# genuine one over exactly that. ASSET_URL_PLUS=1 serves the literal form.
assets() {
    _j=
    for _n in "$@"; do
        _u=$_n; [ -n "${ASSET_URL_PLUS:-}" ] || _u=$(printf '%s' "$_n" | sed 's/+/%2B/g')
        _j="$_j${_j:+,}{\"name\":\"$_n\",\"browser_download_url\":\"https://github.com/owner/knapper/releases/download/v1.4.3/$_u\"}"
    done
    printf '{"assets":[%s]}' "$_j" > "$FIX/http/release"
}
run() {
    : > "$FIX/gh.log"
    OUT=$(PATH="$BIN:$PATH" "$SCRIPT" --config "$FIX/conf" --base "$BASE" --state-dir "$STATE" \
        --health-url http://127.0.0.1:1/health --systemd-dir "$ETC" --logrotate-dir "$LR" \
        --environ "$FIX/environ" "$@" 2>&1)
    STATUS=$?
}
# Everything the service uses: the install tree and /etc.
snapshot() { ( cd "$FIX" && find opt etc logrotate | sort | xargs ls -ld | awk '{ print $1, $5, $NF }' ); }
mails() { grep -c '^=== MESSAGE' "$FIX/mailbox" 2>/dev/null || true; }

# ---- 1. the good candidate: WOULD INSTALL, and nothing was touched --------
new_case good
before=$(snapshot)
run
[ "$STATUS" -eq 0 ] || fail "a good candidate exited $STATUS: $OUT"
case "$OUT" in *"WOULD INSTALL $NEW over $RUN"*) ;; *) fail "no WOULD INSTALL verdict: $OUT" ;; esac
[ "$(snapshot)" = "$before" ] || fail "report mode changed the install tree or /etc"
[ "$(readlink "$BASE/current")" = "releases/$RUN" ] || fail "report mode moved current"
[ ! -e "$BASE/releases/$NEW" ] || fail "report mode unpacked the candidate into releases/"
[ ! -e "$STATE/staging/tree" ] || fail "the private unpacked copy was left behind"
[ ! -e "$STATE/lock" ] || fail "the lock was left behind"
# The attestation check carried every load-bearing flag, with the FULL commit.
for flag in "--source-digest $COMMIT" "--bundle " "--repo owner/knapper" \
    "--cert-identity https://github.com/owner/knapper/.github/workflows/ci.yml@refs/heads/main" \
    "--source-ref refs/heads/main" "--deny-self-hosted-runners"; do
    grep -qF -- "$flag" "$FIX/gh.log" || fail "gh attestation verify was run without [$flag]: $(cat "$FIX/gh.log")"
done
grep -q -- '--signer-workflow' "$SCRIPT" && fail "the updater uses --signer-workflow, which matches by prefix"
# doctor ran with the SERVICE's environment (the stub fails without it).
case "$OUT" in *"doctor passes"*"(2 ok)"*) ;; *) fail "doctor was not run with the service's environment: $OUT" ;; esac

# ---- 2. mail on a CHANGED verdict only ------------------------------------
[ "$(mails)" = 1 ] || fail "a new verdict sent $(mails) mails, expected 1"
grep -q "WOULD INSTALL" "$FIX/mailbox" || fail "the mail does not carry the verdict"
run
[ "$(mails)" = 1 ] || fail "the SAME verdict mailed again (now $(mails))"
# The tarball is not downloaded twice for the same answer.
[ "$(grep -c "download/v1.4.3/knapper-1.4.3%2Bgabcdef0-linux-x64.tar.gz\$" "$FIX/curl.log")" = 1 ] || fail "the tarball was downloaded again for an unchanged candidate"
run --no-mail
[ "$(mails)" = 1 ] || fail "--no-mail mailed"

# Both spellings of the asset address are the same address.
new_case plus_literal
grep -q '%2B' "$FIX/http/release" || fail "the default fixture does not use GitHub's %2B form"
ASSET_URL_PLUS=1; assets "$TAR" "$TAR.sha256" "$TAR.sigstore.jsonl"; ASSET_URL_PLUS=
grep -q '%2B' "$FIX/http/release" && fail "the literal-plus fixture still uses %2B"
run
[ "$STATUS" -eq 0 ] || fail "an asset URL with a literal + was refused: $OUT"

# ---- 3. nothing newer ------------------------------------------------------
new_case current; releases v1.4.2 v1.4.1 v1.3.9
run
[ "$STATUS" -eq 0 ] || fail "up to date exited $STATUS: $OUT"
case "$OUT" in *"up to date"*) ;; *) fail "no up-to-date verdict: $OUT" ;; esac
[ ! -s "$FIX/gh.log" ] || fail "gh was run with no candidate"

# ---- 4. which release is the candidate ------------------------------------
# Highest patch of THIS minor; drafts, prereleases, other minors and tags that
# are not plain versions are not candidates. A newer minor is only mentioned.
new_case pick; releases v1.4.2 v1.4.10:draft v1.4.9:pre v1.5.0 v2.0.0 v1.4.3 v1.4.3-rc1 nightly v1.3.99
run
case "$OUT" in *"candidate 1.4.3 "*) ;; *) fail "wrong candidate picked: $OUT" ;; esac
case "$OUT" in *"note      2.0.0 is out"*) ;; *) fail "the newer minor/major was not mentioned: $OUT" ;; esac
new_case pick_numeric; releases v1.4.2 v1.4.9 v1.4.10
run
case "$OUT" in *"candidate 1.4.10 "*) ;; *) fail "patches were compared as text, not numbers: $OUT" ;; esac
new_case minor_only; releases v1.4.2 v1.5.0 v1.5.1
run
[ "$STATUS" -eq 0 ] || fail "a newer minor alone exited $STATUS"
case "$OUT" in *"up to date"*) ;; *) fail "a newer MINOR was treated as a candidate: $OUT" ;; esac
[ ! -s "$FIX/gh.log" ] || fail "a newer minor reached the attestation check"

# ---- 5. refusals: each condition, broken alone ----------------------------
# refused <case> <fragment> — after the case's setup; exit 1, says why,
# touches nothing, never reaches a "would install".
refused() {
    _before=$(snapshot)
    run
    [ "$STATUS" -eq 1 ] || fail "$1: exited $STATUS, expected 1: $OUT"
    case "$OUT" in *"$2"*) ;; *) fail "$1: refused without saying why ('$2'): $OUT" ;; esac
    case "$OUT" in *"WOULD INSTALL"*) fail "$1: reached WOULD INSTALL" ;; esac
    [ "$(snapshot)" = "$_before" ] || fail "$1: the install tree or /etc changed"
    [ ! -e "$STATE/lock" ] || fail "$1: the lock was left behind"
}
health() { printf '%s' "$1" > "$FIX/http/health"; }

# the host
new_case h_down; rm "$FIX/http/health"; refused "service down" "/health did not answer"
new_case h_dirty; health "{\"status\":\"ok\",\"version\":\"$RUN.dirty\",\"vault\":{\"conflictFiles\":[]},\"sync\":{\"mutationsAllowed\":true}}"
refused "a .dirty running build" "not a released build"
new_case h_conflict; health "{\"status\":\"ok\",\"version\":\"$RUN\",\"vault\":{\"conflictFiles\":[\"a.md\"]},\"sync\":{\"mutationsAllowed\":true}}"
refused "conflict files" "conflict files"
new_case h_blocked; health "{\"status\":\"ok\",\"version\":\"$RUN\",\"vault\":{\"conflictFiles\":[]},\"sync\":{\"mutationsAllowed\":false,\"blockedReason\":\"heartbeat stale\"}}"
refused "mutations blocked" "heartbeat stale"
new_case h_inplace; rm "$BASE/current"; mkdir "$BASE/current"; cp -R "$BASE/releases/$RUN/ops" "$BASE/current/"
refused "an in-place install" "not a link"
new_case h_unrestarted; tree "$BASE/releases/1.4.1+g2222222" 1.4.1+g2222222; rm "$BASE/current"; ln -s releases/1.4.1+g2222222 "$BASE/current"
refused "current naming another version than the one running" "but the service runs $RUN"
new_case h_drift; echo '# a local edit' >> "$ETC/knapper.service"
refused "/etc drifted from the running release" "does not match the RUNNING release"

# the candidate's identity
new_case c_short; printf '{"sha":"abcdef0"}' > "$FIX/http/commit"
refused "a tag commit that is not 40 hex" "not a 40-hex commit"
[ ! -s "$FIX/gh.log" ] || fail "a short commit reached gh — the digest check would be meaningless"
new_case c_branch; printf '{"status":"diverged"}' > "$FIX/http/compare"
refused "a tag whose commit is not on main" "not on main"
new_case c_behind; printf '{"status":"behind"}' > "$FIX/http/compare"
refused "a tag AHEAD of main" "not on main"
new_case c_two; assets "$TAR" "knapper-1.4.3+g9999999-linux-x64.tar.gz" "$TAR.sha256" "$TAR.sigstore.jsonl"
refused "two tarballs for one tag" "2 tarball(s)"
new_case c_ref; O=knapper-1.4.3+g9999999-linux-x64.tar.gz; assets "$O" "$O.sha256" "$O.sigstore.jsonl"
refused "a tarball built from another commit" "not the tag's commit"
new_case c_nobundle; assets "$TAR" "$TAR.sha256"
refused "a release with no attestation bundle" "no $TAR.sigstore.jsonl"
new_case c_nosum; assets "$TAR" "$TAR.sigstore.jsonl"
refused "a release with no checksum" "no $TAR.sha256"
new_case c_tamper; echo tampered >> "$FIX/http/asset-$TAR"
refused "a tarball that does not match its checksum" "does not match its published sha256"
[ ! -s "$FIX/gh.log" ] || fail "a tarball with a bad checksum reached gh"
# The checksum file must name THIS tarball: one that lists a different, real,
# matching file would otherwise pass `sha256sum -c`.
new_case c_sumname; ( cd "$FIX/http" && echo x > other && sha256sum other > "asset-$TAR.sha256" )
refused "a checksum file naming another file" "does not consist of one line naming"
new_case c_elsewhere
printf '{"assets":[{"name":"%s","browser_download_url":"https://evil.example.com/%s"},{"name":"%s.sha256","browser_download_url":"https://evil.example.com/x"},{"name":"%s.sigstore.jsonl","browser_download_url":"https://evil.example.com/y"}]}' "$TAR" "$TAR" "$TAR" "$TAR" > "$FIX/http/release"
refused "an asset hosted somewhere else" "not at this repository's release download path"
new_case c_attest; echo 1 > "$FIX/gh-rc"
refused "a failed attestation" "attestation verify FAILED"
new_case c_version; tree "$FIX/cand" 1.4.3+gfffffff; candidate
refused "a CLI that reports another version than the tarball's name" "reports version"

# a patch in fact
new_case p_unit; tree "$FIX/cand" "$NEW"; echo 'Restart=always' >> "$FIX/cand/ops/systemd/knapper.service"; candidate
refused "a patch that changes a unit" "changes a unit or the logrotate file"
new_case p_newunit; tree "$FIX/cand" "$NEW"; echo '[Timer]' > "$FIX/cand/ops/systemd/knapper-new.timer"; candidate
refused "a patch that adds a unit" "changes a unit or the logrotate file"
new_case p_logrotate; tree "$FIX/cand" "$NEW"; echo 'rotate 9' > "$FIX/cand/ops/logrotate/knapper-sync-log"; candidate
refused "a patch that changes the logrotate file" "changes a unit or the logrotate file"
new_case p_monitor; tree "$FIX/cand" "$NEW"; echo 'monitor v2' > "$FIX/cand/ops/monitor/knapper-monitor.sh"; candidate
refused "a patch that changes the monitor kit" "changes ops/monitor"
new_case p_doctor; tree "$FIX/cand" "$NEW"
printf '#!/bin/sh\ncase "$1" in version) echo %s ;; doctor) echo "FAIL  ripgrep 16+ required"; exit 1 ;; esac\n' "$NEW" > "$FIX/cand/cli/knapper"; candidate
refused "a candidate whose doctor fails on this host" "doctor did not pass"

# ---- 6. "could not find out" is not a refusal, and is quiet ---------------
new_case t_list; run; first=$(mails)             # a verdict exists (would-install), mailed once
rm "$FIX/http/releases"
run
[ "$STATUS" -eq 3 ] || fail "an unreachable release list exited $STATUS, expected 3: $OUT"
case "$OUT" in *"could not find out"*) ;; *) fail "an unreachable release list did not say so: $OUT" ;; esac
[ "$(mails)" = "$first" ] || fail "a transient failure mailed"
[ "$(cat "$STATE/last-verdict")" = "would-install $NEW" ] || fail "a transient failure overwrote the last verdict: $(cat "$STATE/last-verdict")"
new_case t_download; rm "$FIX/http/asset-$TAR"
run
[ "$STATUS" -eq 3 ] || fail "a failed download exited $STATUS, expected 3: $OUT"
new_case t_commit; rm "$FIX/http/commit"
run
[ "$STATUS" -eq 3 ] || fail "an unresolvable tag exited $STATUS, expected 3: $OUT"
[ ! -s "$FIX/gh.log" ] || fail "an EMPTY commit reached gh — gh skips the digest check for an empty value"

# ---- 7. a refusal mails once, and its clearing mails once -----------------
new_case m_cycle; echo 1 > "$FIX/gh-rc"
run; run
[ "$(mails)" = 1 ] || fail "the same refusal mailed $(mails) times across two runs"
echo 0 > "$FIX/gh-rc"
run
[ "$(mails)" = 2 ] || fail "a refusal that cleared did not mail (now $(mails))"

# ---- 8. usage, configuration, concurrency ---------------------------------
new_case usage
run --apply
[ "$STATUS" -eq 2 ] || fail "--apply exited $STATUS, expected 2 (report mode only)"
[ ! -e "$STATE" ] || fail "--apply did something before refusing"
run --nonsense; [ "$STATUS" -eq 2 ] || fail "an unknown flag exited $STATUS"
OUT=$(PATH="$BIN:$PATH" "$SCRIPT" --config "$FIX/absent" --base "$BASE" --state-dir "$STATE" 2>&1); [ $? -eq 2 ] || fail "a missing config did not exit 2"
for bad in 'owner' 'owner/name/extra' 'owner/na me' '../x' ''; do
    printf 'UPDATE_REPO="%s"\n' "$bad" > "$FIX/conf"
    run; [ "$STATUS" -eq 2 ] || fail "UPDATE_REPO='$bad' exited $STATUS, expected 2"
done
new_case locked; mkdir -p "$STATE/lock"; echo $$ > "$STATE/lock/pid"
run
[ "$STATUS" -eq 3 ] || fail "a second concurrent run exited $STATUS, expected 3"
[ -d "$STATE/lock" ] || fail "a second run removed the first run's lock"
# A lock whose holder is gone is taken over, not honoured forever.
echo 999999 > "$STATE/lock/pid"
run
[ "$STATUS" -eq 0 ] || fail "a stale lock blocked the run (exit $STATUS): $OUT"

# ---- 9. report mode cannot install: the script has no way to ---------------
# Belt and braces for the claim in its header. Nothing in it writes under the
# install base, moves a link, or talks to systemd beyond reading a PID.
grep -nE '^[^#]*(activate-release\.sh|systemctl (restart|start|stop|daemon-reload|enable)|ln -s)' "$SCRIPT" \
    | grep -v 'for _need in' && fail "knapper-update.sh contains an install or restart command — report mode must have no hands"

if [ "$FAILURES" -ne 0 ]; then
    echo "knapper-update: $FAILURES assertion(s) failed" >&2
    exit 1
fi
exit 0
