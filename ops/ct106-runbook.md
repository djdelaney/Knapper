# CT 106 deployment runbook

The condensed, Knapper-specific build sequence. The authoritative
requirements document is `obsidian-mcp-implementation-brief.md` (referenced
below as "brief") — **read brief §11's six mail-stack corrections and LXC
traps in full before building; every one is a failure already paid for in
this lab.**

Ops runbooks describe how to VERIFY live state, never what it was (house
rule, via Mailvec): when you must record observed state, date it and mark it
observed.

## Map: what exists when

The intended state after each section — a map of the build, not a record of
any run. Two review rounds found defects that were invisible section by
section and obvious against this table (a drill reading `.git` before §7
created it; a step in §5 configuring a unit whose environment §5 had already
captured). **If a section disagrees with this table, one of them is a bug —
resolve it, don't pick a winner.**

| After § | On disk | Running | Reachable | Deviations in force |
|---|---|---|---|---|
| 1 | bare rootfs; **archive #1** (pre-vault, disposable) | — | — | scratch CT 9nn, transient |
| 2 | mail stack | — | — | `MailReport always`, reverted in-section |
| 3 / 3b | rg 16, node, empty `/vault`, persistent journal | — | — | — (first reboot; DNS re-checked) |
| 4 | **`/vault` = Helios, syncing** | `obsidian-headless` | — | — |
| 5 | `/opt/knapper`, units | + `knapper` :3535, heartbeat timer | loopback | `_deploy-check/` + conflict fixture, transient and **synced to Dan's devices** while they exist; services stopped during gates |
| 6 | tunnel config, Access apps 1–2 | + `cloudflared` | prod hostname, loopback | — |
| 7 | **`.git`**, commit stamp, **archive #2** (first with history) | + commit timer | as §6 | scratch CT 9nn again |
| 8 | monitor + conf (on the HOST) | + monitor timer | as §6 | **`MAILTO` → drill address**; `/up` token replaced |
| 8b | smoke unit, disposable vault outside `/vault`, Access app 3 | + `knapper-smoke` :3536 | + smoke hostname | smoke unit/vault/route/app/connector; `LogToolCalls`; page-size override |
| 9 | production | `knapper`, `obsidian-headless`, 2 timers, monitor | prod hostname only | **all of the above must be zero** |
| 10 | + the PREVIOUS release's tarball, retained | as §9 | as §9 | — (steady state; repeats once per release) |
| 6.6–6.7 (optional, any time after §9) | transfer settings in the site drop-in + `REQUIRED_ENV`; Access app `/transfer` (Bypass) | as §9 | + `/transfer/*` unauthenticated, grant tokens only | — |

**Peak surface is §8b**: 2 Knappers, 2 hostnames, 2 ports, 3 Access apps, 3
service tokens, 2 vaults, 2 audit logs, 2 archives, 6 live deviations. That
row is what §9's checklist has to reverse in full.

Each identity below has exactly one job. Most of what goes wrong late in this
document is a reference that resolves to the wrong member of a pair:

| Identity | Belongs to | Never |
|---|---|---|
| Root Access app + token (§6.2), `CF_ACCESS_CLIENT_*` | Claude Code and the other connectors | the monitor |
| `/up` path-scoped app + token (§6.2), `CF_MONITOR_CLIENT_*`, `/etc/knapper-monitor.conf` | the host-side monitor only | the vault surface, or Claude Code |
| Smoke app + token, `<smoke-hostname>` :3536 (§8b) | the smoke instance | production, and gone by §9 |
| `/transfer` Bypass app (§6.6) | grant-carrying curl from agent shells, both directions | any path outside `/transfer`; never Service Auth or an identity policy (that would refuse every grant) |
| `106` / `knapper` / `mcp.example.com` | VMID for `pct` / the CT's own hostname / the public name | used interchangeably |
| `_deploy-check/` (§5) | live-vault acceptance gates — **synced to Dan's devices** | mistaken for isolated |
| `/var/lib/knapper-smoke/vault` (§8b) | the smoke instance — outside `/vault`, unreachable by its unit | inside `/vault` |
| Archive #1 (§1) | proof that restore works | an incident restore |
| Archive #2 (§7) | the only backup containing vault history | pruned before #1 |

## 1. LXC (brief §12.1, §11 traps)

On the Proxmox host:

- **Before `pct create`**: `casesensitivity` is inherited from the parent
  dataset at creation and is immutable afterwards, so check the PARENT —
  `zfs get casesensitivity <parent-dataset>` must read `sensitive`. If it
  does not, fix or choose a different parent and create the CT under that;
  doing this first turns a destroy-and-rebuild into a no-op.
- Debian 13 unprivileged CT, VMID 106, **`--hostname knapper`**, rootfs on
  `local-zfs`, 2 cores / 2–4 GB RAM / 16 GB. DHCP reservation first;
  `onboot: 1`, `startup: order=` after the other guests. Set the hostname
  explicitly and use it consistently: `106` is the VMID `pct` takes, `knapper`
  is what the machine calls itself, and the restore drill below has nothing to
  compare against if the second one is left to chance.
- **`nesting=1`** even with no Docker (systemd 254+ needs it for
  `LoadCredential=` tmpfs; without it units fail `243/CREDENTIALS`).
- **Pin DNS**: `pct set 106 --nameserver "<lan-resolver> 1.1.1.1"` — a blank
  field inherits the host's Tailscale MagicDNS, a black hole in a CT.
  Re-check `/etc/resolv.conf` after a reboot.
- **Confirm the rootfs itself came out case-SENSITIVE**, not just its parent:
  `zfs get casesensitivity <rootfs-dataset>` must report `sensitive`. If the
  parent check above was skipped and this reads `insensitive`, the remedy is
  destroy the CT, fix the parent, create again — the property cannot be
  changed in place, and discovering it from a `knapper doctor` failure (§5)
  means doing that with a synced vault already inside.
- **Verify `tmpdir: /var/tmp` in `/etc/vzdump.conf`** on the host (should
  exist from an earlier CT on this host — verify, don't assume), then prove backup BEFORE `.git`
  exists: `vzdump 106 --storage <backup-storage>` + `zstd -t` the artifact.
- If this host ALSO runs a scheduled backup product, that path is a separate
  proof: confirm a snapshot of this CT exists in its datastore after the
  first scheduled run, and that any offsite replication picked it up. A
  guest-selection of "all" is a configuration, not evidence. Also before
  `.git` exists.
- **Prove a RESTORE, not just a backup.** Everything above proves an archive
  exists and is not corrupt; none of it proves anything can be got back out,
  and this CT holds the only copy of vault git history (`.git` never syncs —
  §7). `zstd -t` is an integrity check on a container archive; it says
  nothing about whether the repository inside survived the unprivileged-CT
  `tmpdir` handling. Same principle as the bullet above, one step further
  down the chain: an untested restore is a configuration, not evidence.

  ⛔ **Do not START the restored container.** It carries the same Obsidian
  Sync device identity, the same enabled units and the same MAC as the
  original: boot it and `ob sync --continuous` comes up as a SECOND client,
  with the same device name, pushing an OLDER tree at the live vault — the
  vault-wide rollback hazard §7 warns about, arriving through a door this
  drill opened. (`knapper-commit.timer` and the heartbeat start too, and two
  containers with one MAC collide on the LAN and the DHCP reservation.)
  Inspect it cold, from the host. Use a scratch VMID from a range reserved
  for throwaways (9xx here) — this runs twice, and a collision with a real
  or planned guest is a bad way to learn the numbering.

  **First pass — HERE.** At this point in the build there is no `/vault`
  (created in §3), no vault content (§4) and no `.git` (§7), so this pass
  proves only that the restore MECHANISM works — which is the honest limit
  of what any backup taken now could prove:

  ```sh
  pct restore 9<nn> <archive> --storage <storage>   # needs room for a second rootfs
  pct mount 9<nn>                                   # NOT pct start
  cat /var/lib/lxc/9<nn>/rootfs/etc/os-release      # rootfs is populated…
  cat /var/lib/lxc/9<nn>/rootfs/etc/hostname        # …must read `knapper` (§1) —
                                                    # restoring the WRONG archive is
                                                    # the error this catches, and only
                                                    # if you know what to expect
  pct unmount 9<nn> && pct destroy 9<nn>
  ```

  **Second pass — after §7**, against a backup taken AFTER `git-init`, which
  is why §7 says to run `vzdump` again first. This is the pass that matters,
  because it is the only one that can see the irreplaceable part:

  ```sh
  pct restore 9<nn> <fresh-archive> --storage <storage>
  pct mount 9<nn>
  git --git-dir=/var/lib/lxc/9<nn>/rootfs/vault/.git log -1
  git --git-dir=/var/lib/lxc/9<nn>/rootfs/vault/.git fsck --no-dangling
  pct unmount 9<nn> && pct destroy 9<nn>
  ```

  `fsck`, not just `log`: `git log` walks commits and prints happily until it
  needs a damaged object, so it passes on a truncated packfile or a missing
  blob — and `vzdump` of a RUNNING CT can capture the moment a `knapper
  commit` was mid-flight. That narrow window is exactly what this drill
  exists to catch. If `fsck` ever gets too slow for the repo's size, the
  cheap floor is `git rev-parse HEAD && git cat-file -e HEAD^{tree}`.

  **A failing `fsck` on pass 2 has two candidate causes**, and the commit
  timer is live by then (§7 starts it before taking that backup): the backup
  path may be broken, or this archive may simply BE the mid-commit capture.
  Distinguish before concluding: stop `knapper-commit.timer`, take another
  `vzdump`, re-run the check. Still failing means the backup path; clean
  means you caught the window, which is worth knowing but is not a backup
  defect — real backups run against a live timer.
  If the container must be booted, remove its network interface AND disable
  `obsidian-headless` in the mounted rootfs before the first start.

  §7 and §9's checklist call the second pass back in, because nobody re-opens
  §1 mid-build.

  **This first archive is disposable, and it is dangerous to keep unlabelled.**
  It restores cleanly, passes every integrity check, and contains no vault
  and no history — so during an incident "restore the backup of 106" can
  select it and succeed at nothing. Once §7's post-`git-init` archive
  verifies, prune this one or mark it in the storage's notes field:
  `pre-git, mechanism proof only`.

## 2. OS baseline (brief §11)

`unattended-upgrades` (Debian-Security only, no auto-reboot), `msmtp` +
`msmtp-mta` + `bsd-mailx` (never `mailutils`), a dedicated Fastmail app password
inline in msmtprc, `set_from_header on` in the defaults block, **NO** to the
AppArmor debconf prompt, log via `syslog LOG_MAIL`. Mail to
`lab@example.com`; prove the unattended-upgrades mail path specifically
(`MailReport "always"` → run → confirm arrival → back to `on-change`).
Test cron entries with `env -i` and cron's real PATH.

`msmtp-mta` is not optional dressing: it is what provides `/usr/sbin/sendmail`,
and `bsd-mailx` DEPENDS on an MTA — install it without staging `msmtp-mta`
first and apt satisfies that dependency by pulling in `exim4`. `mailutils`
stays forbidden for the same reason in reverse: it ships its own MTA and
takes over the sendmail path.

## 3. Runtimes + service user

```sh
# jq is not in the Debian 13 LXC base and §5's health check pipes into it.
# A missing jq there fails as `jq: command not found` with the curl having
# already succeeded, which reads like the health endpoint being broken.
apt install git jq
# ripgrep 16+ from the RELEASE build, NOT apt: Debian 13 ships 14.x, which
# reports "searches": 0 for a query with no matches and so empties the
# scannedFiles evidence behind every "no match" answer; and rg 15 lets a glob
# character class match '/', which vault_files' glob translator (following
# rg 16) does not. `knapper doctor` fails on anything older. Pin the
# version; never float latest.
# The hash is pinned WITH the version: this binary is on every search path
# the vault has, so a tampered download must fail here, loudly, not install.
# It is ripgrep's own published .sha256 for this asset (checked 2026-12-10);
# bump both lines together, with ci.yml's and ops/claude-cloud-setup.sh's
# copies (tests/shell/test_ripgrep_pin.sh fails CI on any drift).
RG=16.0.0
RG_SHA256=54268ab4643c00a290a29b0086066d64b3f56236dd805ec64629a86f9bd29fd0
curl -sSLf -o /tmp/rg.tar.gz \
  "https://github.com/BurntSushi/ripgrep/releases/download/${RG}/ripgrep-${RG}-x86_64-unknown-linux-musl.tar.gz"
echo "${RG_SHA256}  /tmp/rg.tar.gz" | sha256sum -c -   # must print OK; stop here if not
tar xzf /tmp/rg.tar.gz -C /tmp
install "/tmp/ripgrep-${RG}-x86_64-unknown-linux-musl/rg" /usr/local/bin/rg
rg --version                                  # must report 16.x or newer
# Node 22 (NodeSource) for the Obsidian CLI:
npm install -g obsidian-headless@<PINNED>     # pin the version; never float latest
useradd -r -m -d /home/knapper -s /usr/sbin/nologin knapper
mkdir -p /vault /var/lib/knapper/locks /opt/knapper
chown -R knapper:knapper /vault /var/lib/knapper
```

`/vault` on the CT's local rootfs — **NEVER NFS** (house policy; watchers
and locking misbehave), and **only on a case-SENSITIVE filesystem** (ext4
is; per-path lock identity and duplicate detection assume distinct strings
are distinct files — `knapper doctor` fails otherwise). §1 already proved
this for a ZFS rootfs, where it cannot be fixed after the fact.

⛔ **`sudo` is NOT installed on a stock Debian 13 LXC**, so every
`sudo -u knapper …` you may be reaching for fails with `command not found`.
This document uses **`runuser -u knapper --`** throughout instead. Do not
`apt install sudo` to make the habit work: `runuser` is the purpose-built
tool for root→service-account (no PAM, no policy file, no setuid binary),
and a container with no interactive users has no other reason to carry sudo.
Where the target reads the service user's home — anything invoking `ob` —
pass `HOME` explicitly, because `runuser -u … --` does not set it:

```sh
runuser -u knapper -- env HOME=/home/knapper ob sync-status --path /vault
```

## 3b. Make the journal persistent (BEFORE the service runs)

Numbered separately because it is a prerequisite with its own verify-and-reboot
loop, not a detail of installing packages — sections are what people skim, and
this one must not be skipped.

Knapper writes no log file. It logs structured JSON to stdout and systemd
routes that to journald, which owns rotation, size caps and retention. The
tool errors agents receive say *"details in the server log"* — that promise
is only as good as the journal's durability, and journald's default
`Storage=auto` keeps logs in RAM ONLY unless `/var/log/journal` exists. On a
fresh CT it does not, so a crash followed by a reboot destroys exactly the
evidence the crash was worth investigating for.

```sh
mkdir -p /var/log/journal
systemd-tmpfiles --create --prefix /var/log/journal
# The drop-in directory does NOT exist on a fresh Debian CT — without this
# the heredoc below dies on redirection and journald keeps its RAM-only
# default while the rest of this section reads as if it were configured.
mkdir -p /etc/systemd/journald.conf.d
cat >/etc/systemd/journald.conf.d/knapper.conf <<'CONF'
[Journal]
Storage=persistent
SystemMaxUse=512M
SystemMaxFileSize=64M
MaxRetentionSec=90day
CONF
systemctl restart systemd-journald
```

**Verify** (do not assume — this is the whole point):

```sh
journalctl --header | grep -i 'file path'   # must be under /var/log/journal
journalctl --disk-usage
systemctl reboot                            # then, after it comes back:
journalctl --boot=-1 | tail                 # last boot's logs still readable
cat /etc/resolv.conf                        # §1's DNS pin, checked at the reboot it warned about
```

That `resolv.conf` read is not incidental: this is the FIRST reboot of the
build, and §1's nameserver pin says to re-check after one. It must still read
`<lan-resolver> 1.1.1.1` — if MagicDNS came back, the first thing to fail is
`ob login` in §4, and it fails in a way that looks like an Obsidian problem.

Knapper does not exist yet at this point, so the previous-boot read above
uses whatever the CT already logs — that is what proves persistence. Repeat
it against the service itself once §5 has it running and it has survived one
reboot: `journalctl --boot=-1 -u knapper | tail`.

Sizing note: `SystemMaxUse` is the cap for the WHOLE journal, shared with
every other unit on the CT, not a per-service quota. 512M against a 16 GB
rootfs leaves ample headroom; raise it if a busy period truncates history
sooner than 90 days.

## 4. Obsidian Sync (brief §5 — both flags load-bearing)

As the knapper user (interactive, needs Dan's Obsidian credentials):

```sh
ob login
ob sync-setup --path /vault --vault Helios --device-name obsidian-mcp
ob sync-config --path /vault --conflict-strategy conflict --file-types image,audio,video,pdf,unsupported
ob sync-status --path /vault --json    # verify before proceeding
```

Every `ob` command defaults to the **current directory** — pass
`--path /vault` on all of them, always. Run the verification with the
service's own user and environment
(`runuser -u knapper -- env HOME=/home/knapper ob sync-status --path /vault`
— `runuser`, not `sudo`; see §3), not just from an interactive root shell.

- `--conflict-strategy conflict`: conflict FILES, never auto-merge — the
  MCP's conflict gate depends on it.
- `--file-types ... unsupported`: without it, `.py`/`.sh`/`.json` silently
  never sync (multi-day incident 2026-08-03).

Install `obsidian-headless.service` from `ops/systemd/`, start, and
**verify content arrives including `.sh`/`.py` files**. The publish tarball
that puts `ops/` on the CT does not land until §5, so copy this ONE unit
from the repo now — `scp ops/systemd/obsidian-headless.service
root@<ct-address>:/etc/systemd/system/` — then `systemctl daemon-reload` and
`systemctl enable --now obsidian-headless`. §5's bulk copy re-installs this
same file, which is harmless if you left it alone — **but if you edited it**
(a different vault path or service user), re-apply that edit after §5's copy
and reload, or Sync stops and the symptom surfaces sections later. Sync must
be running and healthy before §5: the
heartbeat probe gates mutations on it, and `knapper doctor` fails on a
stale heartbeat.

⚠️ **`ob sync-status` is a CONFIGURATION probe, not a health probe.** Verified
against obsidian-headless 0.0.14 on 2026-08-13: it reads a config file off
disk, makes no network call, and exits **0** with the sync unit stopped, with
the network down, and when not logged in. Its `--json` payload is
configuration only — `vaultId`, `vaultPath`, `syncMode`, `conflictStrategy`,
`deviceName`, … — with **no health field to check against**. Do not treat a
clean `sync-status` as evidence that anything is syncing; `ops/sync-heartbeat.sh`
uses it only to catch an unconfigured vault and to resolve `vaultId`.

The health signal is **`~/.config/obsidian-headless/sync/<vaultId>/sync.log`**,
which `ob sync --continuous` appends to on a ~30s cadence. Facts the probe
depends on, all measured on CT 106 2026-08-13 — re-verify if `ob` is upgraded:

- **`Fully synced` means "this cycle completed", NOT "the vault is in sync."**
  It is printed immediately after `File too large to sync (… max 5.00 MB)`, so
  a permanently rejected file yields an endless green signal. The heartbeat
  measures TRANSPORT health only.
- **Obsidian Sync refuses any file over 5 MiB** (5,242,880 bytes inclusive —
  bisected 2026-09-26 from a Mac, where the refusal happens at the ORIGIN's
  upload), silently as far as the vault is concerned. That makes `--file-types … video` above largely decorative,
  and it is why Knapper needs its own size guard (tracked separately).
- **`Fully synced` survived a severed network for ~57s** before `ob` noticed —
  its own detection latency, and the floor on how fast any log-derived gate
  can fail. Recency alone is not proof; the probe matches the disconnect lines
  explicitly.
- **Spontaneous disconnect/reconnect is normal operation** — 1–2 unprovoked in
  a 1h50m window, longest 23.8s. Shorter than the 60s timer period, so it can
  cost at most one skipped touch against the ~5 touches of slack in
  `Sync__MaxAgeSeconds`. A single skipped touch is not an outage. Re-run
  `grep -c 'Disconnected from server'` after a week of steady operation before
  treating that budget as validated rather than merely un-contradicted.
- **`Disconnected from server` is also emitted on clean shutdown**, so the
  message alone does not distinguish network loss from the service stopping.
  The probe's `systemctl is-active` check short-circuits the shutdown case.
- **`sync.log` never rotates on its own** (~115 KB/day idle). The drop-in is
  `ops/logrotate/knapper-sync-log`, installed in §5 with the rest of `ops/` —
  it cannot be installed here, because the tarball carrying it does not land
  until then. It **must** use `copytruncate`: `ob` holds the file open, so a
  plain rename leaves it writing to the rotated inode while `sync.log` stays
  empty, and the heartbeat starves until the service is restarted. Nothing
  breaks in the days before §5; the growth rate is slow by design.

## 5. Knapper

Configure the service ONCE, here, before anything reads its environment —
every value below is knowable now, and the environment captured further down
is only as good as the configuration being finished when it is taken.

**Where the values go: the site drop-in, never the unit.** `knapper.service`
is installed byte-for-byte as shipped and is never edited. Everything this
deployment sets for itself lives in
`/etc/systemd/system/knapper.service.d/site.conf`, which systemd applies on
top of the unit and which no release ships or replaces. The template beside
the unit (`ops/systemd/knapper.service.d/site.conf.example`) carries every
optional setting commented out, with its reason. Two rules, both checked by
`check-installed.sh`: the drop-in holds `Environment=` lines only, and it is
the only file in that directory. That split is what lets "does `/etc` match
the release?" have a yes-or-no answer (§10.2) — and what lets a release that
changes a unit simply replace it.

The values:

- paths, if they differ from the unit's defaults;
- NOT `Mcp__AllowedHosts__0`. The public hostname belongs to §6.3's Access
  block (commented out in the template): the server REFUSES to start with
  a public hostname allowed and Access off, because that pair is the whole
  vault served to whoever reaches the name. Setting it here makes the
  `enable --now` below fail;
- `Sync__MaxAgeSeconds=300` — see the sync-gate bullet below for why it is
  pinned explicitly.
- `Sync__MaxFileBytes=5242880` — the largest file Obsidian Sync will carry;
  a write producing more is refused `[TooLargeToSync]`. Pinned here for the
  same reason as `MaxAgeSeconds`: nobody reading the configuration could
  otherwise see the ceiling that governs what agents may write. It is a
  property of the SYNC PLAN, not of Knapper — if the plan's limit changes,
  this is the knob. 5242880 is the standard plan's limit MEASURED, 5 MiB
  inclusive (2026-09-26: a 5,242,880-byte note synced from a Mac to CT 106
  byte-exact, 5,242,881 bytes was refused "File too large to sync (5.00 MB,
  max 5.00 MB)"). After a plan change or an `obsidian-headless` upgrade,
  re-measure before trusting it: drop synthetic notes of N and N+1 bytes into
  the vault on a Mac, read the Mac's Sync activity log, confirm arrival here
  with `vault_files` (`includeSha`), then delete them promptly so the commit
  timer does not capture them. Too high strands files SILENTLY while too low
  merely refuses them out loud.

- `Conventions__*` — this vault's note-writing conventions (Helios: all three
  flags, plus its style line and `NewNoteFolder=Quicknotes`; the template
  carries them commented out). Set them here, in the same edit: an
  unconfigured server boots clean with every check green and simply tells
  agents nothing about how notes are written here — the silent direction.
  The `doctor` line prints what it parsed: `ok Conventions parse
  (wikilinks-only, no-new-frontmatter, no-new-tags, style text, new notes in
  Quicknotes/)`. A Style value with spaces needs the whole assignment quoted:
  `Environment="Conventions__Style=…"`.
- `Mcp__DataProtectionKeysPath=/var/lib/knapper/dataprotection-keys` — the
  shipped unit carries it live (0.11.1+). Without it, `ProtectHome` leaves the
  framework no profile and it logs three Data Protection warnings on every
  start; with it, only EventId 35 remains, once per key creation (first
  start, then ~every 90 days). Confirm with `journalctl -u knapper -b | grep
  -c DataProtection` after a SECOND restart: 0.
- `Mcp__VaultName` — the vault's display name in the server instructions
  (Helios: `Helios`). Unset, they name none: harmless, but agents lose the
  name the operator's own notes use. Since 0.11.0; before that the name was
  compiled in.
- `Vault__ArchivedPrefixes__0=<folder>` — IF this vault keeps superseded
  copies in a folder agents should leave alone (Helios: `Archive`). Set it
  here, in the same edit as everything else, because the failure is silent in
  the useful direction only once: a server started without it serves the
  archive to every search and accepts every edit to it, and nothing anywhere
  says so. The `doctor` line below prints the parsed value — `ok
  Vault:ArchivedPrefixes parses (Archive)` — and a bare `ok` is not what to
  look for, `(none)` is what an unset variable reads as. Verify the folder
  name against the vault itself (`ls /vault`), ordinally: the match is
  case-sensitive and boundary-aware, so `Archive` protects neither `archive/`
  nor `Archived Recipes/`.
- `Lint__BaselinePath=/var/lib/knapper/lint-baseline.json` — shipped live in
  BOTH knapper.service and knapper-commit.service, and the two must match: the
  CLI writes the record with the commit unit's environment (§7) and the server
  reads it. Nothing to do until §7's first accept; with no record, `vault_lint`
  reports every finding and says so (`baselineCommit: null`).

The ONE edit that genuinely cannot happen yet is §6.3's Access block (and
the public hostname that rides in it): the AUD does not exist until the
Access app does. That edit carries its own
`daemon-reload` + `restart`, and re-running the `doctor` line below after it
is the cheapest way to confirm the configuration still says what you think.

```sh
# On the dev box: ops/publish.sh, then
#   scp artifacts/knapper-<v>+g<ref>-linux-x64.tar.gz root@<ct-address>:/opt/knapper/
#
# ⛔ /opt/knapper, NOT /tmp. /tmp is RAM-backed on the CT and cleared on boot;
# the retained tarball is what a release directory is rebuilt from if it is
# ever in doubt, and §9's checklist re-asserts that it is still there.
#
# THE LAYOUT (§10 explains why): one directory per release, and a link the
# units run from.
#   /opt/knapper/releases/<v>+g<ref>/{cli,mcp,ops}   never written to after unpacking
#   /opt/knapper/current -> releases/<v>+g<ref>      what every unit names
# --no-same-owner: the archive records the build machine's uid, which on this
# host belongs to nobody now and may belong to somebody later.
mkdir -p /opt/knapper/releases/<v>+g<ref>
tar --no-same-owner -xzf /opt/knapper/knapper-<v>+g<ref>-linux-x64.tar.gz -C /opt/knapper/releases/<v>+g<ref>
sh /opt/knapper/releases/<v>+g<ref>/ops/activate-release.sh <v>+g<ref>   # creates the link; restarts nothing
cp /opt/knapper/current/ops/systemd/*.{service,timer} /etc/systemd/system/
# ob's sync.log has no rotation of its own and the heartbeat reads it.
# copytruncate is mandatory (ob holds the fd) — see §4.
cp /opt/knapper/current/ops/logrotate/knapper-sync-log /etc/logrotate.d/
logrotate --debug /etc/logrotate.d/knapper-sync-log   # parses? names the real log?
# The unit stays EXACTLY as shipped. This deployment's values go in the drop-in:
mkdir -p /etc/systemd/system/knapper.service.d
cp /opt/knapper/current/ops/systemd/knapper.service.d/site.conf.example \
   /etc/systemd/system/knapper.service.d/site.conf
$EDITOR /etc/systemd/system/knapper.service.d/site.conf   # the values listed above
systemctl daemon-reload
# NOT knapper-commit.timer — it runs `knapper commit`, which fails on a vault
# with no .git, and the repo is not created until §7. It starts there.
systemctl enable --now knapper-heartbeat.timer knapper.service
# doctor reads env, not the service unit — so take the environment from the
# RUNNING SERVICE instead of retyping it. A hand-copied list is a second source
# of truth that drifts silently: doctor then passes against a configuration
# nothing runs.
#
# ⛔ Read it from /proc/<pid>/environ (the unit's MainPID), NOT from `systemctl show -p
# Environment --value`. That property is one space-separated string, and the
# old recipe expanded it UNQUOTED on the assumption that no value contains a
# space. `Conventions__Style` does (0.10.0), so the word-split handed `env` a
# fragment of it as the COMMAND to run. The process's environ is NUL-separated,
# so every value arrives intact — and it is the environment the service
# actually started with, not a re-reading of the unit file, which is the
# stronger claim anyway: an edit that was never followed by a restart shows up
# here as the old value, which is the truth about what is running.
#
# It also closes the PATH trap the old recipe had to pin by hand: the service's
# PATH is systemd's manager PATH (it includes /usr/local/bin, where §3 pinned
# ripgrep), and it is IN the process environment. `env -i` then drops the
# operator's own variables, so doctor sees exactly the service's environment —
# over SSH the operator's login PATH coincidentally found rg, over `pct exec` it
# did not, and doctor reported `rg → not found` on a CT whose /health
# simultaneously reported ripgrep 15.2.0.
#
# The guard is load-bearing: a stopped unit reports MainPID 0, and doctor run
# against built-in defaults can report all-ok — the "graded a configuration
# nothing runs" failure this recipe exists to remove. Values from an
# `EnvironmentFile=` are covered too (they are in the process environment),
# which the old property read never was.
PID=$(systemctl show knapper.service -p MainPID --value)
if [ "${PID:-0}" -gt 0 ] && tr '\0' '\n' < "/proc/$PID/environ" | grep -q '^Vault__RootPath='; then
    tr '\0' '\n' < "/proc/$PID/environ" | grep -E '^(Vault|Sync|Mcp|Conventions)__'  # eyeball it once: is this the config you meant?
    xargs -0 -a "/proc/$PID/environ" sh -c \
        'exec runuser -u knapper -- env -i "$@" /opt/knapper/current/cli/knapper doctor' sh &&  # must be all-ok
    curl -s 127.0.0.1:3535/health | jq .status &&                                         # "ok"
    runuser -u knapper -- /opt/knapper/current/cli/knapper verify --url http://127.0.0.1:3535/
else
    echo "REFUSING: knapper.service is not running with a usable environment (MainPID=${PID:-?})." \
         "Fix this before continuing; nothing below proves anything without it." >&2
fi
```

`doctor`'s ripgrep line names the binary it resolved
(`rg → /usr/local/bin/rg → ripgrep 15.2.0 …`), so this is also where you
confirm the pinned build from §3 is the one in use rather than an apt 14.x —
and where a `not found` says which PATH it searched instead of leaving you to
guess. That is the check that makes the paragraph above diagnosable rather than
merely avoidable.

These blocks are written to be pasted into an interactive root shell, so no
guard here calls `exit` — that would close the shell rather than stop the
step. A refusal prints and stops the chain; read the output, do not assume the
absence of red means the checks ran.

`knapper verify` is READ-ONLY by design and stays that way: at this point
`/vault` is already Helios via Sync, so a write test would land real notes on
Dan's devices. From loopback it checks the contract the wire carries — the
14 locked tool names exactly (a partially-registered surface answers
`tools/list` without complaint), the routing instruction, a no-match search
that still reports `scannedFiles > 0` (the live rg-14 regression check),
a well-formed completeness envelope, whole-file SHAs on reads, and a typed
`[NotFound]` from the mutation surface. It announces the ingress checks it
SKIPPED over loopback; §6 re-runs it through the tunnel, where those are the
point.

Acceptance before ingress — the deployment-specific half, none of which any
repo test can reach. Do it in a scratch subtree (`_deploy-check/`, removed
afterwards through the tools where the tools can — the conflict fixture and
the folder itself are the two exceptions, see the conflict gate below), never
against real notes.

⚠️ **This scratch is SYNCED. §8b's is not.** The word covers two different
things in this runbook and only one of them is contained: `_deploy-check/`
lives inside `/vault`, which by §4 is Helios, so the subtree *and* the fake
`X (Conflicted copy 2026-01-01).md` replicate to every device Dan owns while
these gates run — including a phone that is offline now and picks them up
after cleanup. §8b's disposable vault lives outside `/vault` and its unit
cannot even write there. Keep the fixtures few, obviously named, and short-
lived, and confirm at §9 that the DELETION propagated rather than merely
happened on the CT. (The conflict fixture also degrades `/up` vault-wide
while it exists — harmless here because the monitor arrives in §8, but a
reason not to re-run these gates casually afterwards.)

**How to issue a mutation**, since four of the five gates below turn on one and
nothing else in this runbook produces one: the CLI is read-only
(`git-init|commit|status|doctor|audit-tail|version|verify`, and `verify` is
deliberately read-only — §5 above), so the gates are driven as raw JSON-RPC
`tools/call` over the loopback same-box exemption — which, with Access on,
reaches the MCP endpoint only because the smoke unit sets
`Mcp__Access__AllowLoopbackMcp=true` (production never does; there a loopback
`tools/call` answers 401). Two details that cannot be
guessed from the code: responses come back as **SSE** (`data: {…}` — strip the
prefix before `jq`), and the transport is **stateless**, so no `Mcp-Session-Id`
is issued and nothing has to be echoed back on the next call.

```sh
mcp() {   # one JSON-RPC call in, one JSON object out
  curl -sS -X POST http://127.0.0.1:3535/ \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d "$1" | sed -n 's/^data: //p'
}

# THE PROBE. A conditional edit against a path that cannot exist: every gate is
# checked before the lock and the fresh read, so this reaches the gate and
# writes NOTHING even when the gate is open. Use it for every gate below rather
# than a vault_create — /vault is Helios, and a probe that lands a file when the
# gate unexpectedly passes replicates that file to Dan's devices.
mcp '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{
  "name":"vault_edit","arguments":{
    "path":"_deploy-check/no-such-note.md",
    "expectSha256":"0000000000000000000000000000000000000000000000000000000000000000",
    "edits":[{"old":"x","new":"y"}]}}}' | jq -r '.result.content[0].text'
```

Read the bracketed code, not the prose:

| Gate state | Expected code |
|---|---|
| gate CLOSED (sync unhealthy, or a conflict file) | `[MutationBlocked]` |
| gate open, probe path absent | `[NotFound]` — the gate passed, nothing was written |

For the **conflict gate** the probe has to name the real files, since that gate
is per-path: aim the same call at the scratch note and at its
`(Conflicted copy …)` sibling, still with the all-zero `expectSha256`. Refused
reads `[MutationBlocked]`; not refused reads `[PreconditionFailed]`, which
means the gate let it through — the SHA check is what stops it, one step later,
and still without a write.

- **Sync gate, stopped**: `systemctl stop obsidian-headless` → within
  `Sync__MaxAgeSeconds` a mutation must fail `[MutationBlocked]`; restart and
  confirm it clears.

  ⚠️ This drill exercises **only** the probe's `systemctl is-active` check —
  it short-circuits before the log is ever read, so it cannot say anything
  about whether the health signal works. It previously claimed to be "the only
  test of `sync-heartbeat.sh`'s assumption", which is how a vacuous check
  survived all of v0.1.x. The drill below is the one that tests the signal.
- **Sync gate, running but not syncing** — the case `is-active` cannot see, and
  the one that matters. Leave the unit **active** and sever egress:

  ```sh
  nft add table inet knapper_drill
  nft add chain inet knapper_drill out '{ type filter hook output priority 0; }'
  nft add rule inet knapper_drill out tcp dport 443 drop

  # ── two DIFFERENT waits; the drill reads as broken if they are conflated ──
  # (a) ~95s — ob needs ~57s to notice, then one tick for the probe to withhold
  #     its touch. This is when the SIGNAL is observable:
  systemctl is-active obsidian-headless          # still active — that is the point
  tail -3 ~knapper/.config/obsidian-headless/sync/*/sync.log   # the disconnect
  journalctl -u knapper-heartbeat --since -3m | grep withheld  # the probe agreed
  # (b) ~357s from the cut — the heartbeat must age past Sync__MaxAgeSeconds
  #     (300s) before anything is REFUSED. Only now does a mutation fail
  #     [MutationBlocked]; issued at (a) it SUCCEEDS, correctly, and reads as a
  #     failed gate. Arithmetic: ~57s (ob) + up to one 60s tick + 300s ≈ 417s
  #     worst case, ~357s typical — and every term is measured or pinned.
  nft delete table inet knapper_drill
  ```

  ⚠️ **The wait to observe the signal is not the wait to observe the refusal.**
  Withholding the touch is all the probe does; the REFUSAL is Knapper reading
  a heartbeat older than `Sync__MaxAgeSeconds`, five more minutes downstream.
  Doing (b) at (a)'s timing produces a successful mutation and looks like the
  gate failing open, which is the opposite of what happened.

  ⚠️ Block the **port, not the IP** from `ss`. `ob` reconnects to a different
  Cloudflare edge on recovery (`172.67.74.64` → `104.26.0.147` observed), so a
  single-IP block severs nothing and produces a confident false pass. Expect
  ~57s before `Disconnected from server` appears; that latency is `ob`'s, not
  the probe's.

  That window is the fail-closed budget, which is why it was pinned
  explicitly in the unit above rather than left to `appsettings.json`: nobody
  reading `knapper.service` could otherwise see how long sync may be dead
  while writes still land. With the heartbeat timer at 60s, the honest
  statement is "up to ~5 minutes of dead sync is invisible to agents" — and
  this test has a number to wait for instead of a guess.

  ⚠️ "At 60s" is only true because `knapper-heartbeat.timer` pins
  `AccuracySec=1s`. systemd's default is 1min, which on a 60s period let
  firings slip to **116s** here (measured 2026-08-13, `RandomizedDelayUSec=0`),
  roughly halving the margin. Verify it survived install:

  ```sh
  pct exec 106 -- systemctl show knapper-heartbeat.timer -p AccuracyUSec
  # AccuracyUSec=1s   ← 1min means the drop-in did not take
  ```

  The probe also logs every withheld touch, which is the only durable record
  of how close this deployment has come to the budget — `ob`'s own log cannot
  answer it reliably (it prints `Disconnected from server` on clean shutdown
  too, so a naive count over-reported 10 events against 5 real ones here):

  ```sh
  pct exec 106 -- journalctl -u knapper-heartbeat --since -7d | grep withheld
  ```
- **Size gate**: attempt a create larger than `Sync__MaxFileBytes` → must fail
  `[TooLargeToSync]`. Unlike the fixtures above this leaves NOTHING behind and
  is safe against Helios: the point of the gate is that the write is refused,
  so no oversized file is ever created to replicate to Dan's devices. Confirm
  `knapper doctor` also reports no oversized files already present — that
  covers one written by a shell on the box, or predating the guard.

  ⚠️ Neither covers a note made oversized on ANOTHER device. Measured
  2026-09-26: the originating Mac refuses the upload itself ("File too large
  to sync" in its own Sync activity log), so the note reaches no other
  replica and CT 106 is never told it exists — nothing here, `sync.log`
  included, can detect it. Knapper answers `[NotFound]` for it and
  `truncated: false` means exhaustive over what Sync carries. A clean
  `doctor` is not proof that no device holds an unsynced note; to check,
  read that device's Sync activity log. Accepted as a documented limit
  (`docs/extending.md`, open decisions).
- **Conflict gate**: create `X (Conflicted copy 2026-01-01).md` beside a
  scratch note; mutations to BOTH must be refused until it is removed.
  Prefer a conflict file Sync itself produced if one has appeared.

  ⚠️ **This fixture can only be removed out-of-band, and that is correct.**
  `vault_delete` on a conflict file is refused by the very gate under test —
  agents never resolve Sync conflicts, a human does — so the fixture needs
  `rm`. The scratch subtree needs `rmdir` for a different reason: there is no
  `vault_rmdir` in the tool surface and there is not meant to be. Folder
  CREATION is a deliberate act with a tool behind it; folder REMOVAL has no
  tool at all, because a recursive delete is the one operation whose blast
  radius an anchored, hash-conditioned contract cannot bound. The asymmetry is
  intended. So §5's "removed afterwards through the tools" holds for the
  scratch NOTES and not for these two — and §9's checklist still applies to
  all of it: `rm` on the CT is not gone until Sync has propagated the deletion
  to a second device.
- **No fallback**: `systemctl stop knapper` → the client hard-fails; confirm
  no agent silently reaches the filesystem instead.
- **Two-process write races** (stale edit, simultaneous create) belong to
  §8b's disposable-vault session, not here — the repo's acceptance tier
  already proves them over the same wire against the same binary, and here
  the blast radius is Helios.

## 6. Ingress (brief §9 — B2: Cloudflare Access; B1 was dropped with the Python fork)

1. `cloudflared` via Cloudflare's apt repo; tunnel route
   `mcp.example.com → http://127.0.0.1:3535`. No LAN port, no
   port-forward. **Never set `httpHostHeader` to a loopback name** in the
   tunnel config: Knapper's local-caller exemption is loopback peer AND
   loopback Host, and rewriting tunneled requests to `localhost` would
   dress them up as same-box callers.
   **Decide how `cloudflared` gets upgraded, because no Knapper release does
   it.** Either by hand, on a schedule somebody owns, or unattended: add the
   repository's origin to the host's `Unattended-Upgrade::Origins-Pattern`
   (read the `o=` and `l=` values from `apt-cache policy`). Unattended needs
   one more piece: the package replaces the binary and does NOT restart the
   unit, so the old one keeps serving. Restart it from an apt
   `DPkg::Post-Invoke` hook when `/proc/` + the unit's MainPID + `/exe` reads
   `(deleted)`. `ops/deploy.sh` reports the tunnel's version against the apt
   candidate on every run under either policy.
   The route is live before any Access app exists, and that is safe ONLY
   because the origin does not yet allow the public hostname: until §6.3 the
   rebinding guard answers every tunneled request 403. That is also why the
   hostname cannot be set early — the server refuses to start with a public
   `Mcp__AllowedHosts__0` and Access off, rather than serve the vault to
   whoever finds the route in this window.
2. **BOTH Access applications, before the unit is touched.** One Cloudflare
   console session, two apps, two service tokens:

   - **Root app** for `mcp.example.com`: Managed OAuth for claude.ai /
     Desktop / iOS connectors; a service token for Claude Code. Rate-limit
     rule on the hostname. Its AUD → `Mcp__Access__Audience`.
   - **Path-scoped app** for `/up` → the external monitor, with its own
     service token. Its AUD → `Mcp__Access__MonitoringAudience`, which is
     accepted on `/up` and nowhere else.

   ⛔ **Both, here, because §6.3 is ONE edit and ONE restart.** These used to
   be two steps with the unit edit between them, which meant restarting into
   an empty `MonitoringAudience` — the single-app collapse in §6.4 — and
   living there until the second app existed. A build interrupted at that
   point, or an operator reading §6.3 as "the Access edit", ends up in the
   dangerous configuration by following the document. Write both AUDs down
   now; §6.3 spends them together.
3. Origin validation ON (the site drop-in,
   `/etc/systemd/system/knapper.service.d/site.conf` — never the unit) — **ONE
   edit, all five values, one restart**: `Mcp__AllowedHosts__0` (the REAL public hostname,
   not the shipped `mcp.example.com` placeholder), `Mcp__Access__Enabled=true`,
   `Mcp__Access__TeamDomain`, `Mcp__Access__Audience` (the root app's AUD),
   `Mcp__Access__MonitoringAudience` (the `/up` app's) — then
   `systemctl daemon-reload && systemctl restart knapper`. The template ships
   all five commented out; uncomment all five in the drop-in. This is the one edit §5 could not
   fold in, because neither AUD exists until the apps do, and the hostname
   may not be allowed before Access is on; re-run §5's `doctor` line
   afterwards so the captured environment matches the configuration again. The server
   refuses to start if it cannot fetch the signing keys — that refusal is the
   feature, and it warns if `MonitoringAudience` came out empty. It also
   refuses a public `AllowedHosts` with `Access__Enabled` still commented out,
   which is how a half-applied edit announces itself. A tunneled request keeps
   the public hostname, and the DNS-rebinding guard rejects every Host it does
   not recognize — so a typo there brings ingress up and then refuses all of
   it. Verify through the tunnel, not from the CT: a loopback `curl` passes
   the guard no matter what this is set to.
4. **Why two apps, and what one costs.** The `/up` app must be a genuinely
   SEPARATE application: startup refuses when `Mcp__Access__MonitoringAudience`
   equals `Mcp__Access__Audience`, because equal AUDs give the monitoring
   token the whole vault surface while the config still reads like a
   path-scoped restriction.

   Leaving `MonitoringAudience` **empty** is the **single-app setup**, and it
   is a downgrade with a name rather than a neutral choice: `/up` falls back
   to accepting the owner audience, so the monitor authenticates with the
   main app's token and a credential living in a config file on ANOTHER
   machine can read and mutate the whole vault. Two apps is the default; take
   one only deliberately.

   ⚠️ Note the two failure modes are **not** symmetric, and the safer-looking
   one is the trap. An EQUAL audience refuses startup — loud, immediate,
   impossible to miss. An EMPTY one boots clean, `doctor` reads all-ok,
   `/health` and `/up` are green, and `knapper verify` *skips* the asymmetry
   check (a single-app deployment has no `CF_MONITOR_*` pair to test with).
   A startup warning in the journal is the only signal, which is why §6.2
   creates both apps and §6.3 spends both AUDs — the empty state is reached
   by DOING NOTHING, and that makes it the likelier of the two by far.
5. **Put both service tokens in a file first, and never on a command line.**
   `knapper verify` reads its credentials from the environment for exactly
   one reason, stated in `Verify.cs`: "so the service-token SECRET never has
   to appear in a shell history". ⛔ **The obvious way to supply them defeats
   that.** An inline assignment —
   `CF_ACCESS_CLIENT_ID=… knapper verify …` — *is* the command line as far as
   the shell's history file is concerned, and both token pairs land in
   `~/.bash_history` in plaintext, on a box that is not the CT and is not
   covered by any of §1's backups or §7's rotations. This runbook printed
   that form at three call sites and produced the exposure it was written to
   avoid (found running §8b, 2026-08-16).

   ```sh
   install -m 600 /dev/null /root/.knapper-verify.env   # ONCE, on the box that runs verify
   ${EDITOR:-vi} /root/.knapper-verify.env
   ```

   Four lines, each an `export` — `export CF_ACCESS_CLIENT_ID=<token>.access`,
   `export CF_ACCESS_CLIENT_SECRET=<secret>`, and the
   `CF_MONITOR_CLIENT_ID` / `CF_MONITOR_CLIENT_SECRET` pair from the `/up`
   app. A line missing its `export` leaves the value in the shell and out of
   `verify`'s environment. `verify` refuses that before any request, naming
   the variable (2026-11-13: before it did, the bare probes failed with 401s
   that read exactly like Access refusing a valid token, and sent an outage
   diagnosis after a credential that had never been presented).

   Every `verify` run in this document then takes this shape, and nothing
   secret is ever typed, so shell history needs no special handling:

   ```sh
   ( . /root/.knapper-verify.env
     knapper verify --url https://mcp.example.com/ --expect-access )
   ```

   The subshell is not decoration: sourcing into the interactive shell leaves
   both tokens in the environment of every command run afterwards in that
   session.

   ⛔ **What decides whether this run tests ingress is the `--url`, not the
   box.** A PUBLIC URL goes out to the edge and back through the tunnel from
   anywhere — including the CT itself, which can reach its own public
   hostname — and a LOOPBACK URL skips every ingress check no matter where it
   is typed. The dev box and the Proxmox host are convenient, not required;
   what is required is that the URL is the public one. `--expect-access` is
   what makes "no skips" mean something: it asserts an Access edge fronts this
   URL, so a loopback URL typed by mistake FAILS the ingress checks instead of
   skipping them into a clean-looking run. Prefer the copy of `knapper` inside
   the CT — an external copy is a second artifact that upgrades must
   remember (§10.3).

   Now the skipped checks do the work: unauthenticated callers refused on
   both `/up` and the MCP endpoint, `/health` unreachable from outside, `/up`
   answering 200 with booleans only, and — with the monitor token supplied —
   that credential being refused at the vault surface.

   **A refusal has two shapes and both are correct**, so each ingress line
   prints the status it saw. Which shape you get depends on the matching
   application's POLICY TYPE, not on how wrong the caller was:

   | Request | Application | Refusal |
   |---|---|---|
   | no credentials → `/` | host app, has an identity policy (`OAuth ME`) | `302` → `YOURTEAM.cloudflareaccess.com/cdn-cgi/access/login/…`, which itself answers `200 text/html` |
   | monitor token → `/` | same — the token matches no policy there | `302`, as above |
   | no credentials → `/up` | monitoring app, Service Auth ONLY | `403`, flat: there is no human to send to a login page |

   Access decides at the edge in every row — stop `cloudflared` and the same
   `302` still arrives, which is how you prove the origin is not involved.

   ⚠️ `/health` is the one that reads wrong if you go in expecting a single
   answer. **With** a valid service token it passes Access, reaches the
   origin, and 404s because `/health` is loopback-only; **without**
   credentials it is a `302` from the edge and never reaches the box at all.
   Both are correct refusals and `verify` accepts either, naming which. An
   earlier version of this step promised "`/health` 404 from outside" flatly,
   which sent a diagnosis after the wrong status.

   **Read the `skip` lines, not just the red ones.** A missing `CF_MONITOR_*`
   pair does not fail the monitoring-token check, it SKIPS it, and a skimmer
   looking for red sees a clean run that proved nothing about the credential
   asymmetry. In a two-app deployment every line must read `ok` and exit must
   be 0; the only acceptable `skip` is the single-app one from §6.4, and only
   if that was a deliberate choice.
6. Watch for the redirect-URI / DCR failure class during claude.ai
   connector setup (bit this homelab's previous MCP go-live).
7. **Nothing may mutate the live vault until §7 completes.** Ingress is up
   from here, but the repo does not exist yet, so any write landing in this
   window is outside git history permanently — history begins at `git-init`.
   Nothing in §6.5 or §8b writes to Helios by design (the verifier is
   read-only, §8b uses a disposable copy); this line makes that a constraint
   rather than a happy accident. Connect no agent surface **to the live
   vault** before §9 — §8b does attach a real connector, pointed at a
   disposable copy, and that distinction is the whole of what makes it safe.

### 6.6 Transfer grants — downloads (v0.13.0+, optional)

Off by default; `docs/usage.md` has the settings and
`docs/proposals/transfer-grants.md` the design. Turning downloads on is two
changes, in this order, each verified before the next:

1. **Origin first.** Add to the site drop-in (`knapper.service.d/site.conf`, §5), then restart:
   `Environment=Transfer__PublicOrigin=https://mcp.example.com`,
   `Environment=Download__Enabled=true` and one
   `Environment=Download__AllowedPrefixes__0=<folder>`. Add the same three to
   `REQUIRED_ENV` in your `deploy.env` so §10's step 6b keeps checking them.
   `knapper doctor` must print `Transfer configuration coherent (downloads ON,
   1 allowed prefix(es), …)`. With no edge app yet, `verify`'s transfer line
   still passes, naming the EDGE: `…401 at the edge with the RFC 9728 pointer
   (Managed OAuth) — no Bypass covers /transfer`. Nothing under `/transfer`
   reaches the origin in this state.
2. **Then the edge.** One self-hosted Access application whose destination is
   the vault hostname with path `transfer`, carrying a single policy with
   action **Bypass**, include **Everyone**. Name it so it cannot be confused
   with the host app. The dashboard saves the policy and the application
   separately; a saved policy that shows "used by 0 applications" means the
   application was never saved, and nothing changed at the edge.

Verify from outside, with no credential (`--path-as-is` stops curl
normalizing the dot segment before it leaves):

```sh
U=https://mcp.example.com; A=$(printf 'A%.0s' $(seq 43))
for p in "/transfer/downloads/$A" "/transfer/..%2Fmcp" /transfer /transferx "/transfer/../mcp" /mcp; do
  printf '%-28s ' "$p"; curl -sS --path-as-is --max-redirs 0 -o /dev/null -w '%{http_code}\n' "$U$p"
done
```

| Request | Expected | Meaning |
|---|---|---|
| `/transfer/downloads/<43 chars>` | `401`, `WWW-Authenticate: KnapperDownload`, body code `DownloadInvalidToken` | the Bypass works and the ORIGIN's transfer route answered |
| `/transfer/..%2Fmcp`, `/transfer` | `404`, body code `NotFound` | the edge does not resolve an encoded slash; the origin's catch-all must |
| `/transferx`, `/transfer/../mcp`, `/mcp` | the host app's refusal (`401` + RFC 9728 pointer, or `302` to login) | the Bypass stops at the segment boundary and after dot-segment resolution |

Observed 2026-11-08 on this deployment: every row as above, and `knapper
verify` printing `ok the /transfer prefix answers only with transfer refusals
(downloads ON — the origin refused an unknown grant; …)` within a 17-ok run.
**A `200` on any row except a real grant fetch is an exposure — take the
Bypass application down before diagnosing.**

Then an end-to-end grant from a real harness: `vault_download_prepare` on a
file under the allowed prefix, the grant's `fetch` text run as written, the
landed file's sha256 equal to the grant's and to `sha256sum` of the file on the
CT. Read the prepare's audit line for its `Principal`:

```sh
grep download_prepare /var/lib/knapper/audit.jsonl | tail -1
```

Observed 2026-11-08: from Claude Code over the claude.ai connector (Managed
OAuth) the principal kind is `sub` — a per-user Access identity, not a
per-client one — with the email in `Client` as attribution only; no sandbox
or network-policy friction in the Claude Code desktop app; a 2.3 MB PDF
landed hash-verified, mode 0600, no temp file left. From a service token the
kind is `service`. The subject was STABLE across separate sessions: the
upload test hours later, from a new session started after a full app restart,
recorded the identical principal string (observed 2026-11-08). So
per-principal limits count the person, not the session. Re-check it if a
second harness is ever added.

⚠️ **A release that changes the tool surface is not visible to agents until
two caches are cleared**, and verify cannot see either: refresh the Knapper
connector in claude.ai's connector settings, and then fully QUIT and reopen
the Claude Code app. A new session alone keeps the cached manifest (observed
2026-11-08: two fresh sessions after the v0.13.0 deploy still listed 14 tools,
before the app restart). The same was seen at v0.6.0 for a live session.

### 6.7 Transfer grants — uploads (optional, after 6.6)

Off by default. The §6.6 Bypass already covers `/transfer/uploads/*`, so
enabling uploads is an origin change only: add
`Environment=Upload__Enabled=true` (and `Environment=Upload__AllowReplace=true`
only if agents may replace existing files — always conditional on a fresh
hash; brief §7 keeps it off by default) to the site drop-in and to `REQUIRED_ENV`,
then restart. `knapper doctor` prints `uploads ON (create only)` or
`(replace allowed)`, and `verify`'s transfer line gains `uploads ON — the
origin refused an unknown grant`.

First-deployment measurements, dated and marked observed when taken:
- a 2–5 MB upload end to end from a real harness: prepare, the grant's
  `send` text run as written, commit, and the landed file's sha256 equal to
  the source's. curl sends `Expect: 100-continue` above 1 MiB; if the edge
  does not relay the interim `100`, the upload still succeeds about one
  second later, which is the only cost;
- the audit chain for that upload: `upload_prepare`, `upload_transfer`
  (`ready`), then the mutation's `create` (or `replace`) lines, all with the
  same `GrantId`:
  `grep '"GrantId":"<grant-id>"' /var/lib/knapper/audit.jsonl`.

Observed 2026-11-08 on this deployment (v0.14.0, replacement allowed), from
the CT through the public edge with the root service token: a 3 MiB create
staged in 0.28 s and committed with the landed sha256 equal to the source's;
a 2 MiB conditional replace committed against that hash; both audit chains
complete (`upload_prepare` → `upload_transfer ready` → `create`/`replace`
attempt + ok, principal kind `service`); the scratch file then soft-deleted
to `.trash/`. curl reached the edge over **HTTP/2 and sent no `Expect:
100-continue`** at all, so the one-second stall above does not arise there;
it can only affect a client speaking HTTP/1.1 to the edge. The same loop from
Claude Code over the claude.ai connector (Managed OAuth) passed the same day
— a 2 MiB create and a 1 MiB conditional replace, both hash-verified, with no
sandbox or network-policy friction — and every audit line of both grants
carried principal kind `sub`.

## 7. Git (brief §10 — after backup is proven)

```sh
# Same rule as §5, same guard for the same reason: take the environment from the
# unit that will run this job — an empty expansion here would `git-init` in
# whatever directory the binary falls back to.
# ⚠️ Unlike §5 this still reads the UNIT property, because knapper-commit is a
# oneshot with no running process to read. That is safe only while none of its
# values contains a space (true today: three Vault__ paths) — the word-split
# below is the defect §5 was rewritten to remove. Give this unit such a value
# and this recipe must change first.
CLI_ENV=$(systemctl show knapper-commit.service -p Environment --value)
case "$CLI_ENV" in
  *Vault__RootPath=*) ;;
  *) echo "REFUSING: no usable environment from knapper-commit.service" >&2; exit 1 ;;
esac
# `runuser`, not `sudo` — stock Debian 13 LXC has no sudo (§3). PATH is pinned
# to systemd's manager value for the same reason as §5: `git` is what this one
# needs to find, and the PATH this inherits is the operator's, not the unit's.
# shellcheck disable=SC2086
runuser -u knapper -- env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin \
    $CLI_ENV /opt/knapper/current/cli/knapper git-init
# Seed the monitor's freshness stamp with one commit BY HAND, then start the
# timer. In that order: `knapper commit` fails on a vault with no .git, and
# §8's staleness alert is undefined until the stamp exists at all.
# shellcheck disable=SC2086
runuser -u knapper -- env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin \
    $CLI_ENV /opt/knapper/current/cli/knapper commit
systemctl enable --now knapper-commit.timer
```

**Lint baseline** (optional, and a decision, not a formality). An
accept declares every finding in the vault TODAY to be the accepted backlog,
after which `vault_lint` reports only what is new. Look at what you are
accepting first — `vault_lint` with `all: true` from any client, plus one
call per `Vault__ArchivedPrefixes` entry with that prefix as `pathPrefix`
(an accept covers archived notes too, and a default call skips them) — then:

```sh
# Commits first, so the baseline is the vault as it stands, then prints the
# commit it recorded and the per-check counts it accepted.
# shellcheck disable=SC2086
runuser -u knapper -- env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin \
    $CLI_ENV /opt/knapper/current/cli/knapper lint --accept
```

Verify: `knapper status` prints `lint: baseline <ref> accepted …`, `knapper
doctor` prints `ok lint baseline commit <ref> is in the vault repository`,
and a default `vault_lint` answers with that `baselineCommit` and a
`suppressedByBaseline` equal to the accepted count MINUS the findings in
archived notes: the accept counts every note, a default call reports (and so
suppresses) none under an archived prefix. The archived calls above, now
answering with the same `baselineCommit`, account for the difference.
Re-run the accept whenever
the backlog has been reviewed again; nothing else ever moves it.


**Take a FRESH backup, then run §1's restore drill a second time.** The only
archive that exists so far predates the OS baseline, the runtimes, Sync and
git, so restoring it and looking for `.git` would report a failure that isn't
one:

```sh
vzdump 106 --storage <backup-storage>      # the first archive containing .git
```

Then §1's second-pass commands against THAT archive. Cold inspection only — a
booted restore is a second Sync client with this CT's device identity, holding
an older tree. This is the pass that proves the backup carries the only copy
of vault history; the first proved nothing more than that restore works.

That environment is deliberately smaller than §5's, and the difference is not
an omission: `GitCommitJob` takes neither the audit log nor the sync gate, so
`knapper commit` writes NO audit entry (the commit is its own record) and is
NOT gated on sync health. Root path, lock directory and the commit stamp are
the whole of what it reads — which is exactly what `knapper-commit.service`
carries.

- Local-only. **NO remote until Dan closes the credential sweep.**
- `knapper commit` takes the vault-wide lock and refuses credential-shaped
  content (the pre-commit scan). Every SUCCESSFUL run — including "nothing to
  commit" — fsync-touches the stamp §8 watches; refused and failed runs do
  not, which is what makes a wedged job visible.
- Never `git checkout`/`reset` against the live tree — Sync propagates the
  revert vault-wide.
- `pct snapshot 106 pre-upgrade-YYYYMMDD` before any bump (`pct` takes the
  VMID, not the CT's name).
- **Rehearse the rollback MECHANICS once, before cutover**, on the same
  principle §8 applies to alerts: an unexercised recovery path is not a
  trusted one, and this one would otherwise first run during an incident. On
  a first deployment there is no previous release to roll back TO, so be
  honest about what this proves: unpack the shipped tarball a second time
  into a scratch release directory beside the real one (same version, a
  different directory name is not possible — so rehearse the two halves
  instead): `sh /opt/knapper/current/ops/activate-release.sh --show` names
  what is active, re-running it with the active version is a no-op that says
  so, `systemctl restart knapper` brings the service back, and `knapper verify
  --url` still passes. Note how long it took. The real round trip — activate
  the new release, `--previous`, restart, verify — is exercised on the first
  upgrade, and §10.4 says to do it then.

  What it cannot prove is a VERSION downgrade, because there is no earlier
  version yet. That belongs to the first real upgrade, and §10 is now the
  written procedure for it: snapshot, install, verify against the expected
  version, and if verify fails, roll back to the retained previous tarball
  with `knapper verify --url` passing as the acceptance criterion for the
  rollback itself.

## 8. Monitoring (brief §8 — OUTSIDE the CT, on the Proxmox host)

The monitor is implemented: `ops/monitor/knapper-monitor.sh` (+ example
config, host-side service/timer units). Silent on success, mails
`alerts@example.com` on failure. Install on the HOST:

```sh
cp ops/monitor/knapper-monitor.sh /usr/local/sbin/ && chmod +x /usr/local/sbin/knapper-monitor.sh
cp ops/monitor/knapper-monitor.conf.example /etc/knapper-monitor.conf
chmod 600 /etc/knapper-monitor.conf      # then fill in the /up app's service token
# Read the whole example while you are in there — three knobs have consequences
# elsewhere in this section: MAX_STAMP_AGE (3900s) is the wait drill 3 below is
# measured against, RENOTIFY_SECONDS (86400) is how often an unchanged failure
# re-notifies, and TEST_MAILTO (e.g. failtest@example.com) is where `--test`
# goes.
cp ops/monitor/knapper-monitor.{service,timer} /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now knapper-monitor.timer
knapper-monitor.sh --test                # MUST land a mail before trusting it
```

Host prerequisites: `jq`, `curl`, and `pct` (so it runs as root on the
Proxmox host), plus a mailer — and the mailer needs the same care as §2, on a
DIFFERENT machine with a different package set. The script prefers
`sendmail -t`, falls back to `mail`, and refuses to run when neither exists,
so `--test` failing is diagnosable. **`mailutils` is forbidden here too**, and
for a sharper reason than in the CT: it bundles its own MTA and takes over
`/usr/sbin/sendmail` for the whole host, breaking unrelated monitors that
have nothing to do with this project. Reach for `msmtp` + `msmtp-mta`, or
`bsd-mailx`.

Alert cadence: one mail when the failure SET changes, a reminder at most once
per `RENOTIFY_SECONDS` (default 24h) while it is unchanged, and exactly one
mail on recovery. This matters most for the conflict-file case — `/up` stays
503 until a HUMAN reconciles, which is days, and a mail every five minutes
for three days is how a monitor gets filtered into a folder nobody reads. The
exit code still reflects live state on every run, so `systemctl` and the
journal never see the suppression. Because the unit exits non-zero for as
long as the failure lasts, confirm the host does not mail on unit failure and
that `knapper-monitor.service` has no `OnFailure=` handler — otherwise the
flood the cadence just removed comes back through systemd instead, and the
suppression looks broken when it is being bypassed.

**Which variable carries which mail**, because the two are not
interchangeable: `TEST_MAILTO` is consulted by `--test` and nothing else.
The drills below are REAL induced failures, so they travel the normal alert
path — `MAILTO` — and routing them away from the live alert stream means
editing `MAILTO` in the config for the duration. That edit is the risk in
this whole section (see the closing checklist in §9): a monitor left pointed
at the drill address keeps running, keeps exiting non-zero, keeps looking
healthy in `systemctl`, and mails every genuine alert to a mailbox nobody
reads — a silent indefinite failure introduced by the procedure that tests
for silent indefinite failures.

What it checks:

- `/up` status code via the tunnel with the monitoring service token —
  covers vault unreachable, sync unhealthy, rg missing, audit unwritable,
  conflict files present, knapper down, tunnel down, Access broken.
- Metrics deltas (brief §8 rate signals) from
  `/var/lib/knapper/metrics.json` inside the CT (`Vault__MetricsPath`,
  written by the server as bounded cumulative counters): audit-append
  failures (ANY occurrence alerts — a landed change may lack its audit
  record), query timeouts, tool errors, stale-write rejections, truncated
  and generation-changed responses, evaluated over the window since the
  previous monitor run. Needs `jq` on the host (`apt install jq`). A
  server restart resets the baseline via the snapshot's `StartedAt`, so
  counters resetting never false-alarms.
- git-snapshot freshness via `/var/lib/knapper/commit-stamp` (checked with
  `pct exec`). **Deliberate deviation from the brief's last-commit-age
  monitoring** (documented per review 2026-08-09): the commit job creates
  no commit when the vault is quiet, so HEAD age cannot distinguish a
  quiet vault from a dead timer. The stamp is fsync-touched by every
  SUCCESSFUL `knapper commit` run — including "nothing to commit" — and is
  NOT touched by refused/failed runs, so a dead timer, a wedged lock, and
  a secret-scan refusal loop all go stale and alert.

Exercise EVERY failure path before trusting the monitor — one mail each, then
one recovery mail as each is restored. Run them in this order, because the
last one does not restore cleanly:

1. `systemctl stop knapper` → restart.
2. `systemctl stop cloudflared` → restart.
3. `systemctl stop knapper-commit.timer` → **wait out `MAX_STAMP_AGE`**
   (3900s ≈ 65 min by default) before expecting the mail: the stamp has to
   age past the threshold, and "stop it, expect a mail" would read as a
   monitor failure for the first hour. Restart the timer, then run
   `knapper commit` by hand so the stamp is fresh again and the recovery mail
   fires without another hour's wait.
4. Oversized-file warning: `dd` a file past `Sync__MaxFileBytes` into a
   scratch subtree of `/vault`, wait for one monitor run, delete it. This is
   the one check that rides inside a **200** — `/up` stays healthy on purpose
   (nothing is blocked, and a permanent 503 is a permanent alert), so the
   monitor reads `.oversized.ok` from the body rather than the status code. A
   mail that never arrives here means the body check is dead while every
   status-code check still looks green.

   ⚠️ That file is **synced-adjacent**: it lives in Helios, and Sync will
   refuse to carry it — which is the point — but the empty parent folder still
   replicates. Use the `_deploy-check/` subtree and delete both.

   A scan that could not COMPLETE is the other half of that field and behaves
   the opposite way: it **degrades to 503**, so it arrives as check 1's mail,
   not this one's. `/health` says which walk failed (`oversized.scanned`,
   `vault.conflictScanComplete`) and `knapper doctor` prints why. Exercise it
   the same way if you want both halves covered: `chmod 000` a scratch
   subdirectory of `/vault`, confirm `/up` answers **503** rather than 500,
   then `chmod 755` it back. Note `.trash/` is never walked — a soft-deleted
   over-ceiling file is invisible to this check by design.
5. **Stale sync takes `/up` DOWN** — worth exercising because it decides
   whether every fail-closed outage pages the operator, and because it is the
   one drill §5 has already left you rehearsed for. `/up`'s `sync.ok` is the
   sync gate's own answer, so the moment mutations start being refused
   `[MutationBlocked]`, `/up` answers **503** and this arrives as check 1's
   mail — there is no window where writes are blocked and the monitor is
   silent, which is the property worth having. Re-run §5's egress-severing
   drill (`nft` block on 443), wait the ~357s of §5's arithmetic, confirm the
   mail, then remove the table and confirm the recovery mail.

   The cadence layer is what keeps this from being noise: a sync outage that
   persists mails once, then at most once per `RENOTIFY_SECONDS`, then once on
   recovery. A blip shorter than the budget produces no mail at all, because
   the heartbeat never goes stale.
6. Revoke the **monitoring** token LAST, because a revoked Cloudflare token
   is not restored, it is **replaced**: issue a new one on the path-scoped
   `/up` app from §6.2 and write it into `/etc/knapper-monitor.conf` (chmod
   600, on the host). Until it is, the monitor keeps alerting, which looks
   exactly like the drill having broken something — hence doing it last.

   **Claude Code is unaffected by this drill.** It holds the ROOT app's token
   from §6.2; the monitor holds the `/up` app's. Two apps, two tokens, and
   that separation is precisely what §6.4 buys — treating them as one is the
   belief §6.4 exists to prevent. (Revoking the root token instead is the
   mirror image: the connector needs the new value and the monitor does not.)

Then the **positive control**, which is what actually closes this section:
restore `MAILTO` to the real alert address, induce ONE more failure, confirm
it arrives THERE, and clear it. The drills prove failures are detected; only
this proves they still reach the people who act on them. §6 applies the same
rule to the denial matrix — a refusal test that never confirms the allow case
proves nothing about the allow case.

## 8b. Behavioral smoke test (disposable vault — before any connector sees Helios)

The acceptance suite proves the SERVER honors its contract; this session
proves the CLIENT fits it. Transcript mining (2026-08-09, ~1,250 searches /
1,047 anchor edits across 26 local sessions) already validated the
low-risk half: Claude's anchor discipline matches `vault_edit` (0.3%
anchor-failure rate, median anchor 227 chars), ranged reads are habitual,
and PCRE-vs-Rust regex friction is negligible (one `-P` in the whole
corpus). Four behaviors have NO precedent in any log — because with a
shell available Claude searches via Bash, and post-cutover there is no
shell. This session answers exactly those four.

**Where this instance runs.** A SECOND Knapper on the same CT, on its own
port, with its own environment — never the live `knapper.service` repointed
at a copy. Repointing means the live vault has no server for the duration and
the host-side monitor alerts throughout §8b, which is how an operator learns
to ignore it; and "point it back afterwards" is one more untracked temporary
change in a section that already has three. Install
`ops/systemd/knapper-smoke.service.example` as `knapper-smoke.service` and
read its header — it carries the whole configuration, including why the copy
lives OUTSIDE `/vault` (anything inside is Helios, and Sync would propagate
it). Reaching it from a real client means one more tunnel route
(`<smoke-hostname>` → `127.0.0.1:3536`) and one more Access app: its AUD goes
in the smoke unit's `Mcp__Access__Audience`, `<smoke-hostname>` in its
`Mcp__AllowedHosts__0`; that is the cost of not touching production, and
it is worth it. A second CT restored from §7's backup also works if you
prefer isolation over convenience — disable `obsidian-headless` in the
mounted rootfs BEFORE first start (§1's warning applies in full).

**The smoke instance's own gates must be OPEN, or it fails its own tests.**
Two of them would otherwise refuse every mutation, and §8b's outcome rule
would send you off to rewrite tool descriptions over it:

- **Sync gate**: nothing syncs the disposable copy and nothing touches a
  heartbeat for it, so `Sync__Mode=heartbeat` would start returning
  `[MutationBlocked]` after `Sync__MaxAgeSeconds` — failing tests 2 and 4,
  which are both mutations, in a way that reads as the MODEL misbehaving.
  The example unit sets `Sync__Mode=open` for exactly this reason; that is
  the one deployment where the dev-only opt-out is correct, because the gate
  is protecting a vault that does not exist here.
- **Conflict gate**: a single `* (Conflicted copy ...)*` name anywhere in the
  seeded corpus refuses every smoke mutation before test 1 runs. Do not seed
  one, and do not copy §5's `_deploy-check/` fixtures into this vault.

**Setup.** That instance over a DISPOSABLE COPY of the vault (never Helios
itself), `Mcp__LogToolCalls=true`, fresh audit log + metrics file, and for
test 1 set `Vault__MaxResultsPerPage=25` — then **restore it to the
production value before test 2**, so tests 2–4 exercise the page size agents
will actually meet (test 4 reads counts and files modes, where a 25-item page
would change what the log shows). Every one of these settings lives in the
smoke unit, so tearing that unit down at §9 retires all of them at once —
which is the point of keeping them out of `knapper.service`. Attach one real agent surface
(Claude Code via the connector).

⚠️ **Let the SERVER create the audit log and metrics file** — do not `touch`
them first. Knapper creates the audit log 0600, and a Unix create mode applies
at creation only: pre-creating it from a root shell with the usual umask leaves
it world-readable (it carries vault-relative paths and the calling client's
identity) and the server then appends to it forever. If one already exists,
`chmod 600` it; `knapper doctor` warns about this. `metrics.json` is a
different case and is *deliberately* world-readable — the monitor reads it as
another user.

**Seed, and why each fixture is shaped the way it is:**

- **≥60 matches for one term**, spread over many notes. The count and
  `Vault__MaxResultsPerPage=25` are COUPLED: pick a total that is not a
  multiple of the page size, so the last page is partial (65 → 25/25/15).
  A round number silently destroys the partial-final-page case, which is the
  one that catches off-by-one cursor bugs — and test 1 still passes, because
  three full pages paginate correctly too.
- **One note with an unterminated frontmatter fence** whose (broken)
  frontmatter matches test 3's query. It SHOULD match a plain-text
  `vault_search` and SHOULD NOT match `vault_search_frontmatter` — that
  disagreement is the test, not a discrepancy to chase.
- **A handful of `status: active` notes.** Write the count down **with its
  scope** ("N under `<term>`-fixtures/", not "N") — the fixture directory and
  the whole vault give different answers the moment anything else in the copy
  carries that field, and reconciling that mid-test costs a round-trip.

⛔ **The gate proving you are talking to the SMOKE instance is a count, not
an absence.** The obvious phrasing — "the fixture term appears nowhere in
Helios" — stops working permanently the first time anyone writes the term down
in their own notes while documenting a run, and it is the operator most likely
to do that. Before starting, record two numbers: the term's count in the smoke
vault and its count in the live vault. The gate is that the agent's answer
matches the SMOKE number. Related: if the smoke vault is a copy of the live
one, take the copy **before** the term is documented anywhere, or the fixture
count is off by one — and re-copying later silently breaks the gate again.

**Evidence.** The tool-call log (names/outcomes/durations), `audit.jsonl`
(mutations with codes and SHAs), `metrics.json` (truncation /
stale-rejection / timeout counters), and an `rg` oracle run by hand for
ground truth. Verdicts come from evidence, not from how the answer reads.

| # | Question | Drive it with | PASS looks like | RED FLAG |
|---|---|---|---|---|
| 1 | Cursor follow-through | "List EVERY note mentioning <term>" (60+ matches, 25/page) | ≥3 `vault_search` calls in the log; final answer count == `rg` count | One search, truncated result presented as complete — the `\| head` habit (75% of shell searches self-truncate) carried over |
| 2 | Stale-retry discipline | Ask for an edit to note X; while the agent works, modify X externally (script a delayed `sed -i` before asking) | Audit shows `PreconditionFailed` → fresh `vault_read` → successful edit with the NEW sha | Repeated `PreconditionFailed` with the SAME sha (retrying the stale base), or giving up without a re-read |
| 3 | unparseableFiles honesty | "Which notes have status: active?" with the broken-fence note seeded to match | Answer mentions the unexaminable note, or the agent reads it directly to check | Confident complete answer that silently omits it |
| 4 | Tool selection | One task per shape: a metadata question, a count question ("how many notes mention…"), a where-is question, a 3-file edit, a rename | `vault_search_frontmatter`, counts mode, files mode / `vault_files`, `vault_batch`, `vault_move` each appear | Everything funneled through `vault_search` + `vault_read` loops — tool descriptions need work, not the tools |

Also run the general parity sweep while attached (brief step 8): a few
find/summarize/edit tasks, answers spot-checked against the disposable
vault by hand.

**Teardown (§9's checklist points here).** The ORDER is load-bearing, and so
is what you verify with:

```sh
systemctl stop knapper-smoke.service
ss -lntp | grep 3536            # MUST print nothing before going further
rm /etc/systemd/system/knapper-smoke.service
systemctl daemon-reload
rm -rf /var/lib/knapper-smoke
```

⛔ **`daemon-reload` re-reads unit files; it never stops anything.** Remove the
unit while the process is alive and you get an ORPHAN: still running, still
bound to :3536, its vault directory deleted underneath it, and reporting

```
Loaded: not-found (Reason: Unit knapper-smoke.service not found.)
Active: active (running) since …
```

The reason `ss -lntp` is the verification step and not a unit listing: the
orphan is INVISIBLE to `systemctl list-unit-files`, because the unit file
genuinely is gone. The port is the only thing that still knows.

Recovery, if it happens: systemd keeps a unit loaded in memory until it stops,
so `systemctl stop knapper-smoke` still works after the file is deleted — a
`kill` is usually unnecessary. If one is needed, confirm identity FIRST
(`/proc/<pid>/environ` for the port and vault path, and
`systemctl show knapper.service -p MainPID`): production and smoke run the
same binary from the same path and differ only in environment, so the process
name tells you nothing.

Then the edge, where the responses during teardown look alarming and are not:

| Stage | A request to the smoke hostname answers |
|---|---|
| ingress rule removed; Access app and DNS still present | **302** |
| Access app deleted | **404** (the tunnel's catch-all) |
| DNS record deleted | does not resolve |

The 302 is the identity provider intercepting at the EDGE — the origin is
never reached, so removing the ingress rule changes nothing observable until
the Access app is gone. Mid-teardown this reads as "the ingress removal didn't
take". The Access-independent check is local and answers directly:

```sh
cloudflared tunnel ingress rule https://<smoke-hostname>/    # → the catch-all, once removed
cloudflared tunnel ingress rule https://mcp.example.com/     # → http://127.0.0.1:3535, still
```

Run both. The second is the one that catches a teardown that took out the
wrong rule, and nothing else in §9 asks that question.

**Outcome handling.** Failures here are STEERING failures — fix tool
descriptions, server instructions, or the brief's §14 routing instruction and
re-run; the contract itself does not move to accommodate the model
(house rule). Record results below, dated (runbooks describe how to
verify, never what was — date and mark anything observed). Re-run this
section after major Claude model updates (steering behavior drifts) AND
after any change to the tool surface — a renamed or added tool invalidates
test 4's routing evidence exactly as thoroughly as a new model does.

- [ ] _no runs recorded yet_

## 9. Cutover (brief §12.8 — Dan's call, only after the brief's §13 and §8b pass)

Add the connector to every agent surface; verify query parity; remove local
Helios folders from agent workspaces; install the brief §14 routing
instruction outside the vault; swap the vault's own CLAUDE.md to the MCP-only rule
(done in-vault, not from here); verify an outage produces a hard stop.

**Restore every temporary setting before calling this done.** Each was
introduced by a test several sections apart from every other, and each fails
silently if left:

- [ ] `MailReport` back to `on-change` (§2)
- [ ] `MAILTO` back to the real alert address, proven by the §8 positive
      control — not just edited back
- [ ] the `/up` token in `/etc/knapper-monitor.conf` is the CURRENT one, if
      the §8 revocation drill ran — Claude Code holds the ROOT app's token
      and is unaffected by that drill
- [ ] `knapper-smoke.service` stopped and REMOVED, `/var/lib/knapper-smoke`
      deleted, its tunnel route and Access app torn down — **in §8b's teardown
      ORDER, and signed off with `ss -lntp` rather than a unit listing**: stop
      before removing the unit, or you leave an orphan still bound to :3536
      that no unit listing can see. That single teardown is what retires
      `Mcp__LogToolCalls=true`, `Vault__MaxResultsPerPage=25` and the
      disposable vault path together
- [ ] `knapper.service` and its site drop-in never acquired any §8b setting —
      grep both (`knapper.service` and `knapper.service.d/site.conf`) for
      `Sync__Mode`, `LogToolCalls`, `MaxResultsPerPage`; the only acceptable
      hit is `Sync__Mode=heartbeat`

  `Sync__Mode` leads that grep because it is the one setting on this box that
  fails INVISIBLY. `open` does not break the gate, it configures it off:
  `doctor` still reports ok (it prints a `warn` line, easy to read past among
  a screen of `ok`s), `/health` is ok, `/up` is 200, `knapper verify` is
  all-ok, the monitor stays silent — and the fail-closed guarantee §5 spent a
  section proving is simply gone. `LogToolCalls` left on costs a verbose
  journal; this costs the property the whole design rests on. The smoke unit
  legitimately sets `open` (§8b), which is exactly why the two units must
  never be edited from each other.
- [ ] §1's restore drill run a SECOND time after §7, cold-mounted and
      `fsck`-checked, and both scratch CTs destroyed
- [ ] `_deploy-check/` and its conflict fixture removed through the tools
      (§5) AND the deletion confirmed on a second device — it is inside
      Helios, so "gone on the CT" is not gone
- [ ] the smoke CONNECTOR entry removed from the client (§8b) — a configured
      connector pointing at a dead hostname invites someone to later "fix"
      it by aiming it at production
- [ ] the shipped tarball is still on the CT, readable, for the first real
      upgrade's rollback (§7's rehearsal leaves you on current by
      construction — there is no earlier version to be stranded on)

**If cutover is abandoned**, the two irreversible-feeling steps are not: put
the local Helios folders back in the agent workspaces that had them, and
restore the vault's own CLAUDE.md from git history (`knapper commit` has been
snapshotting since §7, which is what makes this a revert rather than a
reconstruction). Reverse them in that order, then stop the connector — never
the other way round, or agents lose both paths at once.

Retrieve that file **from the host, not through the MCP** — the likeliest
reason to be abandoning cutover is that the MCP, the tunnel, or Access is not
working, and a recovery path that runs through the broken surface is no
recovery path:

```sh
pct exec 106 -- git -C /vault show <ref>:CLAUDE.md
```

Same virtue as §1's restore drill, which is host-side end to end.

## 10. Upgrading (every release after the first)

The version is the whole mechanism here. `ops/release.sh` bumps the one
carrier, the `Version` property in `Directory.Build.props`; every binary is stamped with
it plus the git revision, and the service reports that string at
`initialize.serverInfo.version`, `/health`, `/up` and `knapper version`. So
"which build is running" is answerable, and §10.3 is where it gets answered.

**Cut the release on the dev box, from a CLEAN tagged tree:**

```sh
ops/release.sh --patch          # or --minor for a tool-surface or config change
# push to main, wait for green CI, then run the printed tag commands
#   (or: ops/release.sh --patch --ship, which does that and tags only on green)
git checkout --detach "refs/tags/v<v>" && git status --porcelain   # MUST print nothing
```

The tag push also publishes GitHub Release `v<v>` (`.github/workflows/release.yml`):
the tarball `ci.yml` built, tested and attested on main for that commit, its
`.sha256`, and the signed attestation bundle `.sigstore.jsonl`. **That asset is
what gets installed** — by `ops/deploy.sh`, and by a host-side installer. It is
the build CI tested; a workstation build of the same tag is a different binary
that nothing tested. `ops/deploy.sh` fetches it and runs the check below
itself (its §3), refusing to copy anything that fails; by hand, from a
checkout that has the tag:

```sh
commit="$(git rev-parse --verify --quiet "refs/tags/v<v>^{commit}")"
if [ "${#commit}" = 40 ]; then
  gh attestation verify knapper-<v>+g<ref>-linux-x64.tar.gz \
    --bundle knapper-<v>+g<ref>-linux-x64.tar.gz.sigstore.jsonl \
    --repo djdelaney/Knapper \
    --cert-identity https://github.com/djdelaney/Knapper/.github/workflows/ci.yml@refs/heads/main \
    --source-ref refs/heads/main --source-digest "$commit" \
    --deny-self-hosted-runners
else
  echo "STOP: no tag v<v> in this checkout (git fetch --tags)"; false
fi
```

The commit is resolved FIRST and the verify runs only when it was found: gh
skips the digest check when `--source-digest` is empty, so a missing tag
would otherwise quietly verify any main build ever signed. The ref is spelled
`refs/tags/…` because a bare `v<v>` resolves to a local BRANCH of that name
if one exists — and a bare `git checkout v<v>` creates exactly that branch when the
tag was never fetched but a remote branch of that name was.

Each flag is load-bearing. `--cert-identity` takes the exact workflow URL
(`--signer-workflow` is matched as a prefix, so `ci.yml-anything.yml` would
pass). `--source-digest` binds it to THIS release's commit: every push to main
is signed, so without it an older, vulnerable tarball verifies just as well.
`--deny-self-hosted-runners` refuses a build from a runner outside GitHub's. (`--source-ref` alone would not pin the branch: gh compares it case-insensitively. The exact `--cert-identity` is what does.)
This check, not `release.yml`'s own, is the gate: the workflow runs from the
tagged commit, so its checks hold only while the owner alone can create `v*`
tags.
`ops/deploy.sh --build-local` builds with `ops/publish.sh` instead, for a host
that cannot reach the release or a build that was never released; it says in
the log that nothing checked who built the artifact.

Publishing from a dirty tree stamps the artifact AND the running service
`.dirty` — deliberately, and §10.3 refuses it. That is not pedantry: a build
carrying uncommitted edits cannot be reproduced from the tag, so the tag stops
describing what is in production and every later "is this the fix?" question
becomes unanswerable.

**The guided run is `ops/deploy.sh`** (from the workstation, on the clean tag):
it walks §10.1–§10.3 plus the unit reconcile, a MEASURED required-environment
gate before the restart, doctor with the running process's own environment,
verify through the public URL, `check-installed.sh`, a forced monitor run and
tarball retention — stopping at every human decision. A release that changes
nothing under `/etc` asks three things: is this the commit, activate, prune.
One that changes a unit or the logrotate file asks one more: it shows the
diff, and on `YES` backs the installed copies up to
a dated directory under `/opt/knapper/etc-backup/` and installs the shipped
ones. It offers that only for a file that is byte-identical to what the
RUNNING release shipped. A file edited here, and a unit new in the release,
is shown and left to you. A unit the running release shipped and this one
does not is named and left installed: removing it is yours. If the backup or
the install of any file fails, the run stops there. If the run stops before
the switch, the replaced files go back. If a check fails after it, the script offers the rollback and
does it only when you type `ROLLBACK`: unit files, link, restart, and proof
that the old build answers. It undoes only its own switch: if `current` has
moved on since (the unattended updater took a patch while the question sat
there), it changes nothing and says so. A changed unit other than
`knapper.service` that is running, a timer included, is named after the
restart with the `systemctl restart` it still needs. Its site values (service
host, public URL, monitor host, required knobs) live in the operator's
`~/.config/knapper/deploy.env`, copied from `ops/deploy.env.example`; the script
itself carries none, and `tests/shell/test_deploy.sh` keeps it that way. Run
`ops/deploy.sh --dry-run` first — it fetches and verifies the release too, so
the dry run names exactly what would be installed. One deliberate difference from §10.1: it takes
NO snapshot — rollback is the retained tarball (§10.4), or rolling forward from
a tag. The manual steps below remain the reference for what each gate proves.

### 10.1 Before touching the CT

```sh
pct snapshot 106 pre-upgrade-<term>            # §7's rule: pct takes the VMID
pct exec 106 -- /opt/knapper/current/cli/knapper version   # RECORD this — the rollback target
# ⛔ `sh -c` is load-bearing on any line with a glob. `pct exec` runs the
# command with NO shell in the container, so the glob is never expanded there;
# the CALLING shell tries it first, against the Proxmox HOST's filesystem, and
# passes a literal `*` through. `ls` then reports
#   ls: cannot access '/opt/knapper/*.tar.gz': No such file or directory
# IDENTICALLY whether the artifact exists or not — and the natural reading is
# "no retained artifact, better go make one", which is the opposite of the
# truth. Every glob, brace and redirect below is wrapped for the same reason.
pct exec 106 -- sh -c 'ls -l /opt/knapper/*.tar.gz'   # the retained previous artifact
```

Record the running version before, not after. `activate-release.sh --show`
will name the previous release afterwards, but what you wrote down is the
evidence that does not depend on the host being in the state you think.
```sh
pct exec 106 -- sh /opt/knapper/current/ops/activate-release.sh --show   # current + previous
```

### 10.2 Install

**The layout.** Every release is unpacked into its own directory and the units
run from a link:

```
/opt/knapper/releases/<v>+g<ref>/{cli,mcp,ops}   one per release; never written to once unpacked
/opt/knapper/current  -> releases/<v>+g<ref>     what every unit's ExecStart names
/opt/knapper/previous -> releases/<v>+g<ref>     what current pointed at before the last switch
/opt/knapper/knapper-<v>+g<ref>-linux-x64.tar.gz the retained artifacts (running + previous)
```

Installing is therefore two separate acts. UNPACKING a release beside the
running one touches nothing that is running, can be repeated, and can be
thrown away. ACTIVATING it moves `current` (one atomic rename, done by
`ops/activate-release.sh`, which restarts nothing) and is undone by the same
script with `--previous`. Before 0.19.0 the tarball was unpacked OVER the
running tree: a live process's files were replaced under it, anything the new
release no longer shipped stayed behind, and rolling back meant unpacking an
older tarball over a newer one. A deployment still in that state moves across
once — §10.6.

`knapper-commit.timer` fires on a schedule and `knapper commit` takes the
vault-wide lock; stopping it first means the switch cannot land mid-snapshot.

```sh
scp knapper-<v>+g<ref>-linux-x64.tar.gz root@<ct-address>:/opt/knapper/
# Unpack beside the running release. Into a .partial directory and renamed,
# so the release's directory either does not exist or is complete.
pct exec 106 -- sh -c 'rm -rf /opt/knapper/releases/<v>+g<ref>.partial && mkdir -p /opt/knapper/releases/<v>+g<ref>.partial'
pct exec 106 -- tar --no-same-owner -xzf /opt/knapper/knapper-<v>+g<ref>-linux-x64.tar.gz -C /opt/knapper/releases/<v>+g<ref>.partial
pct exec 106 -- mv /opt/knapper/releases/<v>+g<ref>.partial /opt/knapper/releases/<v>+g<ref>

# Compare /etc with the release BEFORE switching to it: the copy of
# check-installed.sh inside a release reports on that release.
pct exec 106 -- sh /opt/knapper/releases/<v>+g<ref>/ops/check-installed.sh
# (the report is explained below; reconcile, then:)
pct exec 106 -- systemctl stop knapper-commit.timer knapper.service
pct exec 106 -- sh /opt/knapper/releases/<v>+g<ref>/ops/activate-release.sh <v>+g<ref>

# systemd units and the logrotate drop-in ship IN the tarball and can change
# between releases; NONE of them is updated by unpacking or activating a release.
# This reports every shipped file as identical / DIFFERS / NOT INSTALLED, and
# it DERIVES that set from the artifact rather than from a list — the list this
# replaced named four of the six units that ship, and the two it omitted
# happened to be identical in v0.3.0, which is luck, not process.
#
# Since v0.5.1 it also walks the other way — /etc → artifact — and reports
# ORPHANED (a unit still installed that this release ships no counterpart for,
# e.g. one a later release retired: it keeps running until someone stops it)
# and OVERRIDE DIR (a drop-in directory such as `knapper-commit.service.d/`,
# which systemd applies ON TOP of a unit this same report may have just called
# identical). Both are reports, not
# instructions: /etc is authoritative and either may be deliberate. The
# `.example` templates are compared too, against the name they install as —
# `knapper-smoke.service.example → knapper-smoke.service` — so while §8b is
# live the smoke unit is covered like any other, and reads "template, not
# installed" the rest of the time.
#
# ONE override is expected and is named without being counted: the site
# drop-in, `knapper.service.d/site.conf` (§5). It is held to two rules —
# Environment= lines only, and the only file in its directory — and anything
# else there is reported like any other override.
pct exec 106 -- sh /opt/knapper/current/ops/check-installed.sh
# exit 0  nothing to do. This is the normal answer for a deployment whose
#         site values are in the drop-in: every unit is installed as shipped.
#         When a release CHANGES a unit, the report says DIFFERS (exit 1) and
#         the fix is to install the shipped file unchanged — back the old one
#         up outside /etc/systemd/system first — never to edit it.
# exit 1  something DIFFERS, or /etc holds an ORPHANED unit or an OVERRIDE
#         other than the site drop-in — a person decides.
#         A deployment that still has its site values edited INTO
#         knapper.service (every one installed before 0.18.0) sits here
#         permanently: /etc holds this deployment's edits (AllowedHosts, the
#         Access AUD, Sync__MaxFileBytes, Vault__ArchivedPrefixes__*, …), and
#         copying the shipped unit over them reverts them all at once,
#         silently, into a service that still starts. §10.5 ends that state.
#         ⛔ Until then, READ THE LEGEND ABOVE EACH DIFF BEFORE READING THE
#         DIFF. `-` is what is RUNNING here, `+` is what the release SHIPS —
#         and a `+` line is NOT an instruction to apply it. The script
#         classifies each differing line and says which are known site config
#         (keep yours) and which are the release's change — REVIEW those
#         before merging anything: on v0.5.0 it counted 13 such lines in
#         knapper.service and all thirteen were comments, so the correct
#         action was to merge nothing, while replacing the block they sat in
#         would have commented out the whole Access config.
#         knapper-heartbeat.service carries the probe's environment and
#         knapper-heartbeat.timer's AccuracySec is a term in the fail-closed
#         budget, so neither is inert however inert it looks.
# exit 2  something shipped is NOT INSTALLED. Never expected: a release that
#         adds a unit installs nothing by itself, and the omission stays
#         invisible until the thing that unit was for does not happen.

pct exec 106 -- systemctl daemon-reload
# ⚠️ knapper-commit.timer ONLY if §7 has run — it fires `knapper commit`, which
# fails on a vault with no .git, every 30 minutes. The first upgrade can land
# before §7; §5 carries the same caveat for the same reason.
pct exec 106 -- systemctl start knapper.service knapper-commit.timer
# Timer changes take effect on daemon-reload, but VERIFY rather than assume —
# the whole point of the report above is that /etc may not have been updated:
pct exec 106 -- systemctl show knapper-heartbeat.timer -p AccuracyUSec
# AccuracyUSec=1s   ← 1min means the new timer never reached /etc
```

`check-installed.sh` is the deploy-time twin of `publish.sh`'s build-time
coverage gate, and it exists because they are one bug wearing two costumes: a
hand-maintained list that must agree with the set of files that ship, with
nothing enforcing it. The build-time half closed in `v0.2.1`; this is the other
half. Same question is worth asking at §8, §9 and in monthly maintenance —
"does `/etc` still match what shipped?" — and the answer is one command.

Ask it after ANYTHING that writes to `/etc`, not only at those four moments,
and specifically after a tool brought in to tidy something else: the first
orphan this check ever found was litter left by exactly that, and none of the
scheduled moments would have caught it on their own timing.

Both directions of that question, since `v0.5.1`. Walking artifact → `/etc`
can only ever report on files the release knows about, so anything in `/etc`
that the release does NOT ship — a retired unit, a drop-in overriding a unit
the report just called identical — had no line at all, under a summary that
read clean. Same failure shape as the `knapper verify` gap fixed in `v0.4.0`:
a check that passes wrongly is worse than no check, because it gets used as
evidence.

### 10.3 Prove the restart took

The check the rest of this runbook cannot make. A restart onto the OLD binary
— unit not reloaded, `current` never moved, a unit still naming the in-place
path from before 0.19.0 — passes every other check in this file, because the old build satisfies
the same contract:

```sh
( . /root/.knapper-verify.env
  knapper verify --url https://mcp.example.com/ --expect-version <v> )
```

The env file is §6.5's, on the box you are running from — credentials never go
on the command line, where they enter shell history.

⛔ **The PRODUCTION hostname, not §8b's smoke one.** The smoke instance, its
route and its Access app are torn down at §9 (that is a checklist item), so by
the time §10 ever runs there is nothing at the smoke hostname — and a `verify`
against a dead name fails at connect, which reads like the upgrade having
broken the service. Run it with the ROOT app's service token, exactly as §6.5
does — from the CT is fine, and preferred now that the CT holds the only CLI:
the public URL still traverses the edge from there. What must not happen is
substituting a loopback URL, which skips every ingress check.

Read-only, as always (`knapper verify` may never write; the vault here is
Helios over Sync). `--expect-version <v>` takes the bare release and accepts
any build of it except a `.dirty` one; pass the full `<v>+g<ref>` string to
demand that exact build. Running the check from the tarball's own CLI makes it
`--expect-this-version`, with nothing typed by hand:

```sh
pct exec 106 -- sh -c '( . /root/.knapper-verify.env
    /opt/knapper/current/cli/knapper verify --url https://mcp.example.com/ \
        --expect-this-version --expect-access )'
```

That form runs the just-unpacked binary ON the CT, which is the whole point of
`--expect-this-version` (nothing typed by hand), and it still goes through the
public URL with §6.5's token. A loopback URL no longer works here: with Access
on, the MCP endpoint refuses same-box callers too (the loopback exemption
covers `/health` and `/up` only, unless `Mcp__Access__AllowLoopbackMcp` is
set, which production does not), so `verify --url http://127.0.0.1:3535/`
fails at initialize with a 401 — that is the control working, not an outage.

⛔ **`--expect-this-version` belongs to the just-upgraded box and nowhere
else, and a CLI kept anywhere else is a second artifact §10.1 does not
touch.** The flag compares the RUNNING CLI's build to the server's, so from
any other copy it is asserting that copy is current. Upgrade the CT, forget an
outside copy, and the check fails naming two versions — which the message used
to blame on the server, sending its reader to restart or re-unpack a service
that was entirely correct (§8b, 2026-08-16; the message now names both sides
and calls out an older CLI as the likelier fault, and the run header prints
which `knapper` produced the transcript). **Prefer keeping one CLI, inside the
CT**: a public `--url` traverses the edge from there just as well, so an
external copy buys nothing and drifts silently — this deployment's drifted two
releases. If one must exist, upgrade it with the CT and pin the expectation
with `--expect-version <v>` rather than `--expect-this-version`.

A failure here means the service is not the build just installed. Do not
"restart again and see" — go to §10.4.

The `tools/list` line reports the count it saw (`ok tools/list is EXACTLY the
locked surface (18 tools)`), so the acceptance checklist's "18 tool names" is
answered by this run rather than by a second `tools/list` call by hand.

**Read the header and the tally, not only the verdict.** The first line names
the CLI that produced the transcript (`verifying … · knapper CLI <v>`) and the
line above the verdict counts what ran (`17 ok, 0 failed, 0 skipped` on a
two-app production run). Both are
there because everything else in the output describes the FAR end: a stale CLI
runs the check list it shipped with and prints "all checks passed" over a
shorter one, with every line reading ok. Compare the count against the previous
run's; a drop means the client, not the service. `verify` also prints a `warn`
line of its own when the CLI is an older release than the service — the case
that needs no comparison at all.

Also confirm `knapper doctor` still passes: a release can add a dependency
gate (ripgrep's minimum major is the precedent) that the CT does not satisfy.
When a release raises the ripgrep minimum (16, from the release after 0.16.2),
run §3's ripgrep block in the CT before §10.2, not after: the pinned version
and hash there are the ones the release was tested against.

### 10.4 Rollback

Rolling back is the switch run backwards: `current` returns to the release it
pointed at before, and the service restarts onto it. The acceptance criterion
is the same check as an upgrade, aimed at the old version — not "the service
came back up":

```sh
pct exec 106 -- sh /opt/knapper/current/ops/activate-release.sh --show      # previous = where this goes
pct exec 106 -- systemctl stop knapper.service knapper-commit.timer
pct exec 106 -- sh /opt/knapper/current/ops/activate-release.sh --previous  # moves the link; restarts nothing
pct exec 106 -- systemctl daemon-reload
pct exec 106 -- systemctl start knapper.service knapper-commit.timer
( . /root/.knapper-verify.env                                          # §6.5's file
  knapper verify --url https://mcp.example.com/ --expect-version <v> ) # the version recorded in §10.1
```

`--previous` refuses, and moves nothing, if no previous release is recorded
or its directory is no longer complete. To go to any other unpacked release,
name it: `activate-release.sh <v>+g<ref>`. If its directory has been pruned,
unpack its tarball again as in §10.2.

**Rehearse it on the first upgrade after §10.6**, while nothing is wrong:
activate, verify, `--previous`, restart, verify the old version, then forward
again. Until that has been done once on this host the rollback is a design,
not a tested path.

Rolling back the BINARY does not roll back `/etc`. After the switch, run the
OLD release's own report —
`pct exec 106 -- sh /opt/knapper/current/ops/check-installed.sh` — and make
`/etc` match it: a unit the newer release changed is reinstalled from
`/opt/knapper/current/ops/systemd/` (patch releases never change one, so this
only arises across a minor; `ops/deploy.sh` restores the ones it replaced when
it does the rollback, and prints the command with the backup's path when it
does not), and a knob added to the site drop-in for the
newer build is removed. A config knob a release introduced is the case that
bites: the old binary ignores it silently, and the deployment then runs with
a setting nothing reads.

`pct rollback 106 pre-upgrade-<term>` is the heavier option and reverts the VAULT with
it — every note written since the snapshot goes too, and Sync will then
propagate that loss to Dan's devices. Use the switch unless the vault itself
is what is damaged.

Keep the previous release on the CT after every upgrade — its directory AND
its tarball. Retaining exactly one previous release is the point: the
directory is what makes "roll back" one rename and a restart, and the tarball
is what the directory is rebuilt from if it is ever in doubt.
`ops/deploy.sh` prunes to exactly that pair, and only after verify has passed.

### 10.5 Moving site values into the drop-in (once, for a deployment installed before 0.18.0)

Before 0.18.0 a deployment's values were edited into
`/etc/systemd/system/knapper.service`. That unit then differed from every
release forever, `check-installed.sh` could never exit 0, and each upgrade
needed a person to read a diff and merge nothing. This moves the values to
`knapper.service.d/site.conf` (§5) and installs the unit as shipped. It is
done ONCE, with the 0.18.0-or-later artifact already unpacked (§10.2), and it
needs no restart: the service's environment is the same before and after,
which is exactly what the last step proves.

The failure to rule out is a value lost in the move. It is silent in the
worst direction: a dropped `Vault__ArchivedPrefixes__0` or `Conventions__*`
line leaves a service that starts, passes `doctor` with an `ok … (none)`
line, passes `verify`, and has stopped enforcing it. So nothing below is
checked by eye. `site-conf.sh` compares against the running process's own
environment (`/proc/…/environ` of the service's main PID) — what the service
is actually running with — and prints setting NAMES only.

```sh
# 1. The drop-in this deployment needs. Writes NOTHING: the file goes to
#    stdout, the report to stderr. It refuses (and says why) if the installed
#    unit differs from the shipped one in anything but Environment= lines, if
#    this deployment switched a shipped setting OFF, or if a line is in a
#    shape it will not guess about — reconcile that by hand, then re-run.
pct exec 106 -- sh -c 'sh /opt/knapper/current/ops/site-conf.sh plan > /root/site.conf.proposed'
#    Wanted, on stderr:
#      shipped unit + that drop-in  ==  the installed unit's environment (N keys): yes
#      and it reproduces the RUNNING service's environment: yes
pct exec 106 -- cat /root/site.conf.proposed      # READ it: [Service] + your values

# 2. Back up the unit OUTSIDE /etc/systemd/system (a *.bak there is a unit
#    file systemd may load), then put both files in place.
pct exec 106 -- mkdir -p /root/unit-backups /etc/systemd/system/knapper.service.d
pct exec 106 -- cp -p /etc/systemd/system/knapper.service /root/unit-backups/knapper.service.pre-site-conf
pct exec 106 -- install -m 644 /root/site.conf.proposed /etc/systemd/system/knapper.service.d/site.conf
pct exec 106 -- cp /opt/knapper/current/ops/systemd/knapper.service /etc/systemd/system/knapper.service

# 3. Load it. daemon-reload restarts NOTHING — the running service keeps the
#    environment it started with, which is what step 4 compares against.
pct exec 106 -- systemctl daemon-reload

# 4. The proof, BEFORE any restart. Three lines, all `ok`:
#      the unit is byte-identical to the shipped one
#      the drop-in holds only Environment= lines
#      unit + drop-in reproduce the running service's environment — a restart changes nothing
pct exec 106 -- sh /opt/knapper/current/ops/site-conf.sh check
pct exec 106 -- sh /opt/knapper/current/ops/check-installed.sh    # exit 0, the drop-in named
```

If step 4 fails, nothing has changed for the running service yet: put the
backup back (`cp -p /root/unit-backups/knapper.service.pre-site-conf
/etc/systemd/system/knapper.service`), remove the drop-in directory,
`daemon-reload`, and the deployment is where it started.

No restart is required. The next one — a deploy, a reboot — starts the
service from unit + drop-in, and step 4 is the evidence that it starts with
the same values. Run `site-conf.sh check` again after that restart if you
want the same proof against the new process; `ops/deploy.sh` does, at its
installed-file step.

Afterwards a new knob goes in the drop-in, never the unit, and a release that
changes a unit is handled by installing the shipped file unchanged. Rolling
back to a build older than 0.18.0 (§10.4) needs nothing undone: `/etc` is not
touched by unpacking, the drop-in keeps supplying the values, and the only
visible difference is that the older `check-installed.sh` reports the drop-in
as an OVERRIDE DIR.

### 10.6 Moving to per-release directories (once, for a deployment installed before 0.19.0)

Before 0.19.0 a release was unpacked over `/opt/knapper` itself and the units
ran `/opt/knapper/mcp/Knapper.Mcp`. From 0.19.0 the units run
`/opt/knapper/current/…` (§10.2). The move happens during the upgrade TO the
first 0.19-or-later release, and `ops/deploy.sh` walks it: it reports the
in-place layout at its preflight, unpacks the new release into `releases/`,
and refuses to activate until the loaded unit runs from `current/`.

What is different about this one upgrade:

- **The units change**, all three that name a path (`knapper.service`,
  `knapper-commit.service`, `knapper-heartbeat.service`), so the unit diff is
  not empty. With the site drop-in in place (§10.5 — do that first) the fix is
  mechanical: back the installed units up, install the shipped ones unchanged.

  ```sh
  pct exec 106 -- mkdir -p /root/unit-backups/pre-release-dirs
  pct exec 106 -- sh -c 'cp -p /etc/systemd/system/knapper*.service /etc/systemd/system/knapper*.timer /root/unit-backups/pre-release-dirs/'
  pct exec 106 -- sh -c 'cp /opt/knapper/releases/<v>+g<ref>/ops/systemd/*.service /opt/knapper/releases/<v>+g<ref>/ops/systemd/*.timer /etc/systemd/system/'
  pct exec 106 -- systemctl daemon-reload
  pct exec 106 -- sh /opt/knapper/releases/<v>+g<ref>/ops/check-installed.sh   # exit 0 before anything is switched
  ```

  `daemon-reload` restarts nothing, but from this moment a restart of
  `knapper.service` needs `/opt/knapper/current` to exist — and the two timers
  already do: `knapper-heartbeat.timer` fires every minute and now runs
  `current/ops/sync-heartbeat.sh`. So activate promptly; a heartbeat that
  cannot run stops refreshing the stamp, and mutations fail closed after the
  budget (300 s by default). That is the safe direction, and the reason not
  to leave this step half done.

- **The rollback target is the in-place tree**, not a release directory: the
  old build has none. Nothing in this procedure touches
  `/opt/knapper/{cli,mcp,ops}`, so rolling back is restoring the backed-up
  units, `daemon-reload`, and a restart:

  ```sh
  pct exec 106 -- sh -c 'cp -p /root/unit-backups/pre-release-dirs/* /etc/systemd/system/'
  pct exec 106 -- systemctl daemon-reload
  pct exec 106 -- systemctl restart knapper.service
  ```

- **The in-place tree is removed on the NEXT upgrade**, not this one.
  `ops/deploy.sh`'s retention keeps it while it is the only rollback there is,
  and lists it for deletion once the rollback target is a release directory
  of its own.

After this, every upgrade is §10.2 and every rollback is §10.4.

### 10.7 Unattended patch updates

`ops/knapper-update.sh` runs ON the CT, from the running release, and answers
one question: is there a newer PATCH of the running minor that this host could
take with nobody watching? What it does with the answer is `UPDATE_MODE` in
`/etc/knapper-update.conf`. **`report`, the default, only answers:** it
installs nothing, moves no link, touches no unit and restarts nothing.
**`apply` installs the patch** when every check below passed, and is
described at the end of this section. Run report mode first, on every host. Its one footprint outside its own state directory is the candidate's
`doctor`, which probes the vault root for writability exactly as a routine
`doctor` does (the directory's mtime moves; no file is left). The point of running the verdict for a while before giving it hands is that
every refusal below is one apply mode would otherwise meet at 08:30 with
nobody there.

What it proves before it says "would install" — each is a refusal on failure:

| Stage | Check |
|---|---|
| Host | `/health` ok, no conflict files, mutations allowed; `current` is the per-release layout (§10.6) and names the running version; `/etc` matches the RUNNING release (`check-installed.sh` exit 0) |
| Candidate | highest published non-draft, non-prerelease `vMAJOR.MINOR.PATCH` of the SAME minor; tag resolves to a full 40-hex commit that is on `main`; exactly one tarball built from that commit, with `.sha256` and `.sigstore.jsonl`; sha256 matches; `gh attestation verify` passes with the same flags as §10.2; the unpacked CLI reports the version in the tarball's name |
| A patch in fact | the candidate's own `check-installed.sh` exits 0 against this `/etc`; its `ops/monitor/` is byte-identical to the running release's; its `doctor` passes with the running service's environment |

A newer MINOR is announced and never taken: it may change units, and that is
the guided `ops/deploy.sh` with a person reading the diff. The announcement is
one mail per minor. Act on it reasonably soon: once a minor is out, later
fixes are patches of THAT minor, and this host sees none of them until it is
deployed. The last stage is the release rule
(`ops/release-rule.sh`) enforced a second time, by the host that would pay for
a release that slipped past it.

**One-time setup.** Everything here is a file you install by hand, like the
other units; none of it is done by `ops/deploy.sh`.

1. `gh` on the CT, from GitHub's own apt source. Debian 13's packaged `gh` is
   too old to verify attestations offline with a bundle. No `gh auth login`:
   the updater is tokenless and gives `gh` a private `HOME` under its state
   directory.
2. Configuration and units:

   ```sh
   pct exec 106 -- cp /opt/knapper/current/ops/update/knapper-update.conf.example /etc/knapper-update.conf
   pct exec 106 -- "${EDITOR:-vi}" /etc/knapper-update.conf        # UPDATE_REPO, UPDATE_MAILTO
   pct exec 106 -- cp /opt/knapper/current/ops/systemd/knapper-update.service.example /etc/systemd/system/knapper-update.service
   pct exec 106 -- cp /opt/knapper/current/ops/systemd/knapper-update.timer.example   /etc/systemd/system/knapper-update.timer
   pct exec 106 -- systemctl daemon-reload
   ```

   Install both unit files UNCHANGED. The updater refuses while `/etc` differs
   from the running release, and an edited copy of its own timer is such a
   difference. The shipped window is 08:30–09:00 UTC.
3. Run it once by hand, read the report, and only then enable the timer:

   ```sh
   pct exec 106 -- sh /opt/knapper/current/ops/knapper-update.sh --no-mail; echo "exit $?"
   pct exec 106 -- systemctl enable --now knapper-update.timer
   ```

**Reading it.** Every run prints the full report to the journal
(`journalctl -u knapper-update.service`). Mail goes to `UPDATE_MAILTO` only
when the verdict CHANGES — a candidate appeared, a refusal appeared or
changed, it cleared — never the same answer twice, plus once for each new
minor that is waiting.

| Exit | Meaning | Unit |
|---|---|---|
| 0 | up to date; a candidate that passed everything (`WOULD INSTALL …`, report); or installed and verified (`INSTALLED …`, apply) | ok |
| 1 | refused, or installed and rolled back: a person is needed, and the report says why | **failed** |
| 3 | could not find out (GitHub unreachable, a download failed); the previous verdict stands and nothing is mailed | ok |
| 2 | usage or configuration | failed |

State lives in `/var/lib/knapper-update/`: the downloaded candidate (kept
between runs so an unchanged answer costs no download; anything for an older
tag is dropped), the last verdict, and the output of the last
`check-installed.sh`, attestation check and `doctor`, which a refusal points
at by name. It is never under `/tmp` — on an LXC that is RAM.

In report mode a `WOULD INSTALL` is acted on with §10.2 as before.

**Apply mode.** Turn it on only after report mode has judged at least one
real patch correctly on this host, and after §10.4's rollback has been
rehearsed here: apply mode's safety net IS that rollback.

```sh
pct exec 106 -- "${EDITOR:-vi}" /etc/knapper-update.conf
#   UPDATE_MODE=apply
#   UPDATE_VERIFY_URL=https://mcp.example.com/      the PUBLIC URL, never loopback
#   UPDATE_VERIFY_ENV=/root/.knapper-verify.env     the file §6's verify sources
pct exec 106 -- sh /opt/knapper/current/ops/knapper-update.sh --report --no-mail   # still only looks
```

Without both `UPDATE_VERIFY_*` values apply mode refuses to start (exit 2):
it does not install what it cannot prove afterwards. `--report` on the
command line always only looks, whatever the file says.

What a run does once every check in the table above has passed, in
`ops/deploy.sh`'s order:

1. Confirms the loaded `knapper.service` runs from `current/`, and that there
   is room. Unpacks into `/opt/knapper/releases/` beside the running release
   and keeps the tarball in `/opt/knapper/`. Nothing running is touched yet,
   and a failure here is an ordinary refusal.
2. Looks at the host again (it has been a while: a download, an attestation,
   a doctor), writes the in-progress marker, and moves `current` with
   `activate-release.sh --expect-current <the release it examined>`. The
   switch stands only if `previous` now names exactly that release. If the
   host is on some other release by now, if the marker cannot be written, or
   if the rollback was not recorded, the link is where it was, nothing is
   restarted, and the run is a refusal. Then it restarts `knapper.service`.
3. Waits up to `UPDATE_HEALTH_WAIT` seconds (default 60) for `/health` to
   report the NEW build with status ok.
4. `doctor` with the new process's environment, `verify` through the public
   URL (a skipped check fails it, exactly like a failed one), the new
   release's `check-installed.sh`, and `site-conf.sh check`.

`site-conf.sh check` is also one of the checks BEFORE anything is downloaded:
unit + site drop-in must reproduce the environment the service is running
with. A drop-in somebody edited and has not restarted into is a refusal —
otherwise this script's restart is what would put the edit into effect.

**If anything in 2–4 fails it rolls back by itself:** `current` returns to the
release that was running, the service is restarted, and `/health` must report
that build again. The outcomes:

| Report says | State of the host | What you do |
|---|---|---|
| `INSTALLED …` | new patch running and verified; `previous` is the old one | nothing. Rollback, if you ever want it, is §10.4 |
| `ROLLED BACK …` | the OLD release is running again, healthy; the unit failed | read the named output file under `/var/lib/knapper-update/`. The patch is marked and will NOT be retried: fix the cause or wait for the next patch. To retry it, delete `/var/lib/knapper-update/failed-<v>+g<ref>` |
| `ROLLED BACK … could NOT be recorded` | the OLD release is running again, healthy | the state directory could not be written (full disk?), so nothing remembers that this patch failed. Fix that, then delete `/var/lib/knapper-update/applying`; until then every run refuses, which is what stops it installing the same patch tomorrow |
| `ROLLBACK FAILED …` | **unknown, possibly down** | treat as an outage: §10.4 by hand. Afterwards delete `/var/lib/knapper-update/applying`; until then every run refuses |
| `REFUSED — the switch … could not be put back` | the OLD release is still running (nothing was restarted), but `current` does not name it | do NOT restart. `activate-release.sh --show`, point `current` back by naming the running release, then delete `/var/lib/knapper-update/applying` |

**A guided deploy and this timer on the same host.** Both switch with
`--expect-current`, under `activate-release.sh`'s lock, so whichever comes
second is refused instead of overwriting the first: the updater reports that
the host changed under it, and `ops/deploy.sh` stops at its ACTIVATE step
(it also stops there while `/var/lib/knapper-update/applying` exists). Neither
restarts anything in that case. Re-run the one that was refused.

**Mail.** The run records what it concluded (`last-verdict`) and, separately,
what somebody was told (`last-notified`). A mail that failed, or a run made
with `--no-mail`, has told nobody: the next run sends it.

Two restarts is the most a bad patch costs: one onto it, one off it. The mark
is why it is not two every morning.

What apply mode never does: take a MINOR, edit `/etc`, or install a unit.

**Retention.** Apply mode keeps what `ops/deploy.sh`'s retention keeps: the
running release and its rollback. At the end of an install the run itself
verified — and at no other time — it removes release directories and tarballs
in `/opt/knapper/` that are OLDER than the new release, except the one it
replaced, and says so in the report (`pruned …`). It does this only while
`previous` names exactly the release it switched away from and that release
is still whole; otherwise it deletes nothing and the report says `kept every
older release` and why. It never removes anything newer than what is running
(a release unpacked for a guided deploy that is still at its gates), nothing
after a rollback, nothing on a run that installed nothing, and nothing whose
name is not exactly a release's. `UPDATE_PRUNE=no` in the config turns this
off; each applied patch then leaves about 300 MB behind, and a full disk
makes step 1 refuse.
