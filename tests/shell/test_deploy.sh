#!/bin/sh
# Tests for ops/deploy.sh — the guided upgrade harness.
#
# Two kinds of claim are worth pinning here. First, the file is SITE-AGNOSTIC:
# it lives in a public repo, and a deployment's hostname, address or URL
# pasted in "just for now" is published the moment it is pushed. That cannot
# be tested by listing the forbidden values (the list would publish them), so
# it is tested by SHAPE: no private or routable IPv4, no hostname outside the
# reserved example domains. Second, the checks that decide whether a restart
# may proceed — the ones whose failure is silent — behave as documented, alone
# and in whole runs against a fixture host.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/ops/deploy.sh"
EXAMPLE="$ROOT/ops/deploy.env.example"
FAILURES=0
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

fail() {
    echo "   FAIL: $1" >&2
    FAILURES=$((FAILURES + 1))
}

# Run bash with the script's functions loaded (its main never runs).
lib() {
    KNAPPER_DEPLOY_LIB=1 bash -c 'set -euo pipefail; DRY_RUN=0; . "$0"; '"$1" "$SCRIPT" 2>&1
}

# ── site-agnostic, by shape ─────────────────────────────────────────────────
for f in "$SCRIPT" "$EXAMPLE"; do
    name=$(basename "$f")
    # Any IPv4 literal other than loopback, 0.0.0.0 and the three
    # documentation ranges (RFC 5737).
    ips=$(grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$f" \
        | grep -vE '^(127\.0\.0\.1|0\.0\.0\.0|192\.0\.2\.[0-9]+|198\.51\.100\.[0-9]+|203\.0\.113\.[0-9]+)$' || true)
    [ -z "$ips" ] || fail "$name carries a real-looking IPv4 address: $(echo $ips)"
    # Any WHOLE dotted token whose last label is a real TLD, other than the
    # reserved example domains. Judged on the whole token so a key like
    # LIBARCHIVE.xattr.com.apple (a tar metadata name) is not read as a host,
    # and file names (deploy.env, *.sh, *.tar.gz) never qualify.
    hosts=$(grep -oE '[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+' "$f" \
        | grep -E '\.(com|net|org|io|dev|app|lan|local|home|internal|arpa|cloud|me|co|uk|de)$' \
        | grep -vE '(^|\.)example\.(com|net|org)$' || true)
    [ -z "$hosts" ] || fail "$name carries a real-looking hostname: $(echo $hosts)"
done

# ── REQUIRED_ENV against a unit's Environment= rendering ────────────────────
# systemctl show renders an assignment whose value has spaces in quotes.
UNIT='Vault__RootPath=/v Vault__ArchivedPrefixes__0=Archive "Conventions__Style=a b c" Conventions__NoNewTags=true'

out=$(lib 'REQUIRED_ENV=("Vault__ArchivedPrefixes__0=Archive" "Conventions__Style" "Conventions__NoNewTags=true"); check_required_env '"'$UNIT'"' && echo PASSED')
case "$out" in *PASSED*) ;; *) fail "exact and presence-only entries that ARE present did not pass: $out" ;; esac
case "$out" in *"present: Conventions__Style (presence-only)"*) ;; *) fail "a quoted value with spaces was not recognised as present: $out" ;; esac

out=$(lib 'REQUIRED_ENV=("Vault__ArchivedPrefixes__0=Old"); check_required_env '"'$UNIT'"' || echo REFUSED')
case "$out" in *MISMATCH*REFUSED*) ;; *) fail "a WRONG value must be reported as a mismatch and refuse: $out" ;; esac

out=$(lib 'REQUIRED_ENV=("Conventions__NewNoteFolder"); check_required_env '"'$UNIT'"' || echo REFUSED')
case "$out" in *MISSING*REFUSED*) ;; *) fail "an absent presence-only key must refuse: $out" ;; esac

# A key that merely ENDS with the required one is not it.
out=$(lib 'REQUIRED_ENV=("Tags=true"); check_required_env '"'$UNIT'"' || echo REFUSED')
case "$out" in *REFUSED*) ;; *) fail "a suffix match (Conventions__NoNewTags) was taken for Tags: $out" ;; esac

out=$(lib 'REQUIRED_ENV=("X=1"); check_required_env "" || true')
case "$out" in *"no usable environment"*) ;; *) fail "an empty environment (unit missing or not loaded) must stop the run: $out" ;; esac

# ── REQUIRED_ENV validation ─────────────────────────────────────────────────
out=$(lib 'REQUIRED_ENV=("Conventions__Style=a b"); required_env_problems || echo INVALID')
case "$out" in *"bare 'Conventions__Style'"*INVALID*) ;; *) fail "an exact entry with whitespace must be refused with the bare-key fix: $out" ;; esac
out=$(lib 'REQUIRED_ENV=("1BAD=x"); required_env_problems || echo INVALID')
case "$out" in *INVALID*) ;; *) fail "an entry without a valid variable name must be refused: $out" ;; esac

# ── doctor's "(none)" is a refusal for a required knob ──────────────────────
out=$(lib 'REQUIRED_ENV=("Conventions__NoNewTags=true"); check_doctor_output "ok    Conventions parse (none)" || echo REFUSED')
case "$out" in *REFUSED*) ;; *) fail "doctor parsing no conventions must refuse when one is required: $out" ;; esac
out=$(lib 'REQUIRED_ENV=("Vault__ArchivedPrefixes__0=Archive"); check_doctor_output "ok    Vault:ArchivedPrefixes parses (none)" || echo REFUSED')
case "$out" in *REFUSED*) ;; *) fail "doctor parsing no archived prefixes must refuse when one is required: $out" ;; esac
out=$(lib 'REQUIRED_ENV=("Conventions__NoNewTags=true"); check_doctor_output "ok    Conventions parse (no-new-tags)" && echo PASSED')
case "$out" in *PASSED*) ;; *) fail "a parsed convention must pass: $out" ;; esac

# ── retention never drops the rollback target ───────────────────────────────
out=$(lib 'retention_drops a.tgz b.tgz /o/a.tgz /o/b.tgz /o/c.tgz')
[ "$out" = "/o/c.tgz" ] || fail "retention must drop exactly the tarballs outside the keep pair: '$out'"
# A re-deploy of the running version makes both keeps the SAME file; the real
# previous build would then be dropped. Nothing may be.
out=$(lib 'retention_drops a.tgz a.tgz /o/a.tgz /o/prev.tgz')
[ -z "$out" ] || fail "a re-deploy of the running version must prune nothing (the rollback target is unknown): '$out'"

# The deletion command keeps `--` a separate word, whatever spacing the DROP
# list arrives with (fused, `rm -f --/opt/…` is an unknown option to rm).
out=$(lib 'prune_command $(retention_drops a.tgz b.tgz /o/a.tgz /o/b.tgz /o/c.tgz /o/d.tgz | tr "\n" " ")')
[ "$out" = "rm -f -- /o/c.tgz /o/d.tgz" ] || fail "prune command is malformed: '$out'"

# ── the refusal path: `prune` is the only action that deletes ───────────────
# Args: VERIFY_OK DRY_RUN NO_PRUNE KEEP_A KEEP_B DROP...
check_action() {
    got=$(lib "retention_action $1")
    [ "$got" = "$2" ] || fail "retention_action $1 → '$got', expected '$2'"
}
check_action "1 0 0 a b /o/c" prune
check_action "0 0 0 a b /o/c" unverified      # verify did not pass in THIS run
check_action "1 1 0 a b /o/c" dry-run
check_action "0 1 0 a b /o/c" dry-run
check_action "1 0 1 a b /o/c" no-prune
check_action "1 0 0 a b" nothing
check_action "1 0 0 a a /o/prev" same-version  # rollback target unknown
check_action "0 1 1 a a /o/prev" same-version
# Exhaustive: across every flag combination, prune appears exactly once.
prunes=0
for v in 0 1; do for d in 0 1; do for n in 0 1; do
    [ "$(lib "retention_action $v $d $n a b /o/c")" = prune ] && prunes=$((prunes + 1))
done; done; done
[ "$prunes" -eq 1 ] || fail "prune is reachable from $prunes flag combinations; only verified+real+no --no-prune may reach it"

# ── §11b end to end, against a fixture install dir ──────────────────────────
# The table above is the DECISION; this runs the block that acts on it —
# retention_step through the real ct, with ssh stubbed to run the remote
# command locally — so a branch that printed its refusal and deleted anyway
# fails here. Four fixture tarballs; the running build is 0.11.2, so with
# 0.11.1 as the rollback target the DROP set is 0.9.0 and 0.10.0.
FIX_ALL="knapper-0.10.0-linux-x64.tar.gz knapper-0.11.1-linux-x64.tar.gz knapper-0.11.2-linux-x64.tar.gz knapper-0.9.0-linux-x64.tar.gz"
SSHLOG="$TMPROOT/ssh.log"
FIX="$TMPROOT/install"  # fixed: retention_run executes in a $(…) subshell
# Args: VERIFY_OK DRY_RUN NO_PRUNE CUR_VER; stdin is the gate answer.
retention_run() {
    rm -rf "$FIX"; mkdir -p "$FIX"
    for f in $FIX_ALL; do : > "$FIX/$f"; done
    : > "$SSHLOG"
    SSHLOG="$SSHLOG" KNAPPER_DEPLOY_LIB=1 bash -c '
        set -euo pipefail; . "$0"
        INSTALL_DIR=$1 VERIFY_OK=$2 DRY_RUN=$3 NO_PRUNE=$4 CUR_VER=$5
        ART=artifacts/knapper-0.11.2-linux-x64.tar.gz
        SSH_OPTS=(); CT_SSH=fixture-host
        ssh() {
            while [ "$1" != "$CT_SSH" ]; do shift; done; shift
            printf "%s\n" "$*" >> "$SSHLOG"; bash -c "$*"
        }
        retention_step' "$SCRIPT" "$FIX" "$@" 2>&1
}
remaining() { ls "$FIX" | tr '\n' ' ' | sed 's/ $//'; }
untouched() {  # CASE OUTPUT
    [ "$(remaining)" = "$FIX_ALL" ] || fail "$1: tarballs were deleted — left: $(remaining)"
    ! grep -q 'rm ' "$SSHLOG" || fail "$1: a deletion was sent to the host: $(cat "$SSHLOG")"
    case "$2" in *"type yes"*) fail "$1: reached the delete gate" ;; esac
}

out=$(retention_run 0 0 0 0.11.1 </dev/null)
case "$out" in *"REFUSING to prune"*) ;; *) fail "unverified: no refusal printed: $out" ;; esac
for v in 0.9.0 0.10.0; do
    case "$out" in *"DROP  knapper-$v-"*) ;; *) fail "unverified: the plan must still print (DROP $v): $out" ;; esac
done
untouched unverified "$out"

out=$(retention_run 0 1 0 0.11.1 </dev/null)
case "$out" in *"plan only, nothing deleted"*) ;; *) fail "dry-run: no plan-only line: $out" ;; esac
untouched dry-run "$out"

out=$(retention_run 1 0 1 0.11.1 </dev/null)
case "$out" in *"--no-prune: nothing deleted"*) ;; *) fail "no-prune: no warning: $out" ;; esac
untouched no-prune "$out"

out=$(retention_run 1 0 0 0.11.2 </dev/null)
case "$out" in *"nothing is pruned"*) ;; *) fail "same-version: no warning: $out" ;; esac
case "$out" in *DROP*) fail "same-version: a DROP list was printed: $out" ;; esac
untouched same-version "$out"

# Verified, but the operator declines the gate.
out=$(echo no | retention_run 1 0 0 0.11.1)
case "$out" in *"aborted at gate"*) ;; *) fail "declined gate: no abort: $out" ;; esac
[ "$(remaining)" = "$FIX_ALL" ] || fail "declined gate: tarballs were deleted — left: $(remaining)"
! grep -q 'rm ' "$SSHLOG" || fail "declined gate: a deletion was sent to the host"

# Positive control: the fixture can see a deletion, and only DROP goes.
out=$(echo yes | retention_run 1 0 0 0.11.1)
[ "$(remaining)" = "knapper-0.11.1-linux-x64.tar.gz knapper-0.11.2-linux-x64.tar.gz" ] \
    || fail "verified prune must leave exactly the keep pair — left: $(remaining); output: $out"
grep -q '^rm -f -- ' "$SSHLOG" || fail "verified prune sent no rm: $(cat "$SSHLOG")"

# ── release directories follow the same keep pair ───────────────────────────
out=$(lib 'release_dir_drops 1.2.4+gabcdef0 1.2.3+g0123456 1.2.2+g1111111 1.2.3+g0123456 1.2.4+gabcdef0 1.0.0' | tr '\n' ' ')
[ "$out" = "1.2.2+g1111111 1.0.0 " ] || fail "release_dir_drops must drop exactly the versions outside the keep pair: '$out'"
out=$(lib 'release_dir_drops 1.2.4+gabcdef0 1.2.4+gabcdef0 1.2.3+g0123456 1.2.4+gabcdef0')
[ -z "$out" ] || fail "a same-version re-deploy must drop no directory: '$out'"
# A name that is not a version is never offered for deletion: it is not this
# script's, and it would be interpolated into rm -rf.
out=$(lib 'release_dir_drops a b 1.2.2+g1111111.partial lost+found .. "1.2.2+g1111111 /etc" 1.2.3+g0123456.dirty' | tr '\n' ' ')
[ -z "$out" ] || fail "release_dir_drops offered a non-version name: '$out'"
out=$(lib 'prune_dirs_command /o/releases 1.2.2+g1111111 1.0.0')
[ "$out" = "rm -rf -- /o/releases/1.2.2+g1111111 /o/releases/1.0.0" ] || fail "prune_dirs_command is malformed: '$out'"
out=$(lib 'prune_dirs_command /o/releases ../../etc && echo BUILT' || true)
case "$out" in *BUILT*) fail "prune_dirs_command built an rm for a non-version: $out" ;; esac

# ── §11b with release directories and the pre-0.19 in-place tree ────────────
# Running build 0.11.2 (just verified), rollback target 0.11.1.
DFIX="$TMPROOT/install-dirs"
dirs_run() { # VERIFY_OK DRY_RUN NO_PRUNE CUR_VER; stdin = gate answer
    : > "$SSHLOG"
    SSHLOG="$SSHLOG" KNAPPER_DEPLOY_LIB=1 bash -c '
        set -euo pipefail; . "$0"
        INSTALL_DIR=$1 VERIFY_OK=$2 DRY_RUN=$3 NO_PRUNE=$4 CUR_VER=$5
        ART=artifacts/knapper-0.11.2-linux-x64.tar.gz
        SSH_OPTS=(); CT_SSH=fixture-host
        ssh() {
            while [ "$1" != "$CT_SSH" ]; do shift; done; shift
            printf "%s\n" "$*" >> "$SSHLOG"; bash -c "$*"
        }
        retention_step' "$SCRIPT" "$DFIX" "$@" 2>&1
}
dirs_fixture() { # with_legacy(0|1) release-dir...
    rm -rf "$DFIX"; mkdir -p "$DFIX/releases"
    _legacy=$1; shift
    for v in "$@"; do mkdir -p "$DFIX/releases/$v/mcp"; : > "$DFIX/releases/$v/mcp/Knapper.Mcp"; done
    for v in 0.11.1 0.11.2; do : > "$DFIX/knapper-$v-linux-x64.tar.gz"; done
    if [ "$_legacy" = 1 ]; then mkdir -p "$DFIX/cli" "$DFIX/mcp" "$DFIX/ops"; : > "$DFIX/mcp/Knapper.Mcp"; : > "$DFIX/._cli"; fi
}
have() { ls -A "$DFIX" "$DFIX/releases" 2>/dev/null | tr '\n' ' '; }

# Old release directories go with the prune; the keep pair's stay; a stray
# name is left alone and never reaches rm.
dirs_fixture 0 0.10.0 0.11.1 0.11.2 0.11.0.partial
out=$(echo yes | dirs_run 1 0 0 0.11.1)
[ ! -e "$DFIX/releases/0.10.0" ] || fail "an old release directory survived a verified prune: $out"
[ -d "$DFIX/releases/0.11.1" ] && [ -d "$DFIX/releases/0.11.2" ] || fail "a KEEP release directory was deleted: $(have)"
[ -d "$DFIX/releases/0.11.0.partial" ] || fail "a non-version directory was deleted: $(have)"
grep -q 'partial' "$SSHLOG" && fail "a non-version name reached a remote command: $(cat "$SSHLOG")"

# Refusals delete no directory either.
for mode in "0 0 0" "1 1 0" "1 0 1"; do
    dirs_fixture 0 0.10.0 0.11.1 0.11.2
    # shellcheck disable=SC2086
    out=$(dirs_run $mode 0.11.1 </dev/null)
    [ -d "$DFIX/releases/0.10.0" ] || fail "flags [$mode]: a release directory was deleted without a verified, real, pruning run"
    case "$out" in *"DROP  releases/0.10.0/"*) ;; *) fail "flags [$mode]: the plan must still list the directory: $out" ;; esac
    grep -q 'rm ' "$SSHLOG" && fail "flags [$mode]: a deletion was sent to the host"
done

# THE MIGRATION RUN: the previous build (0.11.1) has no release directory —
# it is the in-place tree, and that tree is the only rollback there is.
dirs_fixture 1 0.11.2
out=$(echo yes | dirs_run 1 0 0 0.11.1)
[ -f "$DFIX/mcp/Knapper.Mcp" ] && [ -d "$DFIX/cli" ] && [ -d "$DFIX/ops" ] \
    || fail "the in-place tree was deleted on the run that migrates away from it — it was the rollback target: $(have)"
case "$out" in *"in-place tree"*) fail "the migration run offered to drop the in-place tree: $out" ;; esac
# THE RUN AFTER: the rollback target is a release directory now, no unit runs
# from the in-place tree, and it goes.
dirs_fixture 1 0.11.1 0.11.2
out=$(echo yes | dirs_run 1 0 0 0.11.1)
[ ! -e "$DFIX/mcp" ] && [ ! -e "$DFIX/cli" ] && [ ! -e "$DFIX/ops" ] && [ ! -e "$DFIX/._cli" ] \
    || fail "the in-place tree survived once the rollback target was a release directory: $(have)"
[ -d "$DFIX/releases/0.11.1" ] && [ -d "$DFIX/releases/0.11.2" ] || fail "dropping the in-place tree took a release directory with it: $(have)"
[ -f "$DFIX/knapper-0.11.1-linux-x64.tar.gz" ] || fail "dropping the in-place tree took the rollback tarball with it"
# ...but not unverified.
dirs_fixture 1 0.11.1 0.11.2
out=$(dirs_run 0 0 0 0.11.1 </dev/null)
[ -f "$DFIX/mcp/Knapper.Mcp" ] || fail "the in-place tree was deleted without verify having passed"

# ── the release is unpacked beside the running one, never over it ───────────
grep -q -- '-C \$INSTALL_DIR"' "$SCRIPT" && fail "deploy.sh still unpacks into the install directory itself (over the running release)"
grep -q -- '--no-same-owner' "$SCRIPT" || fail "deploy.sh unpacks with the build machine's uid as owner"
grep -q '\.partial' "$SCRIPT" || fail "deploy.sh unpacks straight into releases/<version> — a failed unpack would leave a half release under the final name"

# ── ssh never eats the gate answers ─────────────────────────────────────────
out=$(lib 'SSH_OPTS=(); CT_SSH=h; MONITOR_SSH=m; ssh() { printf "%s " "$@"; }; echo "ct:$(ct true)"; echo "mon:$(mon true)"; echo "stdin:$(ct_stdin bash -s </dev/null)"')
case "$out" in *"ct:-n "*) ;; *) fail "ct must pass ssh -n (it would read the gate answers): $out" ;; esac
case "$out" in *"mon:-n "*) ;; *) fail "mon must pass ssh -n: $out" ;; esac
case "$out" in *"stdin:-n "*) fail "ct_stdin must NOT pass -n — its remote script arrives on stdin: $out" ;; esac
# And nothing bypasses the helpers: every `ssh -` outside a comment is one of
# the three definitions.
direct=$(grep -nE '(^|[^a-z_])ssh -' "$SCRIPT" | grep -vE '^[0-9]+: *#' \
    | grep -vE '^[0-9]+:(ct|ct_stdin|mon)\(\) +\{ ssh ' || true)
[ -z "$direct" ] || fail "ssh called directly, bypassing ct/ct_stdin/mon: $direct"

# ── where releases come from: this checkout's origin, never a written host ──
for url in 'https://git.example.com/owner/name.git' 'https://git.example.com/owner/name' \
           'git@git.example.com:owner/name.git' 'ssh://git@git.example.com/owner/name.git'; do
    out=$(lib "release_source '$url'" || true)
    [ "$out" = "git.example.com owner/name" ] || fail "release_source '$url' → '$out'"
done
# Anything that is not HOST/OWNER/NAME refuses: the result is interpolated
# into the certificate identity the attestation is checked against.
for url in '' '/srv/git/name.git' 'https://git.example.com/name' 'https://git.example.com/a/b/c' \
           'https://git.example.com/owner/na me' 'file:///srv/name'; do
    out=$(lib "release_source '$url' && echo ACCEPTED" || true)
    case "$out" in *ACCEPTED*) fail "release_source accepted '$url' → $out" ;; esac
done

# ── the release asset is bound to the tag BEFORE anything is downloaded ─────
C=0123456789abcdef0123456789abcdef01234567
T=knapper-1.2.3+g0123456-linux-x64.tar.gz
out=$(lib "release_asset v1.2.3 $C $T $T.sha256 $T.sigstore.jsonl" || true)
[ "$out" = "$T" ] || fail "a well-formed release did not yield its tarball: $out"

refuses() { # refuses <what> <expected fragment> <release_asset args...>
    _what=$1; _frag=$2; shift 2
    out=$(lib "release_asset $* && echo ACCEPTED" || true)
    case "$out" in *ACCEPTED*) fail "$_what was accepted: $out" ;; esac
    case "$out" in *"$_frag"*) ;; *) fail "$_what was refused without saying why ('$_frag'): $out" ;; esac
}
# The commit. gh SKIPS the digest check when --source-digest is empty, so an
# unresolved tag would verify any main build ever signed (measured: exit 0).
refuses "an EMPTY tag commit"     "40-hex" "v1.2.3 '' $T $T.sha256 $T.sigstore.jsonl"
refuses "a SHORT tag commit"      "40-hex" "v1.2.3 0123456 $T $T.sha256 $T.sigstore.jsonl"
refuses "an uppercase tag commit" "40-hex" "v1.2.3 0123456789ABCDEF0123456789ABCDEF01234567 $T $T.sha256 $T.sigstore.jsonl"
# The tag.
refuses "a non-release tag" "not a release tag" "nightly $C $T $T.sha256 $T.sigstore.jsonl"
refuses "a pre-release tag" "not a release tag" "v1.2.3-rc1 $C $T $T.sha256 $T.sigstore.jsonl"
# The tarball: the tag's version, built from the tag's commit, exactly one.
O=knapper-1.2.3+gfffffff-linux-x64.tar.gz
refuses "a tarball built from ANOTHER commit" "not the tag's commit" "v1.2.3 $C $O $O.sha256 $O.sigstore.jsonl"
V=knapper-1.2.4+g0123456-linux-x64.tar.gz
refuses "a tarball of ANOTHER version" "0 tarball(s)" "v1.2.3 $C $V $V.sha256 $V.sigstore.jsonl"
refuses "TWO tarballs for one tag" "2 tarball(s)" "v1.2.3 $C $T $O $T.sha256 $T.sigstore.jsonl"
refuses "a .dirty build" "not the tag's commit" "v1.2.3 $C knapper-1.2.3+g0123456.dirty-linux-x64.tar.gz x y"
refuses "a build ref shorter than 7" "not the tag's commit" "v1.2.3 $C knapper-1.2.3+g01-linux-x64.tar.gz x y"
# Its checksum and its bundle: without the bundle there is nothing to verify.
refuses "a release with no checksum" "no $T.sha256" "v1.2.3 $C $T $T.sigstore.jsonl"
refuses "a release with no bundle" "no $T.sigstore.jsonl" "v1.2.3 $C $T $T.sha256"
refuses "another tarball's bundle" "no $T.sigstore.jsonl" "v1.2.3 $C $T $T.sha256 $O.sigstore.jsonl"

# ── the verify command keeps every load-bearing flag ────────────────────────
# Each one closes a measured hole (runbook §10); a "simplification" that drops
# one still exits 0 on a good release, so only this notices.
for flag in -- '--bundle' '--cert-identity' '--source-digest "$TAG_COMMIT"' '--source-ref refs/heads/main' '--deny-self-hosted-runners'; do
    [ "$flag" = -- ] && continue
    grep -Fq -- "$flag" "$SCRIPT" || fail "deploy.sh's attestation verify lost $flag"
done
grep -q -- '--signer-workflow' "$SCRIPT" && fail "deploy.sh uses --signer-workflow, which matches by PREFIX — the exact --cert-identity is the check"
# The default source is the release; the two escape hatches are mutually exclusive.
out=$(bash "$SCRIPT" --skip-build --build-local 2>&1); rc=$?
[ "$rc" -eq 2 ] || fail "--skip-build with --build-local exited $rc, expected 2: $out"

# ── config loading ──────────────────────────────────────────────────────────
out=$(KNAPPER_DEPLOY_ENV="$TMPROOT/absent.env" lib 'load_config' || true)
case "$out" in *"no deploy config"*) ;; *) fail "a missing config file must stop the run: $out" ;; esac

printf 'KNAPPER_PUBLIC_URL=http://mcp.example.com\nREQUIRED_ENV=()\n' > "$TMPROOT/bad.env"
out=$(KNAPPER_DEPLOY_ENV="$TMPROOT/bad.env" lib 'load_config' || true)
case "$out" in *"KNAPPER_CT_SSH is unset"*"must be https://"*) ;; *) fail "every config problem must be reported at once: $out" ;; esac

# The shipped example, filled in only where it must be, loads clean.
out=$(KNAPPER_DEPLOY_ENV="$EXAMPLE" lib 'load_config && echo LOADED' || true)
case "$out" in *LOADED*) ;; *) fail "ops/deploy.env.example does not load: $out" ;; esac

out=$(KNAPPER_DEPLOY_ENV="$EXAMPLE" KNAPPER_TUNNEL_UNIT='x; rm -rf /' lib 'load_config' || true)
case "$out" in *"not a systemd unit name"*) ;; *) fail "a tunnel unit that is not a unit name must refuse — it is interpolated into a remote command: $out" ;; esac

# ── §2 tunnel report (no release upgrades cloudflared; every deploy says where it stands)
# The probe runs on the host as one remote shell string: quoting mistakes there
# fail silently into an empty report, so it must at least parse.
probe_cmd=$(lib 'tunnel_probe_command cloudflared.service')
printf '%s\n' "$probe_cmd" | sh -n 2>"$TMPROOT/probe.err" || fail "tunnel probe is not valid sh: $(cat "$TMPROOT/probe.err")"

# tunnel <probe-lines> → the report
tunnel() {
    PROBE="$1" lib 'tunnel_report "$PROBE" cloudflared.service; echo "rc=$?"' \
        | sed "s/$(printf '\033')\[[0-9;]*m//g"
}
V='cloudflared version'

out=$(tunnel "pid=42
exe=/usr/bin/cloudflared
running=$V 2026.10.4 (built x)
installed=2026.10.4
candidate=2026.10.4
lists_age_h=3")
case "$out" in *"ok   tunnel: cloudflared 2026.10.4 is the newest"*) ;; *) fail "a current tunnel is not reported ok: $out" ;; esac
case "$out" in *warn*) fail "a current tunnel produced a warning: $out" ;; esac

# The case that went unnoticed for a month. Numeric, not lexical: 9 < 10.
out=$(tunnel "pid=42
exe=/usr/bin/cloudflared
running=$V 2026.9.3 (built x)
installed=2026.9.3
candidate=2026.10.4")
case "$out" in *"2026.9.3 is BEHIND 2026.10.4"*) ;; *) fail "a stale tunnel is not reported behind: $out" ;; esac

# Upgraded on disk, never restarted: the package says current, the process is not.
out=$(tunnel "pid=42
exe=/usr/bin/cloudflared (deleted)
running=$V 2026.9.3 (built x)
installed=2026.10.4
candidate=2026.10.4")
case "$out" in *"REPLACED on disk"*"restart cloudflared.service"*) ;; *) fail "a replaced-but-not-restarted binary is not reported: $out" ;; esac
case "$out" in *BEHIND*) ;; *) fail "the stale RUNNING version must still be compared, not the package's: $out" ;; esac

# A Debian revision on the package must neither crash the comparison nor read
# as a running/installed mismatch.
out=$(tunnel "pid=42
exe=/usr/bin/cloudflared
running=$V 2026.10.4 (built x)
installed=2026.10.4-1
candidate=2026.10.4-1")
case "$out" in *"ok   tunnel: cloudflared 2026.10.4 is the newest"*rc=0*) ;; *) fail "a Debian revision broke the report: $out" ;; esac
case "$out" in *warn*) fail "a Debian revision produced a warning: $out" ;; esac

out=$(tunnel "pid=42
exe=/usr/bin/cloudflared
running=$V 2026.10.4 (built x)
installed=2026.10.4
candidate=(none)")
case "$out" in *"not installed from apt"*rc=0*) ;; *) fail "an apt '(none)' candidate must say it cannot compare: $out" ;; esac

out=$(tunnel "pid=0")
case "$out" in *"is not running"*) ;; *) fail "a stopped tunnel unit is not reported: $out" ;; esac

out=$(tunnel "pid=42
exe=/usr/local/bin/cloudflared
running=$V 2026.10.4 (built x)
installed=
candidate=")
case "$out" in *"not installed from apt"*) ;; *) fail "a non-apt install must say it cannot compare, not pass: $out" ;; esac
case "$out" in *"ok   tunnel"*) fail "a non-apt install was reported ok: $out" ;; esac

out=$(tunnel "pid=42
exe=/usr/bin/cloudflared
running=$V 2026.10.4 (built x)
installed=2026.10.4
candidate=2026.10.4
lists_age_h=200")
case "$out" in *"200h old"*) ;; *) fail "stale package lists are not reported: $out" ;; esac

out=$(tunnel "pid=42
running=garbage")
case "$out" in *"could not read"*) ;; *) fail "an unreadable version is not reported: $out" ;; esac

# Report only: no verdict may stop the run (set -e is on inside lib).
out=$(tunnel "")
case "$out" in *rc=0*) ;; *) fail "tunnel_report must never fail the run: $out" ;; esac

# ── §6 classification: "update" needs PROOF the installed copy is untouched ──
# Every state, from real files. The dangerous mistake is calling an edited
# unit "update": it would be replaced, site values and all.
CL="$TMPROOT/classify"; mkdir -p "$CL/new/ops/systemd" "$CL/new/ops/logrotate" "$CL/old/ops/systemd" "$CL/old/ops/logrotate" "$CL/etc" "$CL/lr"
put() { printf '%s\n' "$2" > "$CL/$1"; }
put new/ops/systemd/same.service a;   put old/ops/systemd/same.service a;   put etc/same.service a
put new/ops/systemd/upd.service b;    put old/ops/systemd/upd.service a;    put etc/upd.service a
put new/ops/systemd/edit.service b;   put old/ops/systemd/edit.service a;   put etc/edit.service mine
put new/ops/systemd/edit2.service a;  put old/ops/systemd/edit2.service a;  put etc/edit2.service mine
put new/ops/systemd/ahead.service b;  put old/ops/systemd/ahead.service a;  put etc/ahead.service b
put new/ops/systemd/fresh.timer a
put new/ops/systemd/clash.timer a;    put etc/clash.timer mine
put new/ops/systemd/gone.timer a;     put old/ops/systemd/gone.timer a
put new/ops/systemd/masked.service b; put old/ops/systemd/masked.service a; ln -s /dev/null "$CL/etc/masked.service"
put new/ops/systemd/link.service b;   put old/ops/systemd/link.service a;   put elsewhere a; ln -s "$CL/elsewhere" "$CL/etc/link.service"
put new/ops/systemd/tpl.service.example a
put new/ops/systemd/used.service.example b; put old/ops/systemd/used.service.example a; put etc/used.service a
put new/ops/logrotate/rot b; put old/ops/logrotate/rot a; put lr/rot a
plan=$(sh -c "$(lib "SYSTEMD_DIR=$CL/etc LOGROTATE_DIR=$CL/lr; unit_plan_command $CL/new $CL/old")")
for want in "identical systemd same.service" "update systemd upd.service" "edited systemd edit.service" \
    "edited systemd edit2.service" "identical systemd ahead.service" "new systemd fresh.timer" \
    "edited systemd clash.timer" "absent systemd gone.timer" "edited systemd masked.service" \
    "edited systemd link.service" "template systemd tpl.service.example" \
    "update systemd used.service.example" "update logrotate rot"; do
    printf '%s\n' "$plan" | grep -qxF "$want" || fail "§6 plan lacks [$want]: $plan"
done
out=$(lib 'units_in_state update <<< "update systemd x;reboot"; echo ACCEPTED' || true)
case "$out" in *ACCEPTED*) fail "a unit name with shell syntax was accepted: $out" ;; esac

# ── the install and restore commands, run for real ──────────────────────────
# A backup that cannot be written must stop the command before anything is
# replaced. `set -e` did not do that: it ignores a failure that is not at the
# end of an && list, and the run went on to replace the unit and say INSTALLED.
gen() { # function and its arguments → the remote command it prints
    KNAPPER_DEPLOY_LIB=1 bash -c 'set -euo pipefail; DRY_RUN=0; . "$0"; SYSTEMD_DIR=$1; LOGROTATE_DIR=$2; shift 2; "$@"' \
        "$SCRIPT" "$IC/etc" "$IC/lr" "$@"
}
ic_new() {
    IC="$TMPROOT/ic"; [ ! -d "$IC" ] || chmod -R u+w "$IC"; rm -rf "$IC"
    mkdir -p "$IC/etc" "$IC/lr" "$IC/old/ops/systemd" "$IC/new/ops/systemd" "$IC/old/ops/logrotate" "$IC/new/ops/logrotate"
    for n in a.service b.service; do
        echo "old $n" > "$IC/old/ops/systemd/$n"; echo "new $n" > "$IC/new/ops/systemd/$n"; cp "$IC/old/ops/systemd/$n" "$IC/etc/$n"
    done
    # The restore ends in a daemon-reload: a stub, so that its exit status is the copies'.
    mkdir -p "$IC/bin"; printf '#!/bin/sh\nexit 0\n' > "$IC/bin/systemctl"; chmod +x "$IC/bin/systemctl"
}
ic_install() { OUT=$(gen units_install_command "$IC/new" "$IC/old" "$IC/bak" systemd/a.service systemd/b.service | sh 2>&1); STATUS=$?; }
ic_restore() { OUT=$(gen units_restore_command "$IC/bak" systemd/a.service systemd/b.service | PATH="$IC/bin:$PATH" sh 2>&1); STATUS=$?; }

ic_new; ic_install
[ "$STATUS" -eq 0 ] && [ "$(cat "$IC/etc/a.service")" = "new a.service" ] && [ "$(cat "$IC/etc/b.service")" = "new b.service" ] \
    || fail "install command: the plain case did not install both: $OUT"
[ "$(cat "$IC/bak/systemd/a.service")" = "old a.service" ] && [ -e "$IC/bak/.complete" ] || fail "install command: no complete backup"

if [ "$(id -u)" -ne 0 ]; then
    # The backup directory cannot be written: nothing replaced, no .complete.
    ic_new; mkdir -p "$IC/bak/systemd" "$IC/bak/logrotate"; chmod 555 "$IC/bak/systemd"; ic_install
    [ "$STATUS" -ne 0 ] || fail "install command: a backup that could not be written exited 0: $OUT"
    case "$OUT" in *INSTALLED*) fail "install command: said INSTALLED with no backup: $OUT" ;; esac
    [ "$(cat "$IC/etc/a.service")" = "old a.service" ] && [ "$(cat "$IC/etc/b.service")" = "old b.service" ] \
        || fail "install command: a unit was REPLACED though its backup failed"
    [ ! -e "$IC/bak/.complete" ] || fail "install command: a failed backup was marked complete"
    chmod 755 "$IC/bak/systemd"
else
    echo "   SKIP: unwritable-directory cases need a non-root user"
fi

# The SECOND file cannot be installed (its source is gone): the command fails,
# says so, leaves no temporary file — and the restore puts the first one back.
ic_new; rm "$IC/new/ops/systemd/b.service"; ic_install
[ "$STATUS" -ne 0 ] || fail "install command: a failed install exited 0: $OUT"
case "$OUT" in *INSTALLED*) fail "install command: said INSTALLED after a failed install: $OUT" ;; esac
[ -z "$(find "$IC/etc" -name '*.knapper-new')" ] || fail "install command: a failed install left a temporary file in /etc"
[ "$(cat "$IC/etc/a.service")" = "new a.service" ] || fail "install command: setup — the first file should have been replaced"
: > "$IC/etc/b.service.knapper-new"; ic_restore
[ "$STATUS" -eq 0 ] && [ "$(cat "$IC/etc/a.service")" = "old a.service" ] || fail "restore command: the replaced file was not put back: $OUT"
[ -z "$(find "$IC/etc" -name '*.knapper-new')" ] || fail "restore command: left a temporary file in /etc"

# A file edited between the diff and the YES is not replaced.
ic_new; echo "edited since" > "$IC/etc/b.service"; ic_install
[ "$STATUS" -ne 0 ] && [ "$(cat "$IC/etc/a.service")" = "old a.service" ] || fail "install command: installed over a file that changed after the diff: $OUT"
case "$OUT" in *"changed since the diff was shown"*) ;; *) fail "install command: did not say what changed: $OUT" ;; esac

# A restore whose backup is missing a file fails instead of reporting success.
ic_new; ic_install; rm "$IC/bak/systemd/a.service"; ic_restore
[ "$STATUS" -ne 0 ] || fail "restore command: exited 0 with a file missing from the backup: $OUT"

# A unit the running release shipped and the new one does not is REPORTED.
ic_new; echo gone > "$IC/old/ops/systemd/gone.timer"; cp "$IC/old/ops/systemd/gone.timer" "$IC/etc/"
echo never > "$IC/old/ops/systemd/never.service"
plan=$(gen unit_plan_command "$IC/new" "$IC/old" | sh)
printf '%s\n' "$plan" | grep -qxF "retired systemd gone.timer" || fail "§6 plan: a retired, still-installed unit is not reported: $plan"
case "$plan" in *never.service*) fail "§6 plan: a retired unit that is NOT installed was reported: $plan" ;; esac

# Static: the switch keeps both guards against the unattended updater, the
# rollback undoes only this run's switch, and a changed timer is mentioned.
grep -q 'activate-release.sh --expect-current \$CUR_VER \$NEW_VER' "$SCRIPT" || fail "the switch lost --expect-current"
grep -q 'test ! -e /var/lib/knapper-update/applying' "$SCRIPT" || fail "the switch no longer waits out an unattended install"
grep -q 'releases/\$NEW_VER/ops/activate-release.sh --expect-current \$NEW_VER \$CUR_VER' "$SCRIPT" \
    || fail "the rollback is not guarded by --expect-current, or uses the old release's script (which may not have it)"
grep -q 'systemd/\*.timer|systemd/\*.timer.example' "$SCRIPT" || fail "a changed timer is not mentioned after the restart"

# ── whole runs of deploy.sh against a fixture host ──────────────────────────
# ssh runs the remote command locally; curl, systemctl, scp and runuser are
# stubbed. The answers are fed on stdin, so these also pin HOW MANY questions
# a run asks. Linux only: the remote half uses GNU xargs and /proc.
if [ "$(uname)" = Linux ] && command -v shasum >/dev/null 2>&1; then
E2E="$TMPROOT/e2e"; SB="$TMPROOT/stubs"; mkdir -p "$SB"
OLDV=1.4.2+g1111111; NEWV=1.5.0+g2222222
cat > "$SB/ssh" <<'EOF'
#!/bin/bash
while [ "$1" != fixture-host ]; do shift; done; shift
exec bash -c "$*"
EOF
cat > "$SB/scp" <<'EOF'
#!/bin/bash
src=${*: -2:1}; dst=${*: -1}
cp "$src" "${dst#*:}"
EOF
cat > "$SB/curl" <<'EOF'
#!/bin/bash
case "$*" in *3535/health*) ;; *) echo 'public 302'; exit 0 ;; esac
[ -f "$FIX/running" ] || exit 7
v=$(cat "$FIX/running")
[ ! -e "$FIX/dead-on" ] || [ "$v" != "$(cat "$FIX/dead-on")" ] || exit 22
printf '{"status":"ok","version":"%s","vault":{"conflictFiles":[]},"rg":{"version":"16.0.0"}}' "$v"
EOF
cat > "$SB/systemctl" <<'EOF'
#!/bin/bash
echo "$*" >> "$FIX/systemctl.log"
case "$*" in
    *ExecStart*) echo "{ path=$FIX/opt/current/mcp/Knapper.Mcp ; argv[]=x }" ;;
    *MainPID*) cat "$FIX/pid" ;;
    *Environment*) echo "Vault__RootPath=/v" ;;
    "restart knapper.service")
        # What the service comes up as, and the unit it came up under.
        v=$(readlink "$FIX/opt/current"); echo "${v#releases/}" > "$FIX/running"
        cp "$FIX/etc/knapper.service" "$FIX/unit-at-restart"
        # dead-later: the build that stops answering after the first restart.
        if [ -e "$FIX/dead-later" ]; then cp "$FIX/dead-later" "$FIX/dead-on"; fi ;;
esac
exit 0
EOF
cat > "$SB/runuser" <<'EOF'
#!/bin/bash
shift 3; exec "$@"
EOF
cat > "$SB/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$SB"/*
/usr/bin/env -i Vault__RootPath=/v /bin/sleep 600 & HOLDER=$!
trap 'kill "$HOLDER" 2>/dev/null; rm -rf "$TMPROOT"' EXIT

e2e_tree() { # dir version unit-text
    mkdir -p "$1/cli" "$1/mcp" "$1/ops/systemd" "$1/ops/logrotate"
    cat > "$1/cli/knapper" <<EOF
#!/bin/sh
case "\$1" in
    doctor) [ ! -e "$TMPROOT/doctor-bad" ] || { echo "FAIL x"; exit 1; }; echo "ok    one" ;;
    verify) [ ! -e "$TMPROOT/verify-bad" ] || { echo "1 failed"; exit 1; }; echo "17 ok, 0 failed, 0 skipped" ;;
esac
EOF
    printf '#!/bin/sh\n' > "$1/mcp/Knapper.Mcp"; chmod +x "$1/cli/knapper" "$1/mcp/Knapper.Mcp"
    cp "$ROOT/ops/activate-release.sh" "$ROOT/ops/check-installed.sh" "$ROOT/ops/site-conf.sh" "$1/ops/"
    printf '%s\n' "$3" > "$1/ops/systemd/knapper.service"
    echo rot > "$1/ops/logrotate/knapper-sync-log"
}
# e2e_new <unit the new release ships> — a host running OLDV with a drop-in.
e2e_new() {
    rm -rf "$E2E" "$TMPROOT/doctor-bad" "$TMPROOT/verify-bad"; FIX="$E2E"; export FIX
    mkdir -p "$E2E/opt/releases" "$E2E/etc/knapper.service.d" "$E2E/lr" "$E2E/repo/ops" "$E2E/repo/artifacts" "$E2E/logs"
    e2e_tree "$E2E/opt/releases/$OLDV" "$OLDV" "unit-old"
    ln -s "releases/$OLDV" "$E2E/opt/current"
    : > "$E2E/opt/knapper-$OLDV-linux-x64.tar.gz"
    cp "$E2E/opt/current/ops/systemd/knapper.service" "$E2E/etc/"; cp "$E2E/opt/current/ops/logrotate/knapper-sync-log" "$E2E/lr/"
    echo '[Service]' > "$E2E/etc/knapper.service.d/site.conf"
    echo "$OLDV" > "$E2E/running"; echo "$HOLDER" > "$E2E/pid"
    : > "$E2E/verify.env"; chmod 600 "$E2E/verify.env"
    e2e_tree "$E2E/cand" "$NEWV" "$1"
    ( cd "$E2E/cand" && tar -czf "$E2E/repo/artifacts/knapper-$NEWV-linux-x64.tar.gz" . )
    # The script under test, with only the two /etc paths pointed at the fixture.
    sed -e "s|^SYSTEMD_DIR=.*|SYSTEMD_DIR=$E2E/etc|" -e "s|^LOGROTATE_DIR=.*|LOGROTATE_DIR=$E2E/lr|" "$SCRIPT" > "$E2E/repo/ops/deploy.sh"
    : > "$E2E/repo/ops/publish.sh"; echo artifacts > "$E2E/repo/.gitignore"
    ( cd "$E2E/repo" && git init -q . && git add -A && git -c user.name=t -c user.email=t@example.com commit -qm x )
    printf 'KNAPPER_CT_SSH=fixture-host\nKNAPPER_PUBLIC_URL=https://mcp.example.com/\nKNAPPER_INSTALL_DIR=%s\nKNAPPER_VERIFY_ENV=%s\nKNAPPER_LOGDIR=%s\nKNAPPER_TUNNEL_UNIT=\nREQUIRED_ENV=()\n' \
        "$E2E/opt" "$E2E/verify.env" "$E2E/logs" > "$E2E/deploy.env"
}
e2e() { # answers (one per line)...
    OUT=$(printf '%s\n' "$@" | PATH="$SB:$PATH" KNAPPER_DEPLOY_ENV="$E2E/deploy.env" bash "$E2E/repo/ops/deploy.sh" --skip-build 2>&1); STATUS=$?
}
asked() { printf '%s\n' "$OUT" | grep -c '^ *type [yYR]'; }
on() { [ "$(readlink "$E2E/opt/current")" = "releases/$1" ] && [ "$(cat "$E2E/running")" = "$1" ]; }
unit_is() { [ "$(cat "$E2E/etc/knapper.service")" = "$1" ]; }

# Nothing changed under /etc: commit, activate — and no unit question.
e2e_new unit-old; e2e yes YES
[ "$STATUS" -eq 0 ] && on "$NEWV" || fail "e2e plain: exit $STATUS, not on the new release: $OUT"
[ "$(asked)" = 2 ] || fail "e2e plain: asked $(asked) questions, expected 2 (commit, activate): $OUT"
[ ! -e "$E2E/opt/etc-backup" ] || fail "e2e plain: made a backup of nothing"

# A changed unit: one more question; installed BEFORE the restart, backed up.
e2e_new unit-new; e2e yes YES YES
[ "$STATUS" -eq 0 ] && on "$NEWV" || fail "e2e unit: exit $STATUS: $OUT"
[ "$(asked)" = 3 ] || fail "e2e unit: asked $(asked) questions, expected 3: $OUT"
unit_is unit-new && [ "$(cat "$E2E/unit-at-restart")" = unit-new ] || fail "e2e unit: the service was restarted under the old unit"
[ "$(cat "$E2E"/opt/etc-backup/*/systemd/knapper.service)" = unit-old ] || fail "e2e unit: no backup of the replaced unit"
[ -z "$(find "$E2E/etc" -name '*.knapper-new')" ] || fail "e2e unit: a temporary file was left in /etc"

# A lower-case yes does not install units, and declining changes nothing.
e2e_new unit-new; e2e yes yes
[ "$STATUS" -ne 0 ] && on "$OLDV" && unit_is unit-old || fail "e2e declined units: something changed: $OUT"

# Units installed, then ACTIVATE declined: the old build must not be left
# under the new units.
e2e_new unit-new; e2e yes YES no
[ "$STATUS" -ne 0 ] && on "$OLDV" || fail "e2e declined activate: exit $STATUS: $OUT"
unit_is unit-old || fail "e2e declined activate: the new unit was left in /etc under the old release"
! grep -q '^restart' "$E2E/systemctl.log" || fail "e2e declined activate: something was restarted"

# An EDITED unit is never replaced, whatever is answered; it is asked about.
e2e_new unit-new; echo mine > "$E2E/etc/knapper.service"; e2e yes YES YES
unit_is mine || fail "e2e edited unit: a hand edit was OVERWRITTEN: $OUT"
case "$OUT" in *"BY HAND"*) ;; *) fail "e2e edited unit: not reported: $OUT" ;; esac

# Failures after the switch: offered, and performed only on the exact word.
for bad in doctor verify health; do
    e2e_new unit-new
    case "$bad" in health) echo "$NEWV" > "$E2E/dead-on" ;; *) : > "$TMPROOT/$bad-bad" ;; esac
    e2e yes YES YES ROLLBACK
    [ "$STATUS" -ne 0 ] || fail "e2e $bad failure: a rolled-back run exited 0"
    on "$OLDV" && unit_is unit-old && [ "$(cat "$E2E/unit-at-restart")" = unit-old ] \
        || fail "e2e $bad failure: ROLLBACK did not restore the old release AND its unit: $OUT"
    case "$OUT" in *"rolled back: $OLDV is running"*) ;; *) fail "e2e $bad failure: no confirmation: $OUT" ;; esac
    case "$OUT" in *"DROP  "*) fail "e2e $bad failure: retention ran" ;; esac
    e2e_new unit-new
    case "$bad" in health) echo "$NEWV" > "$E2E/dead-on" ;; *) : > "$TMPROOT/$bad-bad" ;; esac
    e2e yes YES YES yes
    [ "$STATUS" -ne 0 ] && on "$NEWV" && unit_is unit-new || fail "e2e $bad failure: 'yes' was taken for ROLLBACK: $OUT"
done
rm -f "$TMPROOT/doctor-bad" "$TMPROOT/verify-bad"

# A rollback that does not come back is said to be one.
e2e_new unit-old; : > "$TMPROOT/verify-bad"; echo "$OLDV" > "$E2E/dead-later"
e2e yes YES ROLLBACK
case "$OUT" in *"ROLLBACK DID NOT COMPLETE"*) ;; *) fail "e2e: a rollback that never became healthy was not reported: $OUT" ;; esac
rm -f "$TMPROOT/verify-bad"

# An install that fails before its backup is complete has replaced nothing,
# and says so instead of raising an alarm.
e2e_new unit-new; : > "$E2E/opt/etc-backup"; e2e yes YES
[ "$STATUS" -ne 0 ] && on "$OLDV" && unit_is unit-old || fail "e2e failed backup: something changed: $OUT"
case "$OUT" in *"no unit file was replaced"*) ;; *) fail "e2e failed backup: not explained: $OUT" ;; esac
case "$OUT" in *"could NOT be put back"*) fail "e2e failed backup: false alarm: $OUT" ;; esac

# The same when the directory is there and the COPY into it fails.
if [ "$(id -u)" -ne 0 ]; then
    e2e_new unit-new
    sed -i 's|^STAMP=.*|STAMP=fixed|' "$E2E/repo/ops/deploy.sh"
    grep -q '^STAMP=fixed$' "$E2E/repo/ops/deploy.sh" || fail "e2e failed copy: setup — STAMP is not a plain assignment any more"
    ( cd "$E2E/repo" && git -c user.name=t -c user.email=t@example.com commit -qam stamp )
    mkdir -p "$E2E/opt/etc-backup/$OLDV-fixed/systemd" "$E2E/opt/etc-backup/$OLDV-fixed/logrotate"
    chmod 555 "$E2E/opt/etc-backup/$OLDV-fixed/systemd"
    e2e yes YES
    chmod 755 "$E2E/opt/etc-backup/$OLDV-fixed/systemd"
    [ "$STATUS" -ne 0 ] && on "$OLDV" && unit_is unit-old || fail "e2e failed copy: a unit was replaced with no backup behind it: $OUT"
    case "$OUT" in *"no unit file was replaced"*) ;; *) fail "e2e failed copy: not explained: $OUT" ;; esac
fi

# ROLLBACK typed after something else moved the host on: nothing is undone.
e2e_new unit-new; : > "$TMPROOT/verify-bad"
cat > "$E2E/cand-hook" <<EOF
mkdir -p "$E2E/opt/releases/9.9.9+g3333333" && ln -sfn releases/9.9.9+g3333333 "$E2E/opt/current"
EOF
sed -i "s|^    verify) |    verify) [ ! -e $E2E/cand-hook ] \|\| sh $E2E/cand-hook; |" "$E2E/opt/releases/$OLDV/cli/knapper"
( cd "$E2E/cand" && sed -i "s|^    verify) |    verify) [ ! -e $E2E/cand-hook ] \|\| sh $E2E/cand-hook; |" cli/knapper \
    && tar -czf "$E2E/repo/artifacts/knapper-$NEWV-linux-x64.tar.gz" . )
e2e yes YES YES ROLLBACK
[ "$STATUS" -ne 0 ] || fail "e2e moved host: exited 0"
[ "$(readlink "$E2E/opt/current")" = "releases/9.9.9+g3333333" ] || fail "e2e moved host: the rollback moved a link this run did not set: $OUT"
unit_is unit-new || fail "e2e moved host: unit files were put back under a release this run did not install"
case "$OUT" in *"NOT rolled back, and nothing was changed"*) ;; *) fail "e2e moved host: not explained: $OUT" ;; esac
rm -f "$TMPROOT/verify-bad"
else
    echo "   SKIP: whole-run cases need Linux and shasum"
fi

# Sourcing for tests must never reach the run (it would ssh).
out=$(KNAPPER_DEPLOY_LIB=1 bash -c '. "$0"; echo SOURCED' "$SCRIPT" 2>&1)
case "$out" in SOURCED) ;; *) fail "sourcing with KNAPPER_DEPLOY_LIB=1 ran more than definitions: $out" ;; esac

[ "$FAILURES" -eq 0 ]
