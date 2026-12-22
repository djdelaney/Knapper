#!/bin/sh
# ops/knapper-update.sh decides, with nobody watching, whether a host may take
# a release. Two things are tested.
#
# The VERDICT: every condition it claims to check really refuses when it fails
# (each beside the run that passes), in BOTH modes; a refusal is told apart
# from "could not find out"; and report mode never writes anything the service
# uses.
#
# The APPLY: a candidate that passed is installed the way ops/deploy.sh does
# it, and every way the new build can fail after the link has moved ends with
# the old release running again, the candidate marked so it is not retried,
# and exactly two restarts — never a host left on a build nobody verified.
#
# The network, gh and systemctl are stubbed on PATH; jq, tar, and the real
# check-installed.sh and activate-release.sh are used as they are.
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
# Something else happening on the host while this run is mid-verification.
if [ -x "$FIX/gh-hook" ]; then mv "$FIX/gh-hook" "$FIX/gh-hook.done"; "$FIX/gh-hook.done"; fi
exit "$(cat "$FIX/gh-rc" 2>/dev/null || echo 0)"
EOF
# date: the last thing the updater runs before it switches (it stamps the
# in-progress marker), once the tarball is beside the releases. A hook here is
# "something else switched the host after the final look, before the switch".
cat > "$BIN/date" <<'EOF'
#!/bin/sh
if [ -x "$FIX/date-hook" ] && ls "$FIX"/opt/knapper-1.4.3+*.tar.gz >/dev/null 2>&1; then
    mv "$FIX/date-hook" "$FIX/date-hook.done"; "$FIX/date-hook.done"
fi
exec /bin/date "$@"
EOF
# ln: can be told to fail for the `previous` link alone.
cat > "$BIN/ln" <<'EOF'
#!/bin/sh
if [ -e "$FIX/ln-previous-fails" ]; then case "$*" in *previous.switch*) exit 1 ;; esac; fi
exec /bin/ln "$@"
EOF
# systemctl: `show` answers from fixture files; `restart knapper.service` is
# the service coming up on whatever <base>/current points at — or failing to,
# in the ways a real one can.
cat > "$BIN/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FIX/systemctl.log"
case "$1 ${2:-}" in
    "show knapper.service")
        case "$*" in
            *ExecStart*) echo "{ path=$(cat "$FIX/execstart") ; argv[]=$(cat "$FIX/execstart") ; ignore_errors=no }" ;;
            *MainPID*) echo 0 ;;
        esac ;;
    "restart knapper.service")
        if [ -e "$FIX/restart-fails-once" ]; then mv "$FIX/restart-fails-once" "$FIX/restart-failed"; exit 1; fi
        v=$(readlink "$FIX/opt/current"); v=${v#releases/}
        # A build that leaves /etc not matching itself while it runs (and only then).
        if [ -e "$FIX/etc-drift-on" ]; then
            grep -v '^# drift$' "$FIX/etc/knapper.service" > "$FIX/etc/.k"; cat "$FIX/etc/.k" > "$FIX/etc/knapper.service"; rm "$FIX/etc/.k"
            if [ "$v" = "$(cat "$FIX/etc-drift-on")" ]; then echo '# drift' >> "$FIX/etc/knapper.service"; fi
        fi
        # A build under which the site drop-in stops matching the service.
        if [ -e "$FIX/site-drift-on" ]; then
            val=/vault; [ "$v" != "$(cat "$FIX/site-drift-on")" ] || val=/elsewhere
            printf '[Service]\nEnvironment=Vault__RootPath=%s\n' "$val" > "$FIX/etc/knapper.service.d/site.conf"
        fi
        if [ -e "$FIX/health-dead" ]; then mv "$FIX/http/health" "$FIX/http/health.gone" 2>/dev/null; exit 0; fi
        if [ -e "$FIX/never-starts" ] && [ "$v" = "$(cat "$FIX/never-starts")" ]; then exit 0; fi
        st=ok
        if [ -e "$FIX/unhealthy" ] && [ "$v" = "$(cat "$FIX/unhealthy")" ]; then st=degraded; fi
        printf '{"status":"%s","version":"%s","vault":{"conflictFiles":[]},"sync":{"mutationsAllowed":true,"blockedReason":null}}' "$st" "$v" > "$FIX/http/health" ;;
esac
exit 0
EOF
cat > "$BIN/sendmail" <<'EOF'
#!/bin/sh
if [ -e "$FIX/sendmail-fails" ]; then cat > /dev/null; exit 75; fi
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
    # doctor fails when <three levels up>/doctor-fails-after exists: that is
    # <base> for an INSTALLED release and somewhere else for the staged copy,
    # so a test can fail the post-install doctor alone. verify needs the
    # variable only the credentials file supplies.
    cat > "$1/cli/knapper" <<EOF
#!/bin/sh
here=\$(cd "\$(dirname "\$0")" && pwd)
case "\$1" in
    version) echo $2 ;;
    doctor)
        [ -n "\${Vault__RootPath:-}" ] || { echo "FAIL  no environment"; exit 1; }
        [ ! -e "\$here/../../../doctor-fails-after" ] || { echo "FAIL  after install"; exit 1; }
        echo "ok    one"; echo "ok    two" ;;
    verify)
        printf '%s\\n' "\$*" >> "\$FIX/verify.log"
        [ "\${CF_TEST_TOKEN:-}" = from-env-file ] || { echo "0 ok, 1 failed, 0 skipped"; exit 1; }
        cat "\$FIX/verify-out" 2>/dev/null || echo "17 ok, 0 failed, 0 skipped"
        exit "\$(cat "\$FIX/verify-rc" 2>/dev/null || echo 0)" ;;
esac
EOF
    printf '#!/bin/sh\n' > "$1/mcp/Knapper.Mcp"
    chmod +x "$1/cli/knapper" "$1/mcp/Knapper.Mcp"
    cp "$ROOT/ops/check-installed.sh" "$ROOT/ops/activate-release.sh" "$ROOT/ops/site-conf.sh" "$1/ops/"
    printf '[Service]\nExecStart=/x\n' > "$1/ops/systemd/knapper.service"
    printf 'rotate 4\n' > "$1/ops/logrotate/knapper-sync-log"
    printf 'monitor v1\n' > "$1/ops/monitor/knapper-monitor.sh"
}

# new_case <name> — a healthy host on $RUN with a good $NEW published. The
# config is report mode unless CASE_MODE=apply.
CASE_MODE=report
new_case() {
    FIX="$TMPROOT/$CASE_MODE-$1"; export FIX
    BASE="$FIX/opt"; ETC="$FIX/etc"; LR="$FIX/logrotate"; STATE="$FIX/state"
    mkdir -p "$FIX/http" "$BASE/releases" "$ETC" "$LR"
    tree "$BASE/releases/$RUN" "$RUN"
    ln -s "releases/$RUN" "$BASE/current"
    cp "$BASE/current/ops/systemd/knapper.service" "$ETC/"
    cp "$BASE/current/ops/logrotate/knapper-sync-log" "$LR/"
    # The site drop-in, carrying what $FIX/environ says the service runs with.
    mkdir -p "$ETC/knapper.service.d"
    printf '[Service]\nEnvironment=Vault__RootPath=/vault\n' > "$ETC/knapper.service.d/site.conf"
    printf 'UPDATE_REPO=owner/knapper\nUPDATE_MAILTO=ops@example.com\n' > "$FIX/conf"
    if [ "$CASE_MODE" = apply ]; then
        printf 'UPDATE_MODE=apply\nUPDATE_VERIFY_URL=https://mcp.example.com/\nUPDATE_VERIFY_ENV=%s\nUPDATE_HEALTH_WAIT=4\nUPDATE_HEALTH_POLL=0\n' "$FIX/verify.env" >> "$FIX/conf"
    fi
    echo 'CF_TEST_TOKEN=from-env-file' > "$FIX/verify.env"
    echo "$BASE/current/mcp/Knapper.Mcp" > "$FIX/execstart"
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
    : > "$FIX/gh.log"; : > "$FIX/systemctl.log"
    OUT=$(PATH="$BIN:$PATH" "$SCRIPT" --config "$FIX/conf" --base "$BASE" --state-dir "$STATE" \
        --health-url http://127.0.0.1:1/health --systemd-dir "$ETC" --logrotate-dir "$LR" \
        --environ "$FIX/environ" "$@" 2>&1)
    STATUS=$?
}
# Everything the service uses: the install tree and /etc.
snapshot() { ( cd "$FIX" && find opt etc logrotate | sort | xargs ls -ld | awk '{ print $1, $5, $NF }' ); }
restarts() { grep -c '^restart ' "$FIX/systemctl.log" 2>/dev/null || true; }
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

# ---- 4b. a waiting minor is announced once --------------------------------
new_case minor_mail; releases v1.4.2; run
[ "$(mails)" = 1 ] || fail "minor_mail setup: $(mails) mails"
releases v1.4.2 v1.5.0
run --no-mail
[ "$(mails)" = 1 ] || fail "--no-mail announced a minor"
run
[ "$(mails)" = 2 ] || fail "a new minor was not announced (or a --no-mail run used it up): $(mails) mails"
grep -q '^Subject:.*1\.5\.0 is out and needs a guided deploy' "$FIX/mailbox" || fail "the announcement's subject does not name the minor"
run; releases v1.4.2 v1.5.0 v1.5.1; run
[ "$(mails)" = 2 ] || fail "the same minor was announced again (now $(mails))"
releases v1.4.2 v1.5.1 v1.6.0; run
[ "$(mails)" = 3 ] || fail "the NEXT minor was not announced (now $(mails))"
# With a changed verdict it rides in that mail's subject: one mail, not two.
new_case minor_with; releases v1.4.2 v1.4.3 v1.5.0; run
[ "$(mails)" = 1 ] || fail "a candidate plus a minor sent $(mails) mails, expected 1"
grep -q '^Subject:.*WOULD INSTALL.*1\.5\.0 is out' "$FIX/mailbox" || fail "the minor is not in the subject of the verdict's mail"
run; [ "$(mails)" = 1 ] || fail "the minor was mailed again after riding along"
# A mailer that fails has announced nothing: tried again next time.
new_case minor_broken; releases v1.4.2 v1.5.0
mv "$BIN/sendmail" "$BIN/sendmail.ok"; printf '#!/bin/sh\ncat >/dev/null\nexit 1\n' > "$BIN/sendmail"; chmod +x "$BIN/sendmail"
run
[ "$STATUS" -eq 0 ] || fail "a failing mailer changed the exit status to $STATUS"
mv "$BIN/sendmail.ok" "$BIN/sendmail"
run
[ "$(mails)" = 1 ] || fail "an announcement whose mail FAILED was not retried ($(mails) mails)"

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
    [ "$(restarts)" = 0 ] || fail "$1: the service was restarted on a refusal"
}
health() { printf '%s' "$1" > "$FIX/http/health"; }

refusal_cases() {
# the site drop-in must reproduce what the service is running with
new_case h_site; printf '[Service]\nEnvironment=Vault__RootPath=/elsewhere\n' > "$ETC/knapper.service.d/site.conf"
refused "a site drop-in the service is not running with" "site drop-in does not reproduce"
new_case h_site_dropped; printf '[Service]\n' > "$ETC/knapper.service.d/site.conf"
refused "a site drop-in that lost a value the service runs with" "site drop-in does not reproduce"
new_case h_site_none; rm -r "$ETC/knapper.service.d"
refused "no site drop-in" "site drop-in does not reproduce"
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
}
# Every refusal holds in BOTH modes: apply adds steps after the checks, it
# does not get to skip one.
CASE_MODE=report; refusal_cases
CASE_MODE=apply; refusal_cases
CASE_MODE=report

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
# Apply is refused outright without the means to PROVE the result.
run --apply
[ "$STATUS" -eq 2 ] || fail "--apply with no UPDATE_VERIFY_URL exited $STATUS, expected 2: $OUT"
[ ! -e "$STATE" ] || fail "an unconfigured --apply did something before refusing"
printf 'UPDATE_REPO=owner/knapper\nUPDATE_MODE=apply\nUPDATE_VERIFY_URL=https://mcp.example.com/\nUPDATE_VERIFY_ENV=%s\n' "$FIX/absent.env" > "$FIX/conf"
run; [ "$STATUS" -eq 2 ] || fail "apply with an unreadable UPDATE_VERIFY_ENV exited $STATUS, expected 2"
printf 'UPDATE_REPO=owner/knapper\nUPDATE_MODE=apply\nUPDATE_VERIFY_URL=http://127.0.0.1:3535/\nUPDATE_VERIFY_ENV=%s\n' "$FIX/verify.env" > "$FIX/conf"
run; [ "$STATUS" -eq 2 ] || fail "apply with a non-https (loopback) verify URL exited $STATUS, expected 2"
printf 'UPDATE_REPO=owner/knapper\nUPDATE_MODE=sometimes\n' > "$FIX/conf"
run; [ "$STATUS" -eq 2 ] || fail "UPDATE_MODE=sometimes exited $STATUS, expected 2"
[ ! -e "$STATE" ] || fail "a bad configuration did something before refusing"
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

# ---- 9. report mode has no hands ------------------------------------------
# The default, and --report over an apply config: a good candidate, and not
# one restart, link move or file under the install base.
new_case hands; before=$(snapshot); run
[ "$(restarts)" = 0 ] || fail "report mode restarted the service"
[ "$(snapshot)" = "$before" ] || fail "report mode changed the install tree"
CASE_MODE=apply; new_case hands_flag; CASE_MODE=report
before=$(snapshot); run --report
case "$OUT" in *"WOULD INSTALL $NEW"*) ;; *) fail "--report over an apply config did not just report: $OUT" ;; esac
[ "$(restarts)" = 0 ] || fail "--report over an apply config restarted the service"
[ "$(snapshot)" = "$before" ] || fail "--report over an apply config changed the install tree"

# ---- 10. apply: the good path ----------------------------------------------
CASE_MODE=apply
etc_snapshot() { ( cd "$FIX" && find etc logrotate -type f | sort | xargs cat | cksum ); }
on_release() { [ "$(readlink "$BASE/current")" = "releases/$1" ] && [ "$(jq -r .version "$FIX/http/health")" = "$1" ]; }

new_case a_good; etc_before=$(etc_snapshot)
run
[ "$STATUS" -eq 0 ] || fail "apply of a good candidate exited $STATUS: $OUT"
case "$OUT" in *"INSTALLED $NEW over $RUN"*) ;; *) fail "no INSTALLED verdict: $OUT" ;; esac
on_release "$NEW" || fail "after apply the host is not on $NEW (current=$(readlink "$BASE/current"))"
[ "$(readlink "$BASE/previous")" = "releases/$RUN" ] || fail "previous does not name the release that was running"
[ -d "$BASE/releases/$RUN" ] || fail "apply removed the old release — that is the rollback"
[ -f "$BASE/$TAR" ] || fail "the tarball was not kept beside the releases"
[ "$(restarts)" = 1 ] || fail "a clean apply restarted $(restarts) times, expected 1"
[ "$(etc_snapshot)" = "$etc_before" ] || fail "apply wrote to /etc"
[ ! -e "$STATE/applying" ] || fail "the in-progress marker was left after a clean apply"
[ ! -e "$BASE/releases/$NEW.partial" ] || fail "a .partial directory was left behind"
grep -q -- "--url https://mcp.example.com/ --expect-this-version --expect-access" "$FIX/verify.log" \
    || fail "verify was not run through the public URL with both expectations: $(cat "$FIX/verify.log" 2>/dev/null)"
[ "$(mails)" = 1 ] || fail "a clean apply sent $(mails) mails, expected 1"
grep -q "INSTALLED" "$FIX/mailbox" || fail "the mail does not say INSTALLED"
# The next morning: up to date, the same answer — no second mail, no restart.
run
[ "$STATUS" -eq 0 ] || fail "the run after an apply exited $STATUS: $OUT"
case "$OUT" in *"up to date"*) ;; *) fail "the run after an apply is not 'up to date': $OUT" ;; esac
[ "$(mails)" = 1 ] || fail "'up to date' after an install mailed again"
[ "$(restarts)" = 0 ] || fail "the run after an apply restarted the service"

# An identical, already-unpacked release directory is used; a different one is not.
new_case a_reuse; mkdir -p "$BASE/releases/$NEW"; ( cd "$FIX/cand" && tar -cf - . ) | ( cd "$BASE/releases/$NEW" && tar -xf - )
run
[ "$STATUS" -eq 0 ] || fail "an identical pre-unpacked release was not used: $OUT"
on_release "$NEW" || fail "apply over an identical pre-unpacked release did not land on $NEW"
new_case a_foreign; mkdir -p "$BASE/releases/$NEW/cli"; echo other > "$BASE/releases/$NEW/cli/knapper"
refused "a different tree already at releases/<new>" "not identical to the verified release"
on_release "$RUN" || fail "a foreign release directory moved the host off $RUN"

# The restart must load what the link points at.
new_case a_exec; echo /opt/elsewhere/mcp/Knapper.Mcp > "$FIX/execstart"
refused "a unit that does not run from current/" "does not run"
[ ! -e "$BASE/releases/$NEW" ] || fail "a refused apply unpacked into releases/"

# Apply takes patches only.
new_case a_minor; releases v1.4.2 v1.5.0
run
[ "$(restarts)" = 0 ] || fail "apply mode restarted for a newer MINOR"
on_release "$RUN" || fail "apply mode took a newer MINOR"

# ---- 11. apply: every failure after the switch rolls back -------------------
# rolled_back <case> <fragment> — after the case's setup.
rolled_back() {
    _etc=$(etc_snapshot)
    run
    [ "$STATUS" -eq 1 ] || fail "$1: exited $STATUS, expected 1: $OUT"
    case "$OUT" in *"ROLLED BACK"*"$2"*) ;; *) fail "$1: no ROLLED BACK verdict naming '$2': $OUT" ;; esac
    case "$OUT" in *"INSTALLED $NEW"*) fail "$1: reported INSTALLED" ;; esac
    on_release "$RUN" || fail "$1: the host is not back on $RUN (current=$(readlink "$BASE/current"), health=$(jq -r .version "$FIX/http/health" 2>/dev/null))"
    [ "$(restarts)" = 2 ] || fail "$1: $(restarts) restarts, expected exactly 2 (onto the new build, back to the old)"
    [ -e "$STATE/failed-$NEW" ] || fail "$1: the candidate was not marked failed"
    [ ! -e "$STATE/applying" ] || fail "$1: the in-progress marker was left after a completed rollback"
    [ "$(mails)" = 1 ] || fail "$1: $(mails) mails, expected 1"
    # The next morning: refused, NOT tried again — no restart, no second mail.
    run
    [ "$STATUS" -eq 1 ] || fail "$1: the run after a rollback exited $STATUS, expected 1"
    case "$OUT" in *"failed on this host and was rolled back"*) ;; *) fail "$1: the run after a rollback did not refuse the marked release: $OUT" ;; esac
    [ "$(restarts)" = 0 ] || fail "$1: a release that failed yesterday was restarted into again"
    [ "$(mails)" = 1 ] || fail "$1: the same failure mailed again the next day"
}
new_case r_restart; : > "$FIX/restart-fails-once"
rolled_back "a restart that fails" "restart knapper.service failed"
new_case r_never; echo "$NEW" > "$FIX/never-starts"
rolled_back "a new build that never answers /health" "did not report $NEW"
new_case r_unhealthy; echo "$NEW" > "$FIX/unhealthy"
rolled_back "a new build whose /health is not ok" "did not report $NEW"
new_case r_doctor; : > "$BASE/doctor-fails-after"
rolled_back "a doctor that fails on the running build" "doctor failed"
new_case r_verify; echo 1 > "$FIX/verify-rc"; echo "16 ok, 1 failed, 0 skipped" > "$FIX/verify-out"
rolled_back "a failed public verify" "verify through the public URL"
# A skip is a check that did not run: exit 0 with a skip is not a pass.
new_case r_skip; echo "16 ok, 0 failed, 1 skipped" > "$FIX/verify-out"
rolled_back "a public verify with a skipped check" "verify through the public URL"
# Credentials that are not supplied fail verify; they must come from the file.
new_case r_creds; : > "$FIX/verify.env"
rolled_back "verify without its credentials" "verify through the public URL"
new_case r_etc; echo "$NEW" > "$FIX/etc-drift-on"
rolled_back "check-installed failing on the running build" "check-installed.sh failed"

# Clearing the mark is a person's decision, and it is honoured.
new_case r_retry; echo 1 > "$FIX/verify-rc"; run
rm "$FIX/verify-rc" "$STATE/failed-$NEW"
run
[ "$STATUS" -eq 0 ] || fail "a retry after the mark was cleared exited $STATUS: $OUT"
on_release "$NEW" || fail "a retry after the mark was cleared did not install"

# ---- 12. apply: a rollback that does not come back, and an interrupted run --
new_case d_dead; : > "$FIX/health-dead"
run
[ "$STATUS" -eq 1 ] || fail "a failed rollback exited $STATUS, expected 1"
case "$OUT" in *"ROLLBACK FAILED"*) ;; *) fail "a failed rollback was not called one: $OUT" ;; esac
case "$OUT" in *"ROLLED BACK —"*) fail "a failed rollback claimed to have rolled back" ;; esac
[ -e "$STATE/applying" ] || fail "a failed rollback removed the in-progress marker"
grep -q "ROLLBACK FAILED" "$FIX/mailbox" || fail "a failed rollback did not mail"
# The next run does not guess: it refuses until a person has looked.
mv "$FIX/http/health.gone" "$FIX/http/health"; rm "$FIX/health-dead"
run
[ "$STATUS" -eq 1 ] || fail "a run over an interrupted apply exited $STATUS, expected 1"
case "$OUT" in *"earlier apply was interrupted"*) ;; *) fail "an interrupted apply was not refused: $OUT" ;; esac
[ "$(restarts)" = 0 ] || fail "a run over an interrupted apply restarted the service"

# ---- 13. retention: the running release and its rollback stay ---------------
OLD_A=1.4.0+g2222222; OLD_B=1.4.1+g3333333; OLD_MINOR=1.3.99+g4444444
NEWER_PATCH=1.4.10+g5555555; NEWER_MINOR=1.5.0+g6666666
# plant <version> — a release directory and its tarball, as a deploy leaves them.
plant() { tree "$BASE/releases/$1" "$1"; : > "$BASE/knapper-$1-linux-x64.tar.gz"; }
kept() { [ -d "$BASE/releases/$1" ] && [ -f "$BASE/knapper-$1-linux-x64.tar.gz" ]; }
gone() { [ ! -e "$BASE/releases/$1" ] && [ ! -e "$BASE/knapper-$1-linux-x64.tar.gz" ]; }
# clutter — everything retention could wrongly take, around a host on $RUN.
clutter() {
    : > "$BASE/knapper-$RUN-linux-x64.tar.gz"
    plant "$OLD_A"; plant "$OLD_B"; plant "$OLD_MINOR"
    # Newer than what runs: a release somebody unpacked for a guided deploy.
    # 1.4.10 is newer than 1.4.3 only when patches are compared as numbers.
    plant "$NEWER_PATCH"; plant "$NEWER_MINOR"
    # Names that are not exactly a release's.
    mkdir -p "$BASE/releases/scratch" "$BASE/releases/$OLD_A.partial" "$FIX/elsewhere"
    : > "$BASE/knapper-old-linux-x64.tar.gz"; : > "$BASE/knapper-$OLD_A-linux-x64.tar.gz.part"; : > "$BASE/notes.txt"
    # A link with a release's name is not a release directory.
    ln -s "$FIX/elsewhere" "$BASE/releases/1.2.0+g7777777"
    : > "$FIX/elsewhere/keep"
}
bystanders_kept() {
    kept "$NEWER_PATCH" || fail "$1: a NEWER patch on disk (1.4.10 > the running patch) was removed"
    kept "$NEWER_MINOR" || fail "$1: a NEWER minor on disk was removed"
    [ -d "$BASE/releases/scratch" ] && [ -d "$BASE/releases/$OLD_A.partial" ] || fail "$1: a directory that is not named as a release was removed"
    [ -f "$BASE/knapper-old-linux-x64.tar.gz" ] && [ -f "$BASE/knapper-$OLD_A-linux-x64.tar.gz.part" ] && [ -f "$BASE/notes.txt" ] \
        || fail "$1: a file that is not named as a release tarball was removed"
    [ -L "$BASE/releases/1.2.0+g7777777" ] && [ -f "$FIX/elsewhere/keep" ] || fail "$1: a symlink in releases/ (or what it points at) was removed"
}
all_kept() {
    kept "$OLD_A" && kept "$OLD_B" && kept "$OLD_MINOR" || fail "$1: an older release was removed"
    bystanders_kept "$1"
}

# After a verified install: older releases go, current + previous stay.
new_case p_install; clutter
run
[ "$STATUS" -eq 0 ] || fail "apply with older releases on disk exited $STATUS: $OUT"
on_release "$NEW" || fail "apply with older releases on disk did not land on $NEW"
gone "$OLD_A" && gone "$OLD_B" && gone "$OLD_MINOR" || fail "older releases were left after a verified install: $(ls "$BASE" "$BASE/releases" | tr '\n' ' ')"
kept "$NEW" || fail "retention removed the RUNNING release or its tarball"
kept "$RUN" || fail "retention removed the ROLLBACK release or its tarball"
bystanders_kept "after an install"
for _what in "releases/$OLD_A/" "knapper-$OLD_B-linux-x64.tar.gz"; do
    case "$OUT" in *"pruned  $_what"*) ;; *) fail "the report does not name what was removed ($_what): $OUT" ;; esac
done
case "$OUT" in *"pruned  releases/$RUN"*|*"pruned  releases/$NEW"*) fail "the report says a kept release was pruned" ;; esac
# The rollback it kept still works: the link moves back and the tree is whole.
sh "$BASE/current/ops/activate-release.sh" --base "$BASE" --previous >/dev/null 2>&1 || fail "activate-release --previous failed after retention ran"
[ "$(readlink "$BASE/current")" = "releases/$RUN" ] && [ -x "$BASE/current/cli/knapper" ] || fail "the kept rollback release is not usable"

# A run that installs nothing deletes nothing — with a `previous`, with a
# stale one, or with none (then every older release is the only way back).
for _prev in "$OLD_A" none; do
    new_case "p_idle_$_prev"; releases v1.4.2 v1.4.1; clutter
    [ "$_prev" = none ] || ln -s "releases/$_prev" "$BASE/previous"
    before=$(snapshot)
    run
    [ "$STATUS" -eq 0 ] || fail "an up-to-date run with older releases exited $STATUS: $OUT"
    case "$OUT" in *"up to date"*) ;; *) fail "an up-to-date run with older releases is not 'up to date': $OUT" ;; esac
    [ "$(snapshot)" = "$before" ] || fail "an up-to-date run (previous: $_prev) removed or changed something"
    case "$OUT" in *"pruned  "*) fail "an up-to-date run says it pruned" ;; esac
done

# Retention needs the rollback it is keeping to be whole.
new_case p_rollback_broken; clutter; chmod -x "$BASE/releases/$RUN/mcp/Knapper.Mcp"
run
on_release "$NEW" || fail "an install over a release with a broken server binary did not land: $OUT"
all_kept "a rollback release that is not whole"
case "$OUT" in *"not a complete release"*) ;; *) fail "retention was skipped without saying why: $OUT" ;; esac

# Off means off, and anything that is not exactly "yes" is off.
for _v in no maybe; do
    new_case "p_off_$_v"; clutter; echo "UPDATE_PRUNE=$_v" >> "$FIX/conf"
    run
    on_release "$NEW" || fail "UPDATE_PRUNE=$_v: apply did not land on $NEW"
    all_kept "UPDATE_PRUNE=$_v"
    case "$OUT" in *"pruned  "*) fail "UPDATE_PRUNE=$_v: the report says something was pruned" ;; esac
done

# After a rollback nothing is removed: not the old releases, not the one that failed.
new_case p_rollback; clutter; echo 1 > "$FIX/verify-rc"
run
case "$OUT" in *"ROLLED BACK"*) ;; *) fail "the retention rollback case did not roll back: $OUT" ;; esac
all_kept "after a rollback"
[ -d "$BASE/releases/$NEW" ] || fail "a rolled-back release was removed — that is the evidence"
run
all_kept "the run after a rollback"

# Report mode deletes nothing, by config or by flag.
CASE_MODE=report
new_case p_report; clutter; before=$(snapshot)
run
case "$OUT" in *"WOULD INSTALL"*) ;; *) fail "report mode with older releases did not report: $OUT" ;; esac
[ "$(snapshot)" = "$before" ] || fail "report mode removed something"
new_case p_report_idle; releases v1.4.2; clutter; before=$(snapshot)
run
case "$OUT" in *"up to date"*) ;; *) fail "report mode, nothing newer: $OUT" ;; esac
[ "$(snapshot)" = "$before" ] || fail "report mode removed something on an up-to-date run"
CASE_MODE=apply
new_case p_flag_idle; releases v1.4.2; clutter; before=$(snapshot)
run --report
[ "$(snapshot)" = "$before" ] || fail "--report over an apply config removed something"

# ---- 14. the switch: its rollback is recorded, or it does not happen ---------
# not_switched <case> <fragment> — exit 1 saying why, the host exactly where
# it was, the service never restarted, nothing deleted, no marker left.
not_switched() {
    [ "$STATUS" -eq 1 ] || fail "$1: exited $STATUS, expected 1: $OUT"
    case "$OUT" in *"$2"*) ;; *) fail "$1: did not say '$2': $OUT" ;; esac
    case "$OUT" in *"INSTALLED $NEW"*) fail "$1: reported INSTALLED" ;; esac
    on_release "$RUN" || fail "$1: the host is not on $RUN (current=$(readlink "$BASE/current"))"
    [ "$(restarts)" = 0 ] || fail "$1: the service was restarted $(restarts) time(s)"
    [ ! -e "$STATE/applying" ] || fail "$1: the in-progress marker was left, though nothing was switched"
    [ -d "$BASE/releases/$RUN" ] || fail "$1: the running release was removed"
}
# `previous` cannot be written: activate-release.sh undoes its own switch.
new_case s_prev_fails; clutter; ln -s "releases/$OLD_A" "$BASE/previous"; : > "$FIX/ln-previous-fails"
run
not_switched "a previous link that cannot be written" "did not complete with its rollback recorded"
all_kept "a previous link that cannot be written"
[ "$(readlink "$BASE/previous")" = "releases/$OLD_A" ] || fail "a failed switch changed previous"
# An activate-release.sh that switches and exits 0 WITHOUT recording previous
# (what every release before this one shipped): the updater must not take its
# word. This is the case that used to end with the rollback deleted.
legacy_activate() {
    cat > "$1" <<'EOF'
#!/bin/sh
b=
while [ $# -gt 1 ]; do case "$1" in --base) b=$2; shift 2 ;; --expect-current) shift 2 ;; *) shift ;; esac; done
rm -f "$b/current"; /bin/ln -s "releases/$1" "$b/current"
echo "switched, but could not record previous" >&2
exit 0
EOF
}
new_case s_prev_legacy; clutter; ln -s "releases/$OLD_A" "$BASE/previous"
legacy_activate "$BASE/releases/$RUN/ops/activate-release.sh"
run
not_switched "a switch that did not record its rollback" "did not complete with its rollback recorded"
all_kept "a switch that did not record its rollback"
kept "$RUN" || fail "the release the host was on was removed after a switch that did not record it"

# ---- 15. another deploy lands while this run is working ----------------------
# other_deploy <hook-file> — a guided deploy of a newer MINOR completing.
other_deploy() {
    tree "$BASE/releases/$NEWER_MINOR" "$NEWER_MINOR"
    cat > "$1" <<EOF
#!/bin/sh
rm -f "$BASE/current"; /bin/ln -s "releases/$NEWER_MINOR" "$BASE/current"
printf '{"status":"ok","version":"$NEWER_MINOR","vault":{"conflictFiles":[]},"sync":{"mutationsAllowed":true,"blockedReason":null}}' > "$FIX/http/health"
EOF
    chmod +x "$1"
}
# left_alone <case> <fragment> — the other deploy's result stands.
left_alone() {
    [ "$STATUS" -eq 1 ] || fail "$1: exited $STATUS, expected 1: $OUT"
    case "$OUT" in *"$2"*) ;; *) fail "$1: did not say '$2': $OUT" ;; esac
    on_release "$NEWER_MINOR" || fail "$1: the host was moved off the release the other deploy installed (current=$(readlink "$BASE/current")) — a silent downgrade across a minor"
    [ "$(restarts)" = 0 ] || fail "$1: the service was restarted $(restarts) time(s) over somebody else's deploy"
    [ ! -e "$STATE/applying" ] || fail "$1: the in-progress marker was left, though this run switched nothing"
    [ ! -e "$BASE/previous" ] || fail "$1: previous was written over somebody else's deploy"
}
# While the candidate is being verified: caught by the last look before the switch.
new_case g_early; other_deploy "$FIX/gh-hook"
run
left_alone "a deploy during verification" "no longer running $RUN"
# After that last look, before the switch: caught by --expect-current.
new_case g_late; other_deploy "$FIX/date-hook"
run
[ -e "$FIX/date-hook.done" ] || fail "the late-deploy fixture never fired"
left_alone "a deploy between the last look and the switch" "is now 'releases/$NEWER_MINOR'"

# ---- 16. the records an install depends on -----------------------------------
# No in-progress marker, no switch.
new_case m_applying; mkdir -p "$STATE/applying.tmp"
run
not_switched "an in-progress marker that cannot be written" "could not write"
# A failure that cannot be remembered is not retried tomorrow: the
# in-progress marker stays and every run refuses.
new_case m_failed; mkdir -p "$STATE"; ln -s "$FIX/nowhere/mark" "$STATE/failed-$NEW"; echo 1 > "$FIX/verify-rc"
run
[ "$STATUS" -eq 1 ] || fail "an unrecordable failure exited $STATUS, expected 1"
case "$OUT" in *"ROLLED BACK"*"could NOT be recorded"*) ;; *) fail "an unrecordable failure was not reported as one: $OUT" ;; esac
on_release "$RUN" || fail "an unrecordable failure did not roll back"
[ -e "$STATE/applying" ] || fail "an unrecordable failure removed the in-progress marker — tomorrow would install it again"
run
[ "$STATUS" -eq 1 ] || fail "the run after an unrecordable failure exited $STATUS, expected 1"
case "$OUT" in *"earlier apply was interrupted"*) ;; *) fail "the run after an unrecordable failure did not refuse: $OUT" ;; esac
[ "$(restarts)" = 0 ] || fail "the run after an unrecordable failure restarted the service"

# The site drop-in is checked again on the new build.
new_case r_site; echo "$NEW" > "$FIX/site-drift-on"
rolled_back "a site drop-in that stops matching on the new build" "site drop-in does not reproduce"

# ---- 17. a mail that was not delivered is still owed --------------------------
CASE_MODE=report
new_case n_fail; : > "$FIX/sendmail-fails"
run
[ "$STATUS" -eq 0 ] || fail "a failed mail changed the exit status to $STATUS"
[ ! -s "$FIX/mailbox" ] || fail "the failing-mail fixture delivered"
case "$OUT" in *"FAILED"*) ;; *) fail "a failed mail was not reported in the run's output: $OUT" ;; esac
rm "$FIX/sendmail-fails"
run
[ "$(mails)" = 1 ] || fail "a mail that failed was not sent on the next run ($(mails) delivered)"
run
[ "$(mails)" = 1 ] || fail "a delivered verdict was mailed again"
new_case n_nomail
run --no-mail
[ ! -s "$FIX/mailbox" ] || fail "--no-mail mailed"
run
[ "$(mails)" = 1 ] || fail "a verdict first seen under --no-mail was never mailed ($(mails) delivered)"
# A host upgraded from the one-record scheme was told its last verdict.
new_case n_legacy
run
rm "$STATE/last-notified"
run
[ "$(mails)" = 1 ] || fail "a host with only last-verdict was mailed its old verdict again"
CASE_MODE=report

if [ "$FAILURES" -ne 0 ]; then
    echo "knapper-update: $FAILURES assertion(s) failed" >&2
    exit 1
fi
exit 0
