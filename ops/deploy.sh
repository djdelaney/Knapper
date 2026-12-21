#!/usr/bin/env bash
# ops/deploy.sh — guided upgrade of a Knapper deployment (runbook §9/§10).
# Runs on the operator's workstation, from a clean checkout of the tag being
# deployed, against the host that runs knapper.service.
#
# This is a HARNESS, not an automation. It stops at every point where a human
# decision is required — above all the unit diff, where copying a shipped file
# silently reverts site config into a service that still starts and still
# passes every check.
#
# ⛔ SITE-AGNOSTIC BY RULE. This file is in a public repository and carries NO
#    deployment's details: no hostnames, addresses, URLs, vault names or
#    folder names. Every site value comes from the operator's own config file
#    (below), which never enters the repo. tests/shell/test_deploy.sh fails
#    the build on a hostname or private address appearing here or in
#    ops/deploy.env.example.
#
# Configuration: ${KNAPPER_DEPLOY_ENV:-~/.config/knapper/deploy.env}, a bash
# file this script SOURCES (so it is code — keep it yours, mode 600). Copy
# ops/deploy.env.example and fill it in. Required: KNAPPER_CT_SSH,
# KNAPPER_PUBLIC_URL. Everything else has a default or is optional.
#
# Usage:
#   ops/deploy.sh --dry-run          # read-only on the host: preflight + artifact + diffs + prune PLAN
#   ops/deploy.sh                    # full run, stops at each gate
#   ops/deploy.sh --build-local      # build with ops/publish.sh instead of fetching the release
#   ops/deploy.sh --skip-build       # use the newest existing artifact in artifacts/ (unverified)
#   ops/deploy.sh --no-prune         # skip retention (you then owe a manual prune)
#
# What gets installed: the GitHub Release asset for the tag HEAD sits on — the
# tarball CI built, tested and attested on main — fetched with `gh` and
# checked three ways before anything is copied: its name carries the tag's
# version and commit, its sha256 matches the published one, and its signed
# attestation verifies against the tag's commit (§3). That is the same
# artifact, checked the same way, that an unattended host-side update
# installs; a workstation build is a different binary nobody else tested.
# --build-local and --skip-build remain for a host that cannot reach the
# release or a build that was never released, and say so in the log.
#
# Why each gate exists, in brief:
#   §1  HEAD must be exactly a release tag: the tag names the release that is
#       fetched and the commit its attestation is checked against. (With
#       --build-local, publish.sh builds the WORKING TREE: a clean tree is what
#       binds the artifact to the tag, and verify refuses a .dirty build.)
#   §3  the attestation check is given the tag's commit as --source-digest and
#       is REFUSED unless that is 40 hex characters: gh skips the digest check
#       when the value is empty, and every push to main is signed, so an
#       unresolved tag would otherwise verify any main build ever made.
#   §2  the running version IS the rollback target, and a rollback path is only
#       printed once the tarball for it is proven present on the host. It also
#       REPORTS the tunnel's cloudflared against the host's apt candidate —
#       no release ships or upgrades it, so nothing else here says it is behind.
#   §5  the release is unpacked BESIDE the running one, into
#       <install>/releases/<version>/. Nothing running is touched, so this is
#       not the point of no return — §7 is.
#   §7  activation: <install>/current moves to the new release (one atomic
#       rename, ops/activate-release.sh) and the service restarts. Rollback is
#       the same script with --previous and another restart; no snapshot is
#       taken. Refused unless the LOADED unit runs from <install>/current/ —
#       a unit still on the old in-place path would restart into the old build.
#       Any check that fails AFTER the switch offers the rollback and waits for
#       the word ROLLBACK. It is never automatic: verify can fail for reasons
#       that are not the build (a stale monitoring token), and a person is here.
#   §6  the unit diff is DERIVED from the artifact's ops/systemd/ and
#       ops/logrotate/, never from a written list (an enumerated list has been
#       wrong before, silently). A file the release changed is backed up and
#       installed after one YES, but ONLY when the installed copy is
#       byte-identical to what the RUNNING release shipped: that comparison is
#       the proof nobody's edit is being overwritten. Anything else — a unit
#       edited here, a unit new in this release — is a person's, as before.
#       Nothing to change means nothing to ask. A run that stops before the
#       switch puts the replaced files back.
#   §6b MEASURES the unit's environment against REQUIRED_ENV before the
#       restart, and will not take a yes for an answer. An unset knob is
#       invisible to every other step: the service starts, doctor is all-ok,
#       verify is green, and the feature simply does nothing.
#   §8  doctor runs with the RUNNING PROCESS's environment
#       (/proc/<MainPID>/environ), never a word-split `systemctl show`: a
#       value containing a space (Conventions__Style) broke that once.
#   §11b retention is the ONLY deleting code here, runs only after verify
#       passed in this run, and asks first. Opt-in pruning was skipped run
#       after run; a gate you must answer is not.

set -euo pipefail

# ─────────────────────────── helpers ───────────────────────────
say()  { printf '\n\033[1m── %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32mok\033[0m   %s\n' "$*"; }
warn() { printf '   \033[33mwarn\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31mSTOP\033[0m %s\n' "$*" >&2; exit 1; }

# Ordinary checkpoint: accepts yes/YES/Yes. Nothing destructive past it.
gate() {
  [ "$DRY_RUN" -eq 1 ] && { warn "dry-run: would pause here — $1"; return 0; }
  printf '\n\033[33m?\033[0m %s\n   type yes to continue: ' "$1"
  read -r reply
  case "$(printf '%s' "$reply" | tr '[:upper:]' '[:lower:]')" in
    yes) : ;;
    *) die "aborted at gate: $1" ;;
  esac
}
# Consequential checkpoint: literal YES only. The friction is the point.
gate_strict() {
  [ "$DRY_RUN" -eq 1 ] && { warn "dry-run: would pause here — $1"; return 0; }
  printf '\n\033[33m?\033[0m %s\n   type YES (exactly, uppercase) to continue: ' "$1"
  read -r reply; [ "$reply" = "YES" ] || die "aborted at gate: $1"
}

# ─────────────────────────── config ────────────────────────────
# Loads and VALIDATES the operator's config. Sets the globals the run uses.
# Every problem is reported at once, before anything touches a host.
load_config() {
  local file="${KNAPPER_DEPLOY_ENV:-$HOME/.config/knapper/deploy.env}"
  REQUIRED_ENV=()
  [ -f "$file" ] || die "no deploy config at $file — copy ops/deploy.env.example there and fill it in (or set KNAPPER_DEPLOY_ENV)"
  # shellcheck source=/dev/null
  . "$file"

  CT_SSH="${KNAPPER_CT_SSH:-}"
  PUBLIC_URL="${KNAPPER_PUBLIC_URL:-}"
  MONITOR_SSH="${KNAPPER_MONITOR_SSH:-}"
  MONITOR_UNIT="${KNAPPER_MONITOR_UNIT:-knapper-monitor.service}"
  INSTALL_DIR="${KNAPPER_INSTALL_DIR:-/opt/knapper}"
  VERIFY_ENV="${KNAPPER_VERIFY_ENV:-/root/.knapper-verify.env}"
  LOGDIR="${KNAPPER_LOGDIR:-$HOME/knapper-deploys}"
  # Set to empty to skip the §2 tunnel report (tunnel not on the service host).
  TUNNEL_UNIT="${KNAPPER_TUNNEL_UNIT-cloudflared.service}"
  read -r -a SSH_OPTS <<< "${KNAPPER_SSH_OPTS:-}"
  # What the units run, and so what doctor and verify (after §7) must be.
  CLI="$INSTALL_DIR/current/cli/knapper"

  local problems=()
  [ -n "$CT_SSH" ] || problems+=("KNAPPER_CT_SSH is unset (ssh destination of the host running knapper.service)")
  case "$PUBLIC_URL" in
    https://*/) : ;;
    "") problems+=("KNAPPER_PUBLIC_URL is unset (the Access-fronted URL verify runs through)") ;;
    *) problems+=("KNAPPER_PUBLIC_URL must be https:// and end in '/', got '$PUBLIC_URL'") ;;
  esac
  local p
  if p=$(required_env_problems); then :; else problems+=("$p"); fi
  # Interpolated into a remote command, so held to a unit name's shape.
  [[ -z "$TUNNEL_UNIT" || "$TUNNEL_UNIT" =~ ^[A-Za-z0-9@._-]+$ ]] \
    || problems+=("KNAPPER_TUNNEL_UNIT '$TUNNEL_UNIT' is not a systemd unit name")
  if [ "${#problems[@]}" -gt 0 ]; then
    printf '   \033[31mconfig\033[0m %s\n' "${problems[@]}" >&2
    die "fix $file and re-run"
  fi
}

# REQUIRED_ENV entries are either KEY=VALUE (the unit must carry exactly that)
# or a bare KEY (presence only). A value containing whitespace cannot be
# matched exactly against `systemctl show`'s rendering, so such a knob is
# listed bare — its content is doctor's to report, not this check's.
required_env_problems() {
  local kv key bad=0
  for kv in "${REQUIRED_ENV[@]+"${REQUIRED_ENV[@]}"}"; do
    key="${kv%%=*}"
    if ! [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      echo "REQUIRED_ENV entry '$kv' does not start with a valid variable name"; bad=1
    elif [[ "$kv" == *=* && "$kv" =~ [[:space:]] ]]; then
      echo "REQUIRED_ENV entry '$key=…' has whitespace in its value — list it as a bare '$key' (presence only)"; bad=1
    fi
  done
  return $bad
}

# Compare REQUIRED_ENV against a unit's Environment= as `systemctl show
# -p Environment --value` renders it: space-separated, with an assignment
# whose value contains whitespace wrapped in double quotes. Returns 1 if
# anything is missing or wrong.
check_required_env() {
  local ke="$1" missing=0 kv key have
  case "$ke" in
    *Vault__RootPath=*) : ;;
    *) die "no usable environment from knapper.service — wrong unit name, or not loaded. Nothing below proves anything without it." ;;
  esac
  for kv in "${REQUIRED_ENV[@]+"${REQUIRED_ENV[@]}"}"; do
    key="${kv%%=*}"
    if [[ "$kv" != *=* ]]; then
      if [[ " $ke" =~ [\ \"]${key}= ]]; then ok "present: $key (presence-only)"; else warn "MISSING:  $key"; missing=1; fi
    elif [[ " $ke " == *" $kv "* ]]; then
      ok "present: $kv"
    elif [[ " $ke" =~ [\ \"]${key}= ]]; then
      # A WRONG value is worse than a missing one: it reads as configured.
      have=$(printf '%s' "$ke" | tr ' ' '\n' | grep -E "^\"?${key}=" | head -1 || true)
      warn "MISMATCH: unit has '$have', this deployment expects '$kv'"
      missing=1
    else
      warn "MISSING:  $kv"
      missing=1
    fi
  done
  return $missing
}

# doctor PRINTS what it parsed, so an unset knob reads as an `ok` line saying
# "(none)" and scrolls past in a wall of green. For each required knob with a
# doctor line, refuse that answer.
check_doctor_output() {
  local out="$1" kv
  for kv in "${REQUIRED_ENV[@]+"${REQUIRED_ENV[@]}"}"; do
    case "${kv%%=*}" in
      Vault__ArchivedPrefixes__*)
        if printf '%s' "$out" | grep -q 'ArchivedPrefixes parses (none)'; then
          echo "doctor parsed NO archived prefixes while ${kv%%=*} is required"; return 1
        fi ;;
      Conventions__*)
        if printf '%s' "$out" | grep -q 'Conventions parse (none)'; then
          echo "doctor parsed NO conventions while ${kv%%=*} is required"; return 1
        fi ;;
    esac
  done
  return 0
}

# §2's tunnel report. No Knapper release ships or upgrades cloudflared, and
# nothing else here looks at it. HOW it is upgraded is site policy: by hand
# (the one process holding the tunnel credential does not change unreviewed),
# or unattended through the host's own apt (runbook §6). Left to "by hand" and
# nobody's job, one deployment sat on 2026.9.3 through four releases, a
# CA-compromise fix among them, until Cloudflare emailed. So every deploy SAYS
# where it stands, under either policy: on a host that upgrades it unattended,
# BEHIND means that path has stopped working, which is the thing to find out.
# It reports and never stops a run: the tunnel is not what is being deployed.
#
# The "REPLACED on disk" case below matters most on an unattended host: the
# package upgrades the binary and does NOT restart the unit, so the old one
# keeps serving until something restarts it.
#
# The yardstick is the host's OWN apt cache (refreshed daily by
# APT::Periodic), not a vendor URL: this file must stay site-agnostic AND
# vendor-host-free (test_deploy.sh), and the cache is what an upgrade would
# actually install. The probe prints key=value lines; tunnel_report judges them.
tunnel_probe_command() {
  local unit="$1"
  printf '%s' "U=$unit"'
PID=$(systemctl show "$U" -p MainPID --value 2>/dev/null)
echo "pid=${PID:-0}"
if [ "${PID:-0}" -gt 0 ]; then
  echo "exe=$(readlink "/proc/$PID/exe")"
  echo "running=$("/proc/$PID/exe" --version 2>/dev/null | head -n 1)"
fi
echo "installed=$(dpkg-query -W -f="\${Version}" cloudflared 2>/dev/null)"
echo "candidate=$(apt-cache policy cloudflared 2>/dev/null | awk "/Candidate:/ {print \$2}")"
NEWEST=$(find /var/lib/apt/lists -maxdepth 1 -name "*cloudflare*Packages*" -printf "%T@\n" 2>/dev/null | sort -n | tail -n 1)
[ -n "$NEWEST" ] && echo "lists_age_h=$(( ($(date +%s) - ${NEWEST%.*}) / 3600 ))"
true'
}

# ver_lt A B — true when dotted-numeric A sorts before B (2026.9.3 < 2026.10.4).
ver_lt() {
  local IFS=. i
  local -a a=($1) b=($2)
  for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
    (( 10#${a[i]:-0} < 10#${b[i]:-0} )) && return 0
    (( 10#${a[i]:-0} > 10#${b[i]:-0} )) && return 1
  done
  return 1
}

tunnel_report() {
  local probe="$1" unit="$2" pid exe running installed candidate age
  tunnel_field() { printf '%s\n' "$probe" | sed -n "s/^$1=//p" | head -n 1; }
  pid=$(tunnel_field pid); exe=$(tunnel_field exe); installed=$(tunnel_field installed); candidate=$(tunnel_field candidate); age=$(tunnel_field lists_age_h)
  # "cloudflared version 2026.10.4 (built …)" → 2026.10.4
  running=$(tunnel_field running | awk '{print $3}')
  # A Debian revision ("2026.10.4-1") is not part of the upstream version, and
  # left on it would trip ver_lt's arithmetic — under set -e, killing the run
  # this report promises never to stop.
  installed=${installed%%[!0-9.]*}; candidate=${candidate%%[!0-9.]*}
  if [ -z "$pid" ] || [ "$pid" = 0 ]; then
    warn "tunnel: $unit is not running on the service host — nothing reaches knapper through it"
    return 0
  fi
  if ! [[ "$running" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    warn "tunnel: could not read the running cloudflared's version (pid $pid)"
    return 0
  fi
  if [[ "$exe" == *" (deleted)" ]]; then
    warn "tunnel: cloudflared $running is running from a binary since REPLACED on disk (${installed:-?} installed) — systemctl restart $unit to load it"
  elif [ -n "$installed" ] && [ "$installed" != "$running" ]; then
    warn "tunnel: running cloudflared $running but package $installed is installed — systemctl restart $unit"
  fi
  if ! [[ "$candidate" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    warn "tunnel: cloudflared $running — not installed from apt, so no candidate to compare against; check the release page by hand"
  elif ver_lt "$running" "$candidate"; then
    warn "tunnel: cloudflared $running is BEHIND $candidate — apt-get install --only-upgrade cloudflared && systemctl restart $unit, then re-run verify. If this host upgrades it unattended, find out why that did not happen"
  else
    ok "tunnel: cloudflared $running is the newest the host's apt offers"
  fi
  if [ -n "$age" ] && [ "$age" -gt 48 ]; then
    warn "tunnel: the host's package lists are ${age}h old — that candidate may itself be stale (apt-get update)"
  fi
  return 0
}

# The retention plan: which retained tarballs to DROP, given the one now
# running (keep_a), the rollback target (keep_b) and the full list. Prints one
# path per line. When keep_a == keep_b — a re-deploy of the running version —
# the "rollback target" is the build being replaced by ITSELF, so the real
# previous build is not among the keeps and would be listed for deletion:
# nothing is dropped then, because the true rollback target is unknown here.
retention_drops() {
  local keep_a="$1" keep_b="$2" f b
  shift 2
  [ "$keep_a" = "$keep_b" ] && return 0
  for f in "$@"; do
    b="${f##*/}"
    [ "$b" = "$keep_a" ] && continue
    [ "$b" = "$keep_b" ] && continue
    printf '%s\n' "$f"
  done
}

# Which release directories go. Args: KEEP_A KEEP_B NAME... (the entries of
# <install>/releases/). Prints one droppable version per line. A name that is
# not a version is never printed — it is not this script's to delete, and it
# is interpolated into an `rm -rf`.
release_dir_drops() {
  local keep_a="$1" keep_b="$2" n; shift 2
  [ "$keep_a" = "$keep_b" ] && return 0
  for n in "$@"; do
    [ "$n" = "$keep_a" ] && continue
    [ "$n" = "$keep_b" ] && continue
    [[ "$n" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\+g[0-9a-f]{7,40})?$ ]] || continue
    printf '%s\n' "$n"
  done
}

# The remote command that deletes release directories. Args: RELEASES_DIR
# VERSION... — every path is RELEASES_DIR/<validated version>, nothing else.
prune_dirs_command() {
  local dir="$1" v; shift
  printf 'rm -rf --'
  for v in "$@"; do
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\+g[0-9a-f]{7,40})?$ ]] || { echo "internal: '$v' is not a version" >&2; return 1; }
    printf ' %s/%s' "$dir" "$v"
  done
}

# The remote command that deletes the DROP list. A function so the exact
# string is testable: when the list lost the leading space the old inline
# `rm -f --$TGZ_DROP` relied on, it became `rm -f --/opt/…`, which rm rejects
# as an unknown option — failing closed, but failing the run at its last step
# (first real 0.11.0 deploy, 2026-09-26).
prune_command() {
  printf 'rm -f --'
  printf ' %s' "$@"
}

# What to do with the DROP list. Prints exactly one word, and `prune` is the
# ONLY answer that leads to a deletion — so the whole safety claim of §11b
# ("nothing is deleted unless verify passed in THIS run, never under
# --dry-run or --no-prune, never on a same-version re-deploy") is this
# function's truth table, and test_deploy.sh pins all of it.
#   retention_action VERIFY_OK DRY_RUN NO_PRUNE KEEP_A KEEP_B [DROP...]
retention_action() {
  local verify_ok="$1" dry_run="$2" no_prune="$3" keep_a="$4" keep_b="$5"
  shift 5
  if [ "$keep_a" = "$keep_b" ]; then echo same-version
  elif [ "$#" -eq 0 ]; then echo nothing
  elif [ "$dry_run" = 1 ]; then echo dry-run
  elif [ "$verify_ok" != 1 ]; then echo unverified
  elif [ "$no_prune" = 1 ]; then echo no-prune
  else echo prune
  fi
}

# Remote helpers. `-n` on ct and mon: ssh otherwise READS THIS SCRIPT'S STDIN,
# which is where the gate answers come from — anything typed ahead while a
# remote command runs (or the next answer on a pipe) is forwarded to the
# remote command and lost, and the gate then waits on input that already
# went. ct_stdin is the one deliberate exception, for a remote script sent
# over stdin (§8 doctor). Every ssh in this file goes through these three;
# test_deploy.sh checks both the flags and that nothing bypasses them.
ct()       { ssh -n -o BatchMode=yes "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$CT_SSH" "$@"; }
ct_stdin() { ssh -o BatchMode=yes "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$CT_SSH" "$@"; }
mon()      { ssh -n -o BatchMode=yes "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$MONITOR_SSH" "$@"; }

# §11b, the only deleting code in this file. A function, not inline in main,
# so test_deploy.sh can run THIS block — through the real ct, against a
# fixture install dir — and not only retention_action's truth table: a branch
# that printed its refusal and then deleted anyway would pass the table.
# Keeps exactly two tarballs: the build now running (verified this run) and the
# rollback target. Nothing is deleted unless verify passed in THIS run; the
# plan prints even under --dry-run. Reads ART, CUR_VER, INSTALL_DIR,
# VERIFY_OK, DRY_RUN and NO_PRUNE.
retention_step() {
  local keep_a keep_b tgz_all tgz_drop action f new_ver dirs_all dir_drop legacy="" v
  say "11b. Retention — tarballs and release directories in $INSTALL_DIR (keep: running + rollback target)"
  keep_a="$(basename "$ART")"
  keep_b="knapper-$CUR_VER-linux-x64.tar.gz"
  new_ver="${keep_a#knapper-}"; new_ver="${new_ver%-linux-x64.tar.gz}"
  tgz_all="$(ct "ls -1 $INSTALL_DIR/*.tar.gz 2>/dev/null || true")"
  # shellcheck disable=SC2086
  tgz_drop="$(retention_drops "$keep_a" "$keep_b" $tgz_all | tr '\n' ' ')"
  # The directories follow the same keep pair, by version.
  dirs_all="$(ct "ls -1 $INSTALL_DIR/releases 2>/dev/null || true")"
  # shellcheck disable=SC2086
  dir_drop="$(release_dir_drops "$new_ver" "$CUR_VER" $dirs_all | tr '\n' ' ')"
  # The pre-0.19 in-place tree. It IS the rollback target on the run that
  # migrates away from it (the previous build has no release directory), so it
  # goes only once the rollback target is a release directory of its own.
  if [ "$keep_a" != "$keep_b" ] && printf '%s\n' "$dirs_all" | grep -qxF "$CUR_VER" \
     && ct "test -d $INSTALL_DIR/mcp && test ! -L $INSTALL_DIR/mcp"; then
    legacy="$INSTALL_DIR/cli $INSTALL_DIR/mcp $INSTALL_DIR/ops $INSTALL_DIR/._. $INSTALL_DIR/._cli $INSTALL_DIR/._mcp $INSTALL_DIR/._ops"
  fi
  echo "   KEEP  $keep_a   (running, verified this run)"
  if [ "$keep_a" = "$keep_b" ]; then
    warn "re-deploy of the running version: the previous build cannot be identified here — nothing is pruned"
  elif printf '%s\n' "$tgz_all" | grep -q "/$keep_b\$"; then
    echo "   KEEP  $keep_b   (rollback target)"
  else
    warn "rollback tarball $keep_b is NOT on the host — keeping only the running build"
  fi
  # shellcheck disable=SC2086
  action="$(retention_action "$VERIFY_OK" "$DRY_RUN" "$NO_PRUNE" "$keep_a" "$keep_b" $tgz_drop $dir_drop $legacy)"
  if [ "$action" != same-version ]; then
    for f in $tgz_drop; do echo "   DROP  ${f##*/}"; done
    for v in $dir_drop; do echo "   DROP  releases/$v/"; done
    [ -z "$legacy" ] || echo "   DROP  the in-place tree from before the releases/ layout ($INSTALL_DIR/{cli,mcp,ops}) — no unit runs from it"
  fi
  case "$action" in
    same-version) : ;;  # said above: the previous build is unknown here
    nothing)      ok "already exactly the keep set — nothing to prune" ;;
    dry-run)      warn "dry-run: plan only, nothing deleted" ;;
    unverified)   warn "verify did not pass in this run — REFUSING to prune" ;;
    no-prune)     warn "--no-prune: nothing deleted — you now owe a manual prune" ;;
    prune)
      gate "Delete the DROP entries above? The KEEP lines stay."
      # shellcheck disable=SC2086
      [ -z "${tgz_drop// /}" ] || ct "$(prune_command $tgz_drop)"
      # shellcheck disable=SC2086
      [ -z "${dir_drop// /}" ] || ct "$(prune_dirs_command "$INSTALL_DIR/releases" $dir_drop)"
      # shellcheck disable=SC2086
      [ -z "$legacy" ] || ct "rm -rf -- $legacy"
      ct "ls -1t $INSTALL_DIR/*.tar.gz; ls -1 $INSTALL_DIR/releases 2>/dev/null || true" | sed 's/^/   now: /'
      ct "df -h $INSTALL_DIR | tail -1" | sed 's/^/   disk: /'
      ;;
    *) die "internal: unknown retention action '$action' — nothing deleted" ;;
  esac
}

# ───────────── §6: what the release changes under /etc ─────────────
SYSTEMD_DIR=/etc/systemd/system
LOGROTATE_DIR=/etc/logrotate.d

# The remote command that classifies every shipped /etc file, one line each:
# "<state> <kind> <name>". Args: the new release's root, the RUNNING one's.
#   identical  installed as this release ships it
#   update     installed exactly as the RUNNING release shipped it, and this
#              release ships it differently: safe to replace
#   edited     installed, and matches neither: somebody's edit (or a masked
#              unit, or any symlink). Never replaced by this script
#   new        not installed, and the running release did not ship it either
#   absent     not installed, though the running release shipped it too
#   template   an .example nobody installed here
#   retired    installed, shipped by the RUNNING release, not by this one.
#              Never removed by this script: whether the unit is still
#              enabled, and what stops with it, is a person's call
unit_plan_command() {
  cat <<CMD
for f in $1/ops/systemd/* $1/ops/logrotate/*; do
  [ -f "\$f" ] || continue
  b=\${f##*/}; k=\${f%/*}; k=\${k##*/}
  case "\$k" in systemd) d=$SYSTEMD_DIR ;; *) d=$LOGROTATE_DIR ;; esac
  t=\$d/\${b%.example}; o=$2/ops/\$k/\$b
  if [ -L "\$t" ]; then s=edited
  elif [ ! -e "\$t" ]; then
    case "\$b" in *.example) s=template ;; *) if [ -f "\$o" ]; then s=absent; else s=new; fi ;; esac
  elif cmp -s "\$t" "\$f"; then s=identical
  elif [ -f "\$o" ] && cmp -s "\$t" "\$o"; then s=update
  else s=edited
  fi
  echo "\$s \$k \$b"
done
for f in $2/ops/systemd/* $2/ops/logrotate/*; do
  [ -f "\$f" ] || continue
  b=\${f##*/}; k=\${f%/*}; k=\${k##*/}
  [ ! -e "$1/ops/\$k/\$b" ] || continue
  case "\$k" in systemd) d=$SYSTEMD_DIR ;; *) d=$LOGROTATE_DIR ;; esac
  if [ -e "\$d/\${b%.example}" ] || [ -L "\$d/\${b%.example}" ]; then echo "retired \$k \$b"; fi
done
CMD
}

# Args: STATE, the plan on stdin → "kind/name" per line. A name that is not a
# plain file name is refused: it goes into remote commands.
units_in_state() {
  local want=$1 state kind name
  while read -r state kind name; do
    [ -n "$state" ] || continue
    [[ "$kind/$name" =~ ^(systemd|logrotate)/[A-Za-z0-9][A-Za-z0-9@._-]*$ ]] \
      || die "unexpected file in the release's ops/: '$kind/$name'"
    [ "$state" = "$want" ] && printf '%s/%s\n' "$kind" "$name"
  done
  return 0
}

# "kind/name" → where it installs.
unit_target() {
  local name="${1#*/}"
  case "$1" in
    systemd/*) printf '%s/%s\n' "$SYSTEMD_DIR" "${name%.example}" ;;
    *) printf '%s/%s\n' "$LOGROTATE_DIR" "${name%.example}" ;;
  esac
}

# Remote command: back every target up (all of them, proven, before the first
# is replaced), then install. Each replacement is a rename, so a unit is never
# half-written. Args: release root, OLD release root, backup dir, kind/name...
# "Still as the running release shipped it" is re-checked here, because the
# plan was made before a prompt somebody may have sat at for an hour.
units_install_command() {
  local from=$1 old=$2 bak=$3 u t; shift 3
  # Every step ends the command by its OWN test. `set -e` is not enough: it
  # ignores a failure anywhere but the end of an && list, so "cp && cmp" with
  # a failed cp would carry on to the replacement with no backup behind it.
  printf 'mkdir -p %s/systemd %s/logrotate || exit 1\n' "$bak" "$bak"
  for u in "$@"; do
    t="$(unit_target "$u")"
    printf 'cmp -s %s %s || { echo "%s changed since the diff was shown" >&2; exit 1; }\n' "$t" "$old/ops/$u" "$t"
    printf 'cp -p %s %s || { echo "could not back up %s" >&2; exit 1; }\n' "$t" "$bak/${u%.example}" "$t"
    printf 'cmp -s %s %s || { echo "the backup of %s is not a copy of it" >&2; exit 1; }\n' "$t" "$bak/${u%.example}" "$t"
  done
  printf 'touch %s/.complete || exit 1\n' "$bak"
  for u in "$@"; do
    t="$(unit_target "$u")"
    printf '{ cp %s %s.knapper-new && chmod 644 %s.knapper-new && mv -f %s.knapper-new %s; } || { rm -f %s.knapper-new; echo "could not install %s" >&2; exit 1; }\n' \
      "$from/ops/$u" "$t" "$t" "$t" "$t" "$t" "$t"
  done
  printf 'echo INSTALLED\n'
}

# Remote command: the reverse. Also printed for a person to paste, hence the
# subshell. No .complete marker means the backup never finished, and nothing
# is replaced before it does — so there is nothing to undo.
units_restore_command() {
  local bak=$1 u; shift
  printf '( set -e; if [ -e %s/.complete ]; then ' "$bak"
  for u in "$@"; do
    printf 'rm -f %s.knapper-new; cp -p %s %s || exit 1; ' "$(unit_target "$u")" "$bak/${u%.example}" "$(unit_target "$u")"
  done
  printf 'systemctl daemon-reload; else echo "no complete backup in %s: no unit file was replaced"; fi )\n' "$bak"
}

# §6's work. Reads UNITS_FROM, OLD_FROM, CUR_VER, STAMP; sets UNITS_DONE and
# UNIT_BACKUP once it starts replacing files, which is what on_exit and
# roll_back undo.
UNITS_DONE=()
UNIT_BACKUP=""
SWITCHED=0
units_step() {
  local plan u state out updates=() manual=()
  plan="$(ct "$(unit_plan_command "$UNITS_FROM" "$OLD_FROM")")" || die "could not compare /etc with the release"
  printf '%s\n' "$plan" | grep -q '^[a-z]* systemd knapper\.service$' \
    || die "the comparison with /etc named no knapper.service — refusing to read that as 'nothing changed': $plan"
  printf '%s\n' "$plan" | awk 'NF { printf "   %-10s %s/%s\n", $1, $2, $3 }'
  # A check of every name first: in the loops below a die would only end the
  # process substitution.
  units_in_state none <<< "$plan"
  while read -r u; do updates+=("$u"); done < <(units_in_state update <<< "$plan")
  for state in edited new; do
    while read -r u; do manual+=("$u"); done < <(units_in_state "$state" <<< "$plan")
  done
  while read -r u; do warn "$u is not installed here, and was not before this release either"; done \
    < <(units_in_state absent <<< "$plan")
  while read -r u; do
    warn "$(unit_target "$u") is installed, and this release no longer ships it: nothing here removes it. If it is not yours, disable and remove it by hand after this run (check-installed.sh will list it as an orphan until then)"
  done < <(units_in_state retired <<< "$plan")

  if [ "${#manual[@]}" -gt 0 ]; then
    for u in "${manual[@]}"; do
      printf '\n=== %s — BY HAND\n' "$u"
      ct "if [ -e $(unit_target "$u") ]; then diff -u $(unit_target "$u") $UNITS_FROM/ops/$u; else echo '(new in this release, not installed)'; fi || true"
    done
    cat <<'NOTE'

   ⛔ This script will not touch the file(s) above. '-' is what is RUNNING, '+'
      is what the release SHIPS, and a '+' line is NOT an instruction to apply
      it: each of these is an installed copy that was edited here, or a unit
      this release adds (install it, and decide whether to enable it).

      If knapper.service is one of them, it carries this deployment's site
      values (AllowedHosts, the Access lines, Sync__MaxFileBytes,
      Vault__ArchivedPrefixes__*, Conventions__*, Transfer__*, …). Copying the
      shipped file over it reverts those into a service that still starts and
      still passes every check. Edit it in place, or move the values to the
      drop-in once (runbook §10.5: `site-conf.sh plan` prints it and proves it)
      and it is never on this list again.
NOTE
    gate_strict "Have you reviewed every diff above and applied by hand anything that needed applying?"
  fi

  if [ "${#updates[@]}" -gt 0 ]; then
    for u in "${updates[@]}"; do
      printf '\n=== %s — changed by this release\n' "$u"
      ct "diff -u $(unit_target "$u") $UNITS_FROM/ops/$u || true"
    done
    UNIT_BACKUP="$INSTALL_DIR/etc-backup/$CUR_VER-$STAMP"
    echo
    echo "   Each file above is installed exactly as $CUR_VER shipped it, so nothing of yours is in it."
    echo "   Backup: $UNIT_BACKUP"
    gate_strict "Back up and install the ${#updates[@]} file(s) above, as shipped?"
    [ "$DRY_RUN" -eq 1 ] && return 0
    # Set BEFORE the command: one that dies half-way must be undone too.
    UNITS_DONE=("${updates[@]}")
    out="$(ct "$(units_install_command "$UNITS_FROM" "$OLD_FROM" "$UNIT_BACKUP" "${updates[@]}")")" \
      || die "installing the files failed"
    case "$out" in *INSTALLED*) ;; *) die "installing the files did not complete: $out" ;; esac
    ct "systemctl daemon-reload"
    ROLLBACK="$(units_restore_command "$UNIT_BACKUP" "${UNITS_DONE[@]}"); $ROLLBACK"
    ok "installed ${#updates[@]} file(s); the replaced copies are in $UNIT_BACKUP"
  elif [ "${#manual[@]}" -eq 0 ]; then
    ok "this release changes nothing under /etc — nothing to review"
  fi
}

# EXIT trap. A run that stops between installing units and switching releases
# would leave the OLD build under the NEW units, with no one told. The remote
# command goes first: after a ctrl-C the tee this prints through may be gone.
on_exit() {
  local rc=$? restored=1
  trap '' INT TERM PIPE
  if [ "${#UNITS_DONE[@]}" -gt 0 ] && [ "$SWITCHED" -eq 0 ]; then
    ct "$(units_restore_command "$UNIT_BACKUP" "${UNITS_DONE[@]}")" || restored=0
    if [ "$restored" -eq 1 ]; then
      warn "stopped before the switch: the unit files this run replaced are as they were" || true
    else
      printf '\n\033[31mSTOP\033[0m the unit files this run replaced could NOT be put back. On the host, by hand:\n   %s\n' \
        "$(units_restore_command "$UNIT_BACKUP" "${UNITS_DONE[@]}")" >&2 || true
    fi
  fi
  exit "$rc"
}

# ───────────── §7: ready, and back again ─────────────
# The FIRST "version" in a /health body (ripgrep reports one too).
health_version() { printf '%s' "$1" | grep -o '"version":"[^"]*"' | head -1 | sed 's/^"version":"//; s/"$//' || true; }

# wait_ready <version> — /health answers 200 AND reports that build. The old
# build answering is not readiness.
wait_ready() {
  local i body
  printf '   waiting for /health to report %s' "$1"
  for ((i = 0; i < 30; i++)); do
    body="$(ct "curl -sf 127.0.0.1:3535/health" || true)"
    if [ "$(health_version "$body")" = "$1" ]; then printf ' up\n'; return 0; fi
    printf '.'; sleep "${READY_POLL:-2}"
  done
  printf '\n'
  return 1
}

# Back to CUR_VER: its unit files, its release directory, a restart, and proof
# that the old build is the one answering. Each step runs only if the one
# before it did.
roll_back() {
  # Somebody may have sat at the question for a day, and the updater takes
  # patches of whatever runs: only undo the switch this run made.
  [ "$(ct "readlink $INSTALL_DIR/current" || true)" = "releases/$NEW_VER" ] \
    || { warn "current is no longer releases/$NEW_VER: something else switched this host since"; return 2; }
  if [ "${#UNITS_DONE[@]}" -gt 0 ]; then
    ct "$(units_restore_command "$UNIT_BACKUP" "${UNITS_DONE[@]}")" || { warn "the unit files could not be put back"; return 1; }
    ok "unit files restored from $UNIT_BACKUP"
  fi
  # The NEW release's copy of the script: the old one may predate --expect-current.
  ct "sh $INSTALL_DIR/releases/$NEW_VER/ops/activate-release.sh --expect-current $NEW_VER $CUR_VER" || { warn "the link could not be moved back"; return 1; }
  ct "systemctl daemon-reload && systemctl restart knapper.service" || { warn "the restart failed"; return 1; }
  wait_ready "$CUR_VER"
}

# after_switch_failed <why> — the one way out of a check that failed once the
# new release was running. Offers the rollback; always ends the run.
after_switch_failed() {
  local reply=""
  printf '\n\033[31mFAILED\033[0m %s\n' "$1"
  # The in-place tree has no release directory to switch back to, and a
  # re-deploy of the running version has no known previous build.
  if [ "$LAYOUT" != "releases/$CUR_VER" ] || [ "$CUR_VER" = "$NEW_VER" ]; then
    die "$NEW_VER is still what runs. Rollback, by hand: $ROLLBACK"
  fi
  printf '\n\033[33m?\033[0m Roll back to %s now? Anything you added to the site drop-in stays.\n   type ROLLBACK to do it; anything else leaves %s running: ' "$CUR_VER" "$NEW_VER"
  read -r reply || true
  [ "$reply" = ROLLBACK ] || die "left on $NEW_VER, NOT verified. Rollback when you want it: $ROLLBACK"
  local rc=0
  roll_back || rc=$?
  [ "$rc" -ne 2 ] || die "NOT rolled back, and nothing was changed: this host is no longer on $NEW_VER. Look first: sh $INSTALL_DIR/current/ops/activate-release.sh --show"
  [ "$rc" -eq 0 ] || die "ROLLBACK DID NOT COMPLETE — the service may be down. By hand: $ROLLBACK"
  die "rolled back: $CUR_VER is running and answers /health. $NEW_VER is still unpacked; nothing was pruned."
}

# Where releases come from: the checkout's own origin. Prints "HOST OWNER/NAME"
# for an https or ssh remote URL and fails on anything else. Derived rather
# than written here because this file names no host (see the header); it is
# printed before the first gate so the operator sees what is being trusted.
release_source() {
  local url="$1" host repo
  case "$url" in
    https://*)   url="${url#https://}";   host="${url%%/*}"; repo="${url#*/}" ;;
    ssh://git@*) url="${url#ssh://git@}"; host="${url%%/*}"; repo="${url#*/}" ;;
    git@*:*)     url="${url#git@}";       host="${url%%:*}"; repo="${url#*:}" ;;
    *) return 1 ;;
  esac
  repo="${repo%/}"; repo="${repo%.git}"
  [[ "$host" =~ ^[A-Za-z0-9.-]+$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
  echo "$host $repo"
}

# release_asset TAG COMMIT ASSET-NAME... → prints the tarball's name, or prints
# why this release cannot be installed and returns 1. Everything that binds
# "the file about to be downloaded" to "the tag HEAD sits on" is decided here,
# from names alone, before a byte is fetched:
#   · the tag is a plain release tag, and its commit is a full 40-hex id
#     (an empty or short one would switch the attestation's digest check off);
#   · exactly ONE tarball carries the tag's version, and the build ref in its
#     name is a prefix of that commit — a re-tag or a mis-promoted asset fails
#     here, not after it is running;
#   · its .sha256 and its .sigstore.jsonl bundle are published beside it.
release_asset() {
  local tag="$1" commit="$2"; shift 2
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || { echo "'$tag' is not a release tag (vMAJOR.MINOR.PATCH)"; return 1; }
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] \
    || { echo "tag $tag did not resolve to a 40-hex commit (got '${commit}') — refusing: an empty digest makes the attestation check accept any build"; return 1; }
  local ver="${tag#v}" n tar="" count=0 ref sha=0 bundle=0
  for n in "$@"; do
    case "$n" in "knapper-$ver+g"*"-linux-x64.tar.gz") tar="$n"; count=$((count + 1)) ;; esac
  done
  [ "$count" -eq 1 ] \
    || { echo "release $tag carries $count tarball(s) named knapper-$ver+g<ref>-linux-x64.tar.gz, expected exactly 1"; return 1; }
  ref="${tar#"knapper-$ver+g"}"; ref="${ref%-linux-x64.tar.gz}"
  if ! [[ "$ref" =~ ^[0-9a-f]{7,40}$ ]] || [ "${commit#"$ref"}" = "$commit" ]; then
    echo "release $tag's tarball was built from g$ref, which is not the tag's commit ${commit:0:12}"; return 1
  fi
  for n in "$@"; do
    [ "$n" = "$tar.sha256" ] && sha=1
    [ "$n" = "$tar.sigstore.jsonl" ] && bundle=1
  done
  [ "$sha" -eq 1 ] || { echo "release $tag has no $tar.sha256"; return 1; }
  [ "$bundle" -eq 1 ] || { echo "release $tag has no $tar.sigstore.jsonl — without the bundle there is nothing to verify the build against"; return 1; }
  echo "$tar"
}

# Sourced by tests/shell/test_deploy.sh for the functions above; nothing below
# runs when sourced that way.
if [ "${KNAPPER_DEPLOY_LIB:-0}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

# ─────────────────────────── main ──────────────────────────────
DRY_RUN=0; SKIP_BUILD=0; BUILD_LOCAL=0; NO_PRUNE=0; VERIFY_OK=0
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --build-local) BUILD_LOCAL=1 ;;
    --no-prune) NO_PRUNE=1 ;;
    -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *) echo "unknown flag: $a" >&2; exit 2 ;;
  esac
done

[ "$SKIP_BUILD" -eq 1 ] && [ "$BUILD_LOCAL" -eq 1 ] && { echo "--skip-build and --build-local are different sources; pick one" >&2; exit 2; }
# release (default) | build (--build-local) | existing (--skip-build)
SOURCE=release
[ "$BUILD_LOCAL" -eq 1 ] && SOURCE=build
[ "$SKIP_BUILD" -eq 1 ] && SOURCE=existing

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
load_config


mkdir -p "$LOGDIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$LOGDIR/deploy-$STAMP.log"
exec > >(tee -a "$LOG") 2>&1
echo "knapper deploy $STAMP   dry-run=$DRY_RUN   log=$LOG"

# ───────────────────── 1. local preflight ─────────────────────
say "1. Local preflight"
cd "$REPO"
[ -f ops/publish.sh ] || die "ops/publish.sh missing — is this script inside the Knapper repo?"
if [ -n "$(git status --porcelain)" ]; then
  git status --short
  die "working tree is dirty — this script and the checks it runs come from the tree, publish.sh builds it, and a .dirty build is refused by verify --expect-version"
fi
ok "git tree clean"
TAG="$(git describe --tags --exact-match HEAD 2>/dev/null || true)"
echo "   HEAD  $(git rev-parse --short HEAD)  ${TAG:-(not a tag)}"
if [ "$SOURCE" = release ]; then
  [ -n "$TAG" ] || die "HEAD is not exactly a tag, so there is no release to fetch — check out the release tag (git checkout --detach refs/tags/v<version>), or pass --build-local to build this tree"
  command -v gh >/dev/null 2>&1 || die "gh (the GitHub CLI) is not installed — it fetches the release and verifies its attestation. Install it, or pass --build-local"
  REL_SRC="$(release_source "$(git remote get-url origin 2>/dev/null || true)")" \
    || die "cannot tell where releases come from: origin is not an https or ssh remote URL of the form HOST/OWNER/NAME"
  REL_HOST="${REL_SRC%% *}"; REL_REPO="${REL_SRC#* }"
  # refs/tags/… spelled out: a bare name resolves to a local BRANCH of that
  # name if one exists.
  TAG_COMMIT="$(git rev-parse --verify --quiet "refs/tags/$TAG^{commit}" || true)"
  [ "$TAG_COMMIT" = "$(git rev-parse HEAD)" ] || die "refs/tags/$TAG does not resolve to HEAD — refusing to guess which commit the release was built from"
  echo "   source  release $TAG of $REL_REPO on $REL_HOST (from this checkout's origin)"
  echo "           built by that repository's ci.yml on main, for commit $TAG_COMMIT"
else
  [ -n "$TAG" ] || warn "HEAD is not exactly a tag — ship only a tag CI passed (ops/release.sh --ship)"
  warn "artifact source: ${SOURCE} — NOT the released, attested tarball; nothing checks who built it"
fi
gate "Is HEAD the commit you intend to ship?"

# ──────────────────── 2. remote preflight ─────────────────────
say "2. Remote preflight"
ct true || die "cannot ssh $CT_SSH"
ok "ssh reachable: service host"
if [ -n "$MONITOR_SSH" ]; then
  mon true || die "cannot ssh $MONITOR_SSH (KNAPPER_MONITOR_SSH) — unset it to skip the forced monitor run"
  ok "ssh reachable: monitor host"
fi

HEALTH="$(ct "curl -s 127.0.0.1:3535/health")"
[ -n "$HEALTH" ] || die "no response from /health — is knapper up?"
# /health carries MORE THAN ONE "version" field (ripgrep reports one too).
# Take the FIRST, then validate its shape before building a path from it.
CUR_VER="$(health_version "$HEALTH")"
case "$CUR_VER" in
  [0-9]*.[0-9]*.[0-9]*) ok "currently running: $CUR_VER   ← THIS IS THE ROLLBACK TARGET" ;;
  *) die "parsed a non-version string from /health: '$CUR_VER' — refusing to build a rollback path from it" ;;
esac
printf '%s' "$HEALTH" | tr ',' '\n' | grep -E '"status"|conflictFiles|conflictScanComplete|"mode"|mutationsAllowed' || true
printf '%s' "$HEALTH" | grep -q '"conflictFiles":\[\]' \
  || die "vault has conflict files — mutations are fail-closed; resolve before upgrading"
ok "no conflict files"

ct "test -f $VERIFY_ENV" || die "$VERIFY_ENV missing on the host — verify cannot authenticate"
ct "stat -c '%a %n' $VERIFY_ENV" | grep -q '^600 ' || die "$VERIFY_ENV is not mode 600"
ok "verify credentials present, mode 600"

ct "ls -1 $INSTALL_DIR/*.tar.gz 2>/dev/null || true" | sed 's/^/   retained: /'
ct "df -h $INSTALL_DIR | tail -1" | sed 's/^/   disk: /'

# What is running, and from where. The rollback target is whatever the service
# runs NOW, so it is named only once it is proven to be on the host in a form
# that can be switched back to.
LAYOUT="$(ct "if [ -L $INSTALL_DIR/current ]; then readlink $INSTALL_DIR/current; elif [ -x $INSTALL_DIR/mcp/Knapper.Mcp ]; then echo in-place; else echo none; fi")"
case "$LAYOUT" in
  "releases/$CUR_VER")
    ct "test -x $INSTALL_DIR/releases/$CUR_VER/mcp/Knapper.Mcp" \
      || die "current -> $LAYOUT, but that directory has no runnable server — the rollback target is broken; resolve before upgrading"
    ROLLBACK="sh $INSTALL_DIR/current/ops/activate-release.sh --previous && systemctl restart knapper.service   (back to releases/$CUR_VER)"
    ok "layout: releases/ + current; running from releases/$CUR_VER — that directory is the rollback target"
    ;;
  releases/*)
    die "current -> $LAYOUT, but /health reports $CUR_VER: the service was not restarted after a switch, or current was moved by hand. Resolve before upgrading — the rollback target is ambiguous"
    ;;
  in-place)
    ROLLBACK="restore any units you replaced by hand at §6, systemctl daemon-reload && systemctl restart knapper.service   (the in-place tree $INSTALL_DIR/{cli,mcp,ops} is not touched by this run)"
    warn "layout: IN-PLACE (before 0.19.0). This run moves the deployment to releases/ + current (runbook §10.6)."
    warn "the in-place tree stays where it is and is the rollback target — together with the unit files §6 replaces: it backs up the ones it installs; BACK UP any you replace by hand."
    ;;
  *)
    die "cannot tell what is installed at $INSTALL_DIR (no current link, no in-place server binary): '$LAYOUT'"
    ;;
esac

if [ -n "$TUNNEL_UNIT" ]; then
  tunnel_report "$(ct "$(tunnel_probe_command "$TUNNEL_UNIT")" || true)" "$TUNNEL_UNIT"
fi

# ───────────────────────── 3. build ───────────────────────────
say "3. Artifact (linux-x64)"
case "$SOURCE" in
  release)
    # Read-only everywhere but artifacts/ on this machine, so it runs under
    # --dry-run too: a dry run that cannot say WHAT would be installed has
    # checked the easy half.
    RELDIR="artifacts/release/$TAG"
    mkdir -p "$RELDIR"
    ASSETS="$(gh release view "$TAG" --repo "$REL_HOST/$REL_REPO" --json assets --jq '.assets[].name')" \
      || die "no release $TAG on $REL_HOST/$REL_REPO (or gh cannot reach it) — release.yml publishes it when the tag is pushed; check 'gh run list --workflow release.yml'"
    # shellcheck disable=SC2086  # one asset name per word; names are validated in release_asset
    TARBALL="$(release_asset "$TAG" "$TAG_COMMIT" $ASSETS)" || die "$TARBALL"
    gh release download "$TAG" --repo "$REL_HOST/$REL_REPO" --dir "$RELDIR" --clobber \
      --pattern "$TARBALL" --pattern "$TARBALL.sha256" --pattern "$TARBALL.sigstore.jsonl" \
      || die "download of release $TAG failed"
    ok "fetched   $TARBALL (+ .sha256, .sigstore.jsonl)"
    ( cd "$RELDIR" && shasum -a 256 -c "$TARBALL.sha256" >/dev/null ) \
      || die "sha256 of $TARBALL does not match the published $TARBALL.sha256"
    ok "sha256 matches the published checksum"
    # Every flag is load-bearing (runbook §10): --cert-identity is the EXACT
    # workflow (gh's other workflow flag matches by prefix); --source-digest binds
    # the build to THIS tag's commit — every push to main is signed, so
    # without it an older build verifies just as well; and release_asset has
    # already refused a digest that is not 40 hex, because gh skips the check
    # for an empty one.
    gh attestation verify "$RELDIR/$TARBALL" \
      --bundle "$RELDIR/$TARBALL.sigstore.jsonl" \
      --repo "$REL_REPO" \
      --cert-identity "https://$REL_HOST/$REL_REPO/.github/workflows/ci.yml@refs/heads/main" \
      --source-ref refs/heads/main --source-digest "$TAG_COMMIT" \
      --deny-self-hosted-runners >/dev/null \
      || die "attestation verify FAILED for $TARBALL — it was not built by ci.yml on main from commit $TAG_COMMIT. Do not install it."
    ok "attestation verified: ci.yml on main, commit ${TAG_COMMIT:0:12}, hosted runner"
    ART="$RELDIR/$TARBALL"
    ;;
  build)
    if [ "$DRY_RUN" -eq 1 ]; then warn "dry-run: skipping actual build"; else sh ops/publish.sh; fi
    ART="$(ls -t artifacts/knapper-*-linux-x64.tar.gz 2>/dev/null | head -1 || true)"
    ;;
  existing)
    warn "--skip-build: using newest existing artifact"
    ART="$(ls -t artifacts/knapper-*-linux-x64.tar.gz 2>/dev/null | head -1 || true)"
    ;;
esac
[ -n "$ART" ] || die "no artifact in artifacts/"
NEW_VER="$(basename "$ART" | sed 's/^knapper-//; s/-linux-x64\.tar\.gz$//')"
case "$NEW_VER" in *.dirty*) die "artifact is a .dirty build — refuse" ;; esac
LOCAL_SHA="$(shasum -a 256 "$ART" | awk '{print $1}')"
ok "artifact  $ART"
ok "version   $NEW_VER"
ok "sha256    $LOCAL_SHA"
[ "$NEW_VER" = "$CUR_VER" ] && warn "built version equals running version — nothing to upgrade?"

say "Tarball layout (what you are about to lay down)"
tar -tzf "$ART" | awk -F/ '{print $2}' | sort -u | head -20 | sed 's/^/   /'

# ─────────────────────── 4. ship ──────────────────────────────
say "4. Ship the artifact"
if [ "$DRY_RUN" -eq 0 ]; then
  # Into INSTALL_DIR, not /tmp: a release directory can be rebuilt from its retained tarball, and /tmp is RAM-backed and clears on boot.
  scp -o BatchMode=yes "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$ART" "$CT_SSH:$INSTALL_DIR/"
  REMOTE_SHA="$(ct "sha256sum $INSTALL_DIR/$(basename "$ART")" | awk '{print $1}')"
  [ "$REMOTE_SHA" = "$LOCAL_SHA" ] || die "sha mismatch after scp: $LOCAL_SHA != $REMOTE_SHA"
  ok "sha matched on both sides of the scp"
else
  warn "dry-run: no scp"
fi

# ───────────────────────── 5. extract ─────────────────────────
REL="$INSTALL_DIR/releases/$NEW_VER"
say "5. Unpack beside the running release: $REL"
# NEW_VER names a directory and is interpolated into rm -rf on the host.
[[ "$NEW_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+\+g[0-9a-f]{7,40}$ ]] \
  || die "artifact version '$NEW_VER' is not MAJOR.MINOR.PATCH+g<ref> — refusing to build a path from it"
# The tarball's top level is ./cli ./mcp ./ops — no wrapping directory. It is
# unpacked into <version>.partial and renamed, so releases/<version> either
# does not exist or is complete. --no-same-owner: the archive records the
# BUILD machine's uid, which on the host is nobody or, one day, somebody.
# Nothing here touches the running release or /etc.
if [ "$DRY_RUN" -eq 0 ]; then
  STAGED="$(ct "set -e
    if [ \"\$(readlink $INSTALL_DIR/current 2>/dev/null)\" = releases/$NEW_VER ]; then echo ACTIVE; exit 0; fi
    mkdir -p $INSTALL_DIR/releases
    rm -rf -- $REL.partial $REL
    mkdir $REL.partial
    tar --warning=no-unknown-keyword --no-same-owner -xzf $INSTALL_DIR/$(basename "$ART") -C $REL.partial
    mv $REL.partial $REL
    echo STAGED")"
  case "$STAGED" in
    *ACTIVE*) warn "$NEW_VER is already the ACTIVE release — not unpacked again (a running release's files are never rewritten)" ;;
    *STAGED*) ok "unpacked into $REL" ;;
    *) die "unpack did not complete: $STAGED" ;;
  esac
  UNITS_FROM="$REL"
else
  # Nothing was unpacked, so the diff below compares against what is installed
  # NOW — it shows the shape of the report, not this release's changes.
  UNITS_FROM="$INSTALL_DIR/current"; [ "$LAYOUT" = in-place ] && UNITS_FROM="$INSTALL_DIR"
  warn "dry-run: nothing unpacked — §6 compares /etc with the release ALREADY installed, not with $NEW_VER"
fi

# ──────────────────── 6. units and logrotate ──────────────────
say "6. /etc against this release — derived from $UNITS_FROM/ops/, not from a written list"
OLD_FROM="$INSTALL_DIR/current"; [ "$LAYOUT" = in-place ] && OLD_FROM="$INSTALL_DIR"
SITE_DROPIN="$SYSTEMD_DIR/knapper.service.d/site.conf"
if ct "test -f $SITE_DROPIN"; then
  HAS_DROPIN=1
  ok "site drop-in present: $SITE_DROPIN"
else
  HAS_DROPIN=0
  warn "no site drop-in: this deployment's values are still edited INTO knapper.service (runbook §10.5 moves them)"
fi
trap on_exit EXIT
units_step

# ────────────── 6b. Required environment — MEASURED ───────────
# Before the restart: the last moment the edit is free.
say "6b. Required environment (read off the loaded unit, not asked)"
env_of_unit() { ct "systemctl show knapper.service -p Environment --value"; }
# `systemctl show` reports the LOADED unit, so an edit made in another window
# is invisible until systemd re-reads the file. daemon-reload restarts nothing.
env_of_unit_reloaded() { ct "systemctl daemon-reload; systemctl show knapper.service -p Environment --value"; }
if [ "${#REQUIRED_ENV[@]}" -eq 0 ]; then
  warn "REQUIRED_ENV is empty in your deploy config — nothing is asserted about this deployment's knobs"
elif [ "$DRY_RUN" -eq 1 ]; then
  check_required_env "$(env_of_unit)" || warn "dry-run: would stop here until the unit is edited"
elif ! check_required_env "$(env_of_unit)"; then
  cat <<EDIT

   Add the missing line(s) now, in another window, then come back — to
   $SITE_DROPIN
   if this deployment has that drop-in (§6 said so above), otherwise to
   /etc/systemd/system/knapper.service. A value with spaces needs the whole
   assignment quoted: Environment="KEY=a value with spaces".

   ⛔ On a deployment WITHOUT the drop-in, do NOT copy the shipped unit to get
      them — that reverts every other site edit at once (see §6).
EDIT
  gate_strict "Applied the environment edit(s)? This re-reads the unit and will not take your word for it"
  check_required_env "$(env_of_unit_reloaded)" \
    || die "still missing after the edit — the file was not saved, or the key is spelled differently. Refusing to restart into a config that silently does nothing."
  ok "required environment confirmed on the loaded unit"
fi

# ─────────────────── 7. reload, restart, wait ─────────────────
say "7. Activate $NEW_VER and restart"
if [ "$DRY_RUN" -eq 0 ]; then
  # MEASURED, like §6b: the loaded unit must run from current/. A unit still
  # naming the in-place path restarts into the OLD build, with current already
  # moved — and only verify's version line would say so, after the fact.
  UNIT_EXEC="$(ct "systemctl daemon-reload; systemctl show knapper.service -p ExecStart --value")"
  case "$UNIT_EXEC" in
    *"path=$INSTALL_DIR/current/mcp/Knapper.Mcp "*) ok "knapper.service runs from $INSTALL_DIR/current/" ;;
    *) die "the loaded knapper.service does not run $INSTALL_DIR/current/mcp/Knapper.Mcp. Install this release's units from $REL/ops/systemd/ (back the installed ones up outside /etc/systemd/system first), then re-run — nothing has been switched." ;;
  esac
  gate_strict "ACTIVATE. Point $INSTALL_DIR/current at $NEW_VER and restart knapper.service? Rollback = $ROLLBACK"
  # This run has been at its gates for minutes, and the host has an unattended
  # updater (ops/knapper-update.sh). Two things keep the two from overwriting
  # each other: an updater that is mid-install is waited out, and the switch
  # itself is refused if current is no longer the release this run started
  # from — activate-release.sh checks that under its own lock.
  ct "test ! -e /var/lib/knapper-update/applying" \
    || die "an unattended update is mid-install on this host (/var/lib/knapper-update/applying exists). Let it finish, look at what it did (journalctl -u knapper-update.service), and re-run — nothing has been switched."
  # Judged by where the link IS, not by the exit status: a connection that
  # drops after the rename reports failure over a switch that happened.
  case "$LAYOUT" in
    "releases/$CUR_VER") ct "sh $REL/ops/activate-release.sh --expect-current $CUR_VER $NEW_VER" \
        || warn "activate-release.sh reported failure" ;;
    *) ct "sh $REL/ops/activate-release.sh $NEW_VER" || warn "activate-release.sh reported failure" ;;
  esac
  [ "$(ct "readlink $INSTALL_DIR/current" || true)" = "releases/$NEW_VER" ] \
    || die "current does not point at releases/$NEW_VER — nothing was restarted by this run. If the switch was refused, $INSTALL_DIR/current is no longer releases/$CUR_VER, the release this run started from: something else (the unattended updater?) switched this host; re-run from the top. Check: sh $REL/ops/activate-release.sh --show"
  SWITCHED=1
  ct "systemctl daemon-reload && systemctl restart knapper.service" || after_switch_failed "the restart onto $NEW_VER failed"
  ok "restarted"
  wait_ready "$NEW_VER" || after_switch_failed "/health did not report $NEW_VER within 60s of the restart"
  # A changed long-running unit other than knapper's keeps its OLD definition
  # until it is restarted, and that restart (Sync's, say) is not this run's.
  for u in ${UNITS_DONE[@]+"${UNITS_DONE[@]}"}; do
    case "$u" in
      systemd/knapper.service) ;;
      systemd/*.service|systemd/*.service.example)
        n="$(basename "$(unit_target "$u")")"
        ct "systemctl is-active --quiet $n" && warn "$n changed and is running its OLD definition: systemctl restart $n when it suits you" ;;
      systemd/*.timer|systemd/*.timer.example)
        n="$(basename "$(unit_target "$u")")"
        ct "systemctl is-active --quiet $n" && warn "$n changed: systemctl restart $n, so that the schedule it is armed with is the new one" ;;
    esac
  done
fi

# ───────────────────────── 8. doctor ──────────────────────────
say "8. doctor — with the running service's own environment"
# From /proc/<MainPID>/environ, NUL-separated: every value intact (spaces
# included), the service's own PATH, EnvironmentFile= values included. `env -i`
# drops the operator's variables so doctor sees exactly what the service runs
# with. A stopped unit reports MainPID 0 — refused, never graded against
# built-in defaults.
if [ "$DRY_RUN" -eq 0 ]; then
  DOCTOR_RC=0
  DOCTOR_OUT="$(ct_stdin "bash -s" <<REMOTE
PID=\$(systemctl show knapper.service -p MainPID --value)
if [ "\${PID:-0}" -gt 0 ] && tr '\\0' '\\n' < "/proc/\$PID/environ" | grep -q '^Vault__RootPath='; then
  xargs -0 -a "/proc/\$PID/environ" sh -c 'exec runuser -u knapper -- env -i "\$@" $CLI doctor' sh
else
  echo "REFUSING: knapper.service is not running with a usable environment (MainPID=\${PID:-?})"
  exit 1
fi
REMOTE
)" || DOCTOR_RC=$?
  printf '%s\n' "$DOCTOR_OUT"
  [ "$DOCTOR_RC" -eq 0 ] || after_switch_failed "doctor exited $DOCTOR_RC — read the FAIL line above"
  REFUSAL="$(check_doctor_output "$DOCTOR_OUT")" || after_switch_failed "$REFUSAL — the running service is not enforcing it, whatever the unit says"
  ok "doctor all-ok, and every required knob it reports on is parsed"
fi

# ───────────────────────── 9. verify ──────────────────────────
say "9. verify — through the public URL, from the service host"
# --url is what makes the request traverse the edge, not which box runs it.
# --expect-this-version is correct HERE: the CLI is the build just unpacked.
if [ "$DRY_RUN" -eq 0 ]; then
  ct "set -a; . $VERIFY_ENV; set +a
      $CLI verify --url $PUBLIC_URL --expect-this-version --expect-access" \
    || after_switch_failed "verify FAILED — DIAGNOSE BEFORE ROLLING BACK. Read WHICH check failed:
         · '/up answers 200 with the monitoring token' alone, while the MCP
           surface passes → the CF_MONITOR_* pair in $VERIFY_ENV is stale.
           Nothing to do with this build; fix the credential, re-run verify.
         · 'the service is running this CLI's own build' → compare the two
           versions it names before touching anything.
         · connection refused right after a restart → startup race; re-run.
       Only if the MCP surface itself is broken is the release the suspect.
       This run waits below while you look. (No snapshot is taken.)"
  # Load-bearing: this is what catches a check that silently stopped running.
  # Update it whenever a release adds or removes a verify check.
  warn "expect 17 ok and NO skips. A lower count means a check is silently missing — do not accept 'all checks passed' alone."
  VERIFY_OK=1
fi

# ────────────────── 10. installed-file reconcile ──────────────
say "10. check-installed.sh"
if [ "$DRY_RUN" -eq 0 ]; then
  ct "sh $INSTALL_DIR/current/ops/check-installed.sh; echo \"exit=\$?\"" || true
  if [ "$HAS_DROPIN" -eq 1 ]; then
    warn "expect exit=0. Anything else is a unit that does not match the release, or something in /etc the release does not account for."
    # Read-only: the unit is as shipped, the drop-in holds environment only,
    # and unit + drop-in are what the service just started with.
    ct "sh $INSTALL_DIR/current/ops/site-conf.sh check" \
      || warn "site-conf.sh check did NOT pass — read it above before closing out"
  else
    warn "exit=1 from the knapper.service site-config diff is expected until the site values move to the drop-in (runbook §10.5). ZERO orphans is the thing to confirm."
  fi
fi

# ─────────────────────── 11. closeout ─────────────────────────
say "11. Closeout"
if [ "$DRY_RUN" -eq 0 ]; then
  ct "curl -s 127.0.0.1:3535/health | head -c 300; echo"
  ct "curl -s -o /dev/null -w 'public %{http_code}\n' $PUBLIC_URL"
  if [ -n "$MONITOR_SSH" ]; then
    say "Forcing a monitor run (proves the alert path is still wired)"
    mon "systemctl start $MONITOR_UNIT; journalctl -u $MONITOR_UNIT -n 8 --no-pager" || true
  else
    warn "KNAPPER_MONITOR_SSH unset — no forced monitor run; confirm the alert path another way"
  fi
fi

# ─────────── 11b. Retention — the reap that pairs with the sow ──────────
# The only deleting code in this file; see retention_step above.
retention_step

cat <<EOF

────────────────────────────────────────────────────────────────
 CLOSEOUT — for your deployment record
────────────────────────────────────────────────────────────────
 upgraded      $CUR_VER  →  $NEW_VER
 artifact      $(basename "$ART")
 sha256        $LOCAL_SHA
 rollback      $ROLLBACK
               (target's presence checked; the round trip is untested until rehearsed)
 log           $LOG

 Record: which units differed and what you did with each; the doctor and
 verify ok-counts; whether check-installed reported zero orphans; the
 monitor's post-run state; and what retention actually deleted.
 ⛔ Do not write a step as done unless its output is in the log above.
────────────────────────────────────────────────────────────────
EOF
