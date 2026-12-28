# Extending Knapper

How to add capability without breaking the contracts. Read
[architecture.md](architecture.md) first; the silent invariants live in
[CLAUDE.md](../CLAUDE.md) and are the things a reviewer will hold you to.

## Ground rules (from the brief, non-negotiable)

- **No unconditional write may ever exist** — not exposed, not internal,
  not "for tests". Every mutation of an existing file takes
  `expect_sha256`; a safe wrapper beside an unsafe original is a bypass.
- **Caps have protocol semantics.** A new limit either returns
  `truncated: true` + a usable cursor, or a typed error. Silent partial
  success is forbidden; "no match" must mean exhaustively searched.
- **Fail closed.** New failure modes block the operation with a typed
  error; nothing ever falls back to a weaker path.
- **Verification is by content.** A new write path ends in
  reopen-and-byte-compare, no exceptions.

## Adding an MCP tool

1. **Core first.** Implement the behavior as a Core service method with a
   typed result record. Query-shaped results return
   `QueryEnvelope<T>`; mutations go THROUGH
   `VaultMutationService.Mutate()` (or replicate its critical section
   exactly, as move/delete do). Paths from callers go through
   `VaultPathResolver.Resolve` — nothing else may combine user input with
   the vault root.
2. **Tool class** in `src/Knapper.Mcp/Tools/` (one class per tool):
   ```csharp
   [McpServerToolType]
   public sealed class VaultFooTool(FooService foo, ToolSupport support)
   {
       [McpServerTool(Name = "vault_foo", UseStructuredContent = true, ReadOnly = …, OpenWorld = false)]
       [Description("…what it does, and the contract the agent must know…")]
       public FooResult Foo([Description("…")] string path, …) =>
           support.Run("vault_foo", () => foo.Do(path, support.Caller()));
   }
   ```
   Every attribute sets `UseStructuredContent = true` (the SDK default is
   text-only). Every body runs through `support.Run` so `KnapperException`
   reaches the wire as `[Code] message`. Mutating tools pass
   `support.Caller()` into Core for the audit trail.
3. **Register** in `ToolSurface.All`. The name is a locked client contract
   from the moment it ships — renames are breaking changes.
4. **Wire test** in `Knapper.Mcp.Tests`: the surface-lock test updates
   itself via `ToolSurface.All`, but add a round-trip through
   `McpSurfaceTests.ConnectAsync` — the wire tests are what catch SDK
   binding/registration traps the direct tests can't see (they caught two).
5. Wire DTOs over Core enums: tool parameters use strings/POCOs (see
   `EditOp`, `BatchOp`), parsed with a typed `InvalidArgument` on bad
   values — enum JSON binding is not part of the wire contract.
6. **Return a concrete type — never `object`.** The declared return type is
   what the SDK turns into the published `outputSchema`, and for a loosely
   typed return it publishes the permissive `true`. See the manifest
   invariant in `CLAUDE.md`. If the tool has several result shapes, express
   the union in the DATA (one record, optional members — `SearchResultItem`
   is the worked example), not in the signature. Optional members carry a
   C# default value AND
   `[JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]`: the
   default is what makes the schema call them optional, the attribute is
   what keeps them out of the payload. Anything without a default is
   `required` in the schema and must appear in every response — the
   serializer writes nulls (`ToolSerialization`) so it does.
   `ToolManifestTests` and `ToolResponseConformanceTests` hold both halves;
   the conformance test needs a case for the new tool, and fails if it does
   not get one.

## Adding a query capability

Extend the query record (`QueryModels.cs`) with an optional-by-default
field, thread it through the service, and:

- include the new filter field in the **cursor fingerprint** (otherwise an
  old cursor silently replays against different filters);
- keep result ordering deterministic (path-ordinal; rg's `--sort=path` on
  the search side, the global ordinal sort on the lister side);
- make sure the cursor position is UNIQUE per record. If the surface can
  emit two records at one `(path, line, column)` — as lint does, where one
  wikilink is both a table pipe and an unresolved target — pass a
  tiebreaking key to `QueryCursor.Encode`/`DecodeKeyed` and sort by the same
  key. Without it the second record is dropped whenever a page boundary
  falls between them, silently, under `truncated: false`;
- if the field affects which files are VISIBLE, update both the lister and
  the search args, and extend the `Agrees_with_ripgrep` differential test —
  the two surfaces must never disagree about what exists.

New rg flags go into the args build in `VaultSearchService`; the baseline
(`--no-config --no-ignore --no-follow --sort=path`) is not negotiable.

`totalMatches` is deliberately NOT uniform across surfaces, and a new surface
has to decide which case it is in rather than copy a neighbour. What the field
means is fixed — a count over the WHOLE scope, across every page, null when
this query could not establish one, never a guess and never a zero standing in
for "unknown" — but what each surface can honestly claim differs with how it
gets its data:

| Surface | Populated | Why |
|---|---|---|
| `vault_files` | always | the lister walks and sorts the whole scope in memory before paginating, so the total is known on every page |
| `vault_search` counts | whenever the rg stream ran to completion, cursor or not | the sum accumulates above the cursor filter; a final page never fills, so nothing stops rg early |
| `vault_search` matches | on a complete stream | the page size or `MaxOutputBytes` cutting the stream leaves a lower bound, not a total |
| `vault_search` files | never | it counts FILES, not matches; a number here would answer a different question than the field name asks |
| `vault_lint`, `vault_backlinks` | always | the whole link graph is built before the first item is emitted |
| `vault_search_frontmatter` | first complete page only | continuation pages do not re-examine what is behind the cursor |

The trap is the two middle `vault_search` rows: "no cursor" is NOT the condition — completion is.
`SearchCounts` demanded both, which withheld the total on every page of a
paginated search including the last, i.e. exactly when a caller cannot get it
any other way than paging to exhaustion and summing. And whatever a surface
does, the tool DESCRIPTION has to say it: an unqualified "the envelope's
totalMatches is the grand total" shipped in every release from 0.1.0 to 0.5.1
against a field that was usually null. No schema check can catch that — a null
is a legal value of `long?`, and the description is prose. Both halves were
found by running §8b against a real client (2026-08-16), which is the only
gate that reads a tool description the way an agent does.

A new query SURFACE returns `QueryEnvelope<T>` itself. If it carries an
extra field of its own, DERIVE from `QueryEnvelope<T>` and add the field —
do not hold an envelope as a member. A member nests it under a key on the
wire, and a client then needs a special case for that one tool
(`vault_search_frontmatter` did until 0.5.0); copying the nine fields
instead invites drift, because nothing forces a newly added envelope field
into the copy. Deriving gives flat JSON and a compile error the moment the
envelope grows. `Every_query_surface_wears_the_envelope_at_the_top_level`
holds the line.

## Adding a mutation

Model it on `Move`/`Delete`: resolve → conflict gate → sync gate → locks
(multi-path via `AcquirePathLocks`, sorted, global-shared first) → fresh
read → SHA check → do the work with `AtomicFile`/`Posix.Link` primitives →
`VerifyOnDisk` → `generation.Increment()` → audit (successes AND
rejections) → typed result. Add:

- unit tests proving every rejection leaves the file untouched;
- a two-process race via `Knapper.MutationProbe` (add a subcommand) if the
  operation has a race-shaped failure mode;
- a wire round-trip test.

## Adding an error code

Extend `VaultErrorCode` with an XML doc saying when it fires, throw it as
`KnapperException`, and document it in `docs/usage.md`'s table. Codes are
wire-stable once shipped — agents branch on them.

## Adding configuration

POCOs in `Core/Options/`, bound in `Knapper.Mcp/Program.cs` (and
`Knapper.Cli/Program.cs` if the CLI needs it), defaults in both
`appsettings.json` files, documented in `docs/usage.md`. A setting that is
security-relevant gets validated at startup in Program.cs's forced-singleton
block — misconfiguration refuses boot, it doesn't surface on first call.

## Testing conventions

- xunit + Shouldly; test names are sentences
  (`Stale_sha_rejects_untouched_and_the_rejection_is_audited`).
- Mutation tests build a fresh `MutationVault` per test (no shared state);
  query tests share a read-only `FixtureVault` per class.
- The MCP factory's server runs a REAL filesystem watcher over its vault, so
  any test pinning `changedDuringQuery`/`changedDuringRead` = false must use
  an ISOLATED `KnapperMcpFactory` that nothing mutates — a delayed watcher
  event from a sibling test's edit legitimately advances the generation and
  flips the flag (observed as a real one-in-many-runs flake, 2026-08-09).
- **A test that takes a permission away is `[PermissionDenialFact]`, not
  `[Fact]`.** Root ignores file modes, so a mode-000 file or read-only
  directory refuses nothing under uid 0 — every Claude cloud session — and
  the test fails for a reason unrelated to Knapper. The attribute
  (`tests/Shared/`, linked into each test project) skips only when a probe
  MEASURES that refusal does not happen, and CI sets
  `KNAPPER_REQUIRE_PERMISSION_DENIAL=1` so it never skips there. The
  corollary for local runs: a cloud session's skip count is expected, a
  cloud session's FAILURE is real.
- **An acceptance listener binds port 0 and reports the port it got; never
  pre-pick one.** `AcceptanceServer` starts the server with `Mcp__Port=0`
  and reads Kestrel's "Now listening on" line; `FakeAccessEdge` reads its
  bound address back from the server. The old `FreePort()` (bind :0, read,
  release, hand the number over) left a window in which another listener or
  an outgoing connection's source port — the same ephemeral range — could
  take the port, and the bind then failed at random under parallel load: the
  likeliest cause of a one-in-many `VerifyCommandTests` failure seen
  2026-09-26, whose output was never captured.
- Cross-process claims need cross-process tests: the probe binaries are
  copied into the test output by project reference and spawned with
  `dotnet exec`. An in-process test of flock proves nothing.
- Wire behavior is tested through the SDK's `McpClient` against
  `WebApplicationFactory` — the same JSON-RPC path Claude uses.
  `RemoteIpStartupFilter` declares which caller the factory simulates
  (loopback vs off-box); without it every loopback-sensitive control fails
  closed on TestServer's null remote address.
- **The acceptance tier (`Knapper.AcceptanceTests`) is the black box** —
  brief §13's definition of done. `AcceptanceServer` spawns the REAL
  `Knapper.Mcp` binary as separate processes (`dotnet exec`, ephemeral
  ports, env-var config) and talks to them over real sockets; two servers
  over one vault + lock dir are the two-process topology. The project must
  never load Knapper types in-process — if a scenario needs server-side
  state, add a config knob or read the disk, don't reach into the process.
  Deterministic faults go through env-gated injectors
  (`KNAPPER_FAULT_SHORT_WRITE`): an injector may only BREAK an operation
  the contract must then catch; it must never create a path around a
  contract. What this tier cannot cover stays in the live CT 106 sequence
  (runbook §§8–9): cloudflared, alert delivery, vzdump/PBS, fail-closed
  service stops.
- **The shell tier (`tests/shell/run.sh`, run in CI) is where `ops/*.sh`
  gets tested**, because the .NET suite cannot reach it. Stub every external
  binary onto `PATH` — for `knapper-monitor.sh` that means `curl`, `pct` and
  above all `sendmail`: a test that can really mail is a test that pages the
  operator.
- **A script that READS a health field needs a case for each value, including
  the alerting one.** `knapper-monitor.sh` read `jq -r '.oversized.ok //
  "absent"'`, and jq's `//` is falsy-triggered rather than absence-triggered —
  it fires on no value, on `null`, AND on `false`. The boolean `false` is the
  only thing that check exists to catch, so the alert branch was unreachable
  from the day it shipped while `true` passed through intact and every run
  read healthy. Nothing on the server side was wrong: `/up`'s payload,
  `OversizedBackstopTests` and the runbook prose were all correct and green
  throughout, which is why it took runbook §8 drill 4 on the live CT to find
  it (2026-08-14). Two rules came out of it: never use `//` as an
  absence-test on a field whose meaningful value can be `false` or `0`, and
  give the unreadable case its own loud branch — a monitor that cannot read
  its input must say so, never fall through as "all clear". Pinned by
  `tests/shell/test_knapper_monitor.sh`, whose case 1 fails against the old
  expression.

## Runbook conventions

`ops/ct106-runbook.md` is checked by `ops/runbook-lint.sh` in CI: every fenced
`sh` block must parse, every bare `§N` must resolve to a heading in that file
(brief references are written `brief §N`), every `<placeholder>` must be in the
script's declared list, no `pct exec` command line may carry an unwrapped glob,
`<smoke-hostname>` may not appear at or after §9, and the smoke unit must keep
pointing away from `/vault`. Adding a placeholder means adding it there too —
that is the cost of the list being something a deployment can key on. What the
lint cannot check is whether a procedure is correct or in the right order; six
review rounds' worth of those findings are in git history.

The last two checks were added after the first real §5 install and §10 upgrade
(2026-08-13), and both encode the same lesson the identity table already
states in prose — most of what goes wrong late in that document is a reference
resolving to the wrong member of a pair, or to a shell that is not there:

- **`pct exec` runs the command with NO shell in the container.** A glob is
  expanded by the CALLING shell against the Proxmox HOST's filesystem, so
  `pct exec 106 -- ls /opt/knapper/*.tar.gz` reports "No such file or
  directory" identically whether the artifact exists or not — and the natural
  reading is the opposite of the truth. Wrap it: `pct exec … -- sh -c '…'`.
  Pipes and redirects are *not* flagged; those legitimately belong to the host
  side.
- **`<smoke-hostname>` dies at §9.** The smoke instance, its tunnel route and
  its Access app are all torn down there, so a §10 command aimed at that name
  fails at connect — which reads like the upgrade having broken the service.
  §10 targets the production hostname.

## Build conventions

- Central Package Management: versions in `Directory.Packages.props` only;
  csproj `<PackageReference>` without `Version=`. Adding a dependency means
  editing both files.
- `TreatWarningsAsErrors` repo-wide. Unix-only (`SupportedOSPlatform`
  linux+macos in `Directory.Build.props`) — don't add Windows guards.
- **`global.json` exists for Dependabot, and moves with every
  `TargetFramework` bump.** Dependabot's NuGet updater image carries its own
  SDKs (newest 10.0.400 when checked, 2026-12-21) and installs another only
  when a `global.json` names a complete, released `sdk.version`: `11.0.100`,
  not `11.0`. Without the file every net11.0 project failed to load, no
  package was found, and the job still reported success: all five NuGet runs
  from 2026-11-23 to 2026-12-21 were green and proposed nothing. To check,
  search the run's log, never its status:

  ```sh
  gh run list --workflow "Dependabot Updates"
  gh run view <id> --log | grep -E 'NETSDK1045|added to install list'
  ```

  `NETSDK1045` means it is broken; a healthy run names the SDK it installs.
  `rollForward: latestFeature` accepts any newer 11.0 SDK, so the file does
  not pin what CI or a developer builds with, but an SDK older than the named
  version, or only a different major, is refused.

### Adding a file under `ops/`

`ops/publish.sh` stages what ships explicitly, so a new file is omitted by
default. That is the right default — nothing unreviewed slips into an artifact
— but it used to be silent, and `ops/logrotate/knapper-sync-log` shipped
missing in v0.2.0 because of it: committed, never staged, and the runbook's
`cp` from `/opt/knapper` on CT 106 was the first thing to notice.

Two gates now stand on either side of that:

- The **required-path list** (paths the runbook installs) fails the publish if
  a named file is absent from the archive — it catches a file DELETED from the
  repo while the runbook still tells an operator to install it.
- The **coverage gate** fails the publish if any file under `ops/` is neither
  in the archive nor on `NOT_SHIPPED` — it catches a file ADDED to the repo and
  never staged. `NOT_SHIPPED` is the runbook, `publish.sh`, `release.sh`,
  `runbook-lint.sh`, `version.sh`, `check-runtime.sh`, `claude-cloud-setup.sh`,
  and `deploy.sh` with its `deploy.env.example`: repo-side tooling with no
  business on a deployed host.

A third publish gate is about the runtime rather than `ops/`:
`ops/check-runtime.sh` refuses the build when the .NET runtime the artifact
bundles is behind the latest patch of its channel (read from Microsoft's
release metadata), or when it cannot find out. A self-contained artifact
carries whatever runtime its SDK knew of, and nothing downstream sees it age:
v0.12.1 reached CT 106 on 10.0.8 while 10.0.13 was current. The fix is a newer
SDK on the publishing machine; `KNAPPER_ALLOW_STALE_RUNTIME=1` ships anyway
(offline, or a fix that cannot wait for the SDK) and belongs in the deployment
record when used.

So adding a file under `ops/` means deciding, in the script, which it is. That
is the whole point — writing the deliberate omissions down is what stops "not
shipped" and "forgotten" from being the same state. The enumeration is
`git ls-files -co --exclude-standard`, so the gate fires on an uncommitted new
file too, and never on ignored droppings.

**A file that lands in `/etc` needs the third gate too.** `ops/check-installed.sh`
is the deploy-time twin: it runs inside the CT from the unpacked artifact and
reports every shipped unit and drop-in as identical / DIFFERS / NOT INSTALLED,
exit 0/1/2. The two gates cover the two halves of one bug — a hand-maintained
list that must agree with the set of files that ship, with nothing enforcing it.
The build-time half closed in v0.2.1; the deploy-time half was still open when
§10 was first run for real (four of six shipped units were named in the
runbook's diff list, and the two omissions happened to be identical in that
release). `check-installed.sh` DERIVES its set from the artifact, so a new unit
needs nothing added to it — that is the design, and adding an enumeration back
is the thing not to do. Tested in the shell tier
(`tests/shell/test_check_installed.sh`), which asserts the derivation
specifically.

Deliberately, it reports and never copies: reconciling a diff means merging
this deployment's edits (AllowedHosts, the Access AUD, the two `Sync__` knobs)
with the release's, and `knapper.service` therefore DIFFERS forever and
legitimately. Exit 1 means "a human decides"; exit 2 — something shipped that
was never installed — is the one that is never expected.

It walks BOTH directions as of v0.5.1, and the second one is the half a
derivation cannot give you for free: artifact → `/etc` can only report on files
the release knows about, so a unit a later release stops shipping, or a
`knapper.service.d/` drop-in overriding a unit just reported identical, had no
line in the report at all — under a summary that read clean. Those are
ORPHANED / OVERRIDE DIR, exit 1, scoped to our own name prefixes so the host's
unrelated units are never listed. Never phrased as an instruction to remove:
`/etc` is authoritative and an orphan may be deliberate. `.example` templates
are compared against the name they install as, so §8b's live smoke unit — the
only place a real MCP client is attached before cutover — is covered while it
exists and reads "template, not installed" the rest of the time.

Each DIFFERS carries a plain-language legend ABOVE the diff, because a correctly
oriented diff is still misread: `-`/`+` reads as removed/added to anyone not
parsing the file headers, and the expensive misreading is the mirror of the one
the state exists to catch — `+Environment=Mcp__AllowedHosts__0=mcp.example.com`
read as "the release wants this, apply it", which reverts the deployment's own
hostname to the shipped placeholder. So the report says which side is running,
which side is shipped, that a `+` is not an instruction, and how many differing
lines are known site config versus the release's actual change. `SITE_KEYS` in
the script drives that classification and is **allowed to be incomplete**: an
unknown key lands in "OUTSIDE known site config — read this", so incompleteness
costs attention, never safety. Never add a rule that moves a line the other way.

## Versioning and releases

One carrier: `<Version>` in `Directory.Build.props`. Everything downstream is
derived, and **adding a second carrier is the thing not to do** — a second
place to spell the version is a way for the two to disagree while both look
authoritative. (Mailvec has two, `manifest.json` and the props file, and pays
for it with a drift check that refuses to bump when they diverge.)

The chain:

```
Directory.Build.props <Version>          the one carrier
  → ops/version.sh                       + git revision → 0.2.0+g1f5ff1c[.dirty]
    → KnapperStampRevision (props)       → AssemblyInformationalVersion, all assemblies
      → Knapper.Core.BuildInfo           the one read
        → serverInfo.version, /health, /up, `knapper version`
    → ops/publish.sh                     the artifact filename
      → ci.yml (push to main)            artifact `knapper-linux-x64` + provenance attestation
        → release.yml (v* tag)           GitHub Release asset — promoted, never rebuilt
```

- **Bump with `ops/release.sh`** (`--patch` default, `--minor`, `--major`;
  `--ship` pushes, waits for green CI, and tags only on success). Never edit
  the property by hand: the script is what keeps the property, the commit and
  the tag describing one build, and it refuses a bump whose tag already exists.
- **`--minor` for any client-facing contract change**: a tool name or shape, a
  new error code, a config knob deployments must set. Tool names are a client
  contract — a rename is a version bump, not a refactor.
- **`--minor` also for anything a host cannot take unattended.** A patch
  release is the kind an unattended updater installs: new binaries, nothing
  else. A change under `ops/systemd/`, `ops/logrotate/` or `ops/monitor/`
  (comment-only changes count — the installed copy in `/etc`, or on the
  Proxmox host, is not touched by extracting a release) or a raised ripgrep
  floor needs a person, so it needs a minor. `ops/release-rule.sh` enforces
  this by comparing against the previous release tag; `ops/release.sh` runs it
  before bumping and `release.yml` runs it again on the tag. Before it
  existed, 6 of the first 21 patch releases broke the rule — five changed a
  unit file (four of them only its comments) and one changed the monitor.
- **Read the version through `BuildInfo`, never `Assembly.GetName().Version`.**
  That is `AssemblyVersion`: four numeric parts, so it silently drops the
  revision and any prerelease suffix and reports an off-tag build as the
  release. Nor `GetEntryAssembly()` — under `dotnet test` that is the test host.
- **The `.dirty` suffix is load-bearing.** It is what makes a build off
  uncommitted edits distinguishable from the tagged release at the artifact
  filename and at every runtime surface, and what
  `knapper verify --expect-version 0.2.0` refuses. Publish releases from a
  clean tagged tree.
- **A tag publishes, it does not build.** `release.yml` attaches the tarball
  that `ci.yml` already built and tested on main for the tagged commit, after
  checking the tag equals `<Version>`, the commit is on main, no release of
  that name exists, the checksum matches, and the provenance attestation
  verifies (`ci.yml`, `refs/heads/main`, that commit, a GitHub-hosted
  runner). CI keeps the artifact 90 days; a tag cut later than that fails
  with a message rather than rebuilding — cut a new patch release from main.
  Turn on **Immutable releases** in the repository settings so GitHub also
  refuses to change a published release's assets. The release also carries
  the attestation as a `.sigstore.jsonl` bundle, so a host verifies with
  `--bundle` instead of querying GitHub's attestation API.
- **The workflow checks are a convenience; the host's check is the gate.**
  `release.yml` runs from the tagged commit, so anyone who can push a `v*`
  tag chooses the code that does the checking. The repository's tag ruleset
  (owner-only creation) is what makes its checks mean anything, and an
  installer must not rely on them: it verifies the tarball itself with an
  exact `--cert-identity`, `--source-digest` of the tag's commit, and
  `--deny-self-hosted-runners` (runbook §10), and refuses a version that is
  not newer than the installed one. Without `--source-digest` every main
  build ever signed passes, which is a downgrade path.
- **What the (future) unattended updater must hold to**, because GitHub
  Releases, their "latest" flag and any non-`v` tag can be created by
  anything with `contents: write` (a branch workflow can grant itself that,
  whatever the repository's default token setting):
  select only tags matching `^v[0-9]+\.[0-9]+\.[0-9]+$`, never "the latest
  release"; take the tag's commit from git (`git rev-parse --verify
  "refs/tags/vX.Y.Z^{commit}"` — fully qualified, because a bare `vX.Y.Z`
  can resolve to a local branch of that name) or the API, never from release
  notes or the asset name (which carries only 7 hex digits); require the
  asset name to be exactly `knapper-<tag version>+g<commit[0:7]>-linux-x64.tar.gz`;
  resolve the commit before verifying and refuse an empty one (gh skips an
  empty `--source-digest`); and refuse a version not newer than the
  installed one, judged from the tag it verified.
- `VersionSurfaceTests` (Core) pins the derivation and the single carrier;
  `HealthAndGuardTests.Every_surface_reports_the_same_build` pins that the
  three reporting surfaces agree. Both failure modes are otherwise silent —
  each surface keeps returning something version-shaped.

## Ideas already scoped

Some of these have since been built, in whole or in part, and say BUILT where
they have. They stay here for the reasoning and for what is left.

- **Response budget** — [proposals/response-budget.md](proposals/response-budget.md)
  (2026-09-29). Clients refuse results that are too large while the journal logs
  them `ok`: 48 such refusals in six weeks of transcripts. Phased cheapest first:
  log each response's size (BUILT 2026-12-28, `ResponseChars`), stop `\uXXXX`-escaping the text block, lower
  `MaxOutputBytes`, defer over-budget `vault_batch_read` items. Whether an
  over-budget whole-file `vault_read` should refuse or return a range waits on
  the measurement; the partial-read option carries a copy-then-delete data-loss
  hazard.
- **Bulk folder reads** — [proposals/bulk-read.md](proposals/bulk-read.md)
  (2026-11-10). A local read-only replica measured no meaningful speed win
  for vault-wide projects: Knapper was 4.5% of turn time. The one real cost
  was the model writing out every path for a folder-sized
  `vault_batch_read`. Preferred shape if built: `includeContent` on
  `vault_files`, byte-bounded pages. Recommendation is not to build it until
  folder reads become routine, and to design it with the response budget.
- **Live-server write races**: `knapper verify --url` now covers the
  deployed service READ-ONLY (runbook §5 pre-ingress and §6 through the
  tunnel), and that boundary is deliberate — it runs against Helios, where
  a stray write syncs to Dan's devices. The write-side scenarios
  (two-process stale edit, simultaneous create) live in §8b's
  disposable-vault session instead; automating them there against a
  deployed URL is the remaining piece, and it must never be folded into
  `verify`.
- **Read-only deployment profile** — BUILT in 0.11.1 as `Mcp:ReadOnly`, not
  as the documented `DisabledTools` list this entry proposed: the set is
  DERIVED from each tool's `[McpServerTool(ReadOnly = …)]`, so a write tool
  added later cannot be missed, and a tool that never declares the flag
  counts as a writer (`McpSurfaceTests.The_read_only_profile_serves_exactly_the_read_only_tools`,
  which compares against the full manifest's readOnlyHint, not a list).
  `knapper verify --expect-read-only` checks such a deployment: exactly
  `ToolNames.ReadOnly` listed, and `vault_edit` refused as an unknown tool
  (any answer at all, even `[NotFound]`, means it is callable). The flag is
  explicit, never inferred from tools/list — a partially registered server
  would otherwise verify as read-only.
- **A config knob for the health-walk budget** — BUILT in 0.11.1 as
  `Vault:HealthScanBudgetMs`, and wider than this entry proposed: it covers
  BOTH health-path walks (the oversized scan and the uncached conflict scan,
  whose expiry is the one that turns `/up` into a 503) and doctor's scan.
  Bounded 500–7000 ms because one `/up` can run both walks plus the 5 s
  ripgrep probe inside the monitor's 20 s `CURL_TIMEOUT`; a larger budget
  would trade a reported degradation for a monitor timeout. The timeout log
  lines now name the setting instead of saying only that it will not clear.
- **Per-client credentials** (brief §8 "where practical"): Access already
  distinguishes identities in the audit log; separate Access apps per agent
  surface would let Cloudflare policy differ per client.
- **Opt-in tool-argument logging** (`Mcp:LogToolArguments`, JSONL outside
  the vault): considered for client-behavior validation, superseded by
  transcript mining for now — revisit if the §8b smoke test needs
  finer-grained evidence than tool names + audit + metrics give.
- **`vault_search` context in files/counts modes** is intentionally absent;
  matches mode covers the need.
- **Vault lint, the remaining slices.** `vault_lint` SHIPPED in 0.6.0 with
  the four link-graph checks (`VaultLintService` + `WikiLink`); what is still
  unbuilt is the rest of
  [proposals/vault-lint.md](proposals/vault-lint.md): `knapper lint`
  reporting + the monitor timer, and the opt-in heuristic and assertion
  tiers. The `paths` argument is BUILT (2026-12-28), for the agent case "lint
  the three notes I just wrote", which a directory prefix cannot express. The §5 git BASELINE is BUILT
  (2026-09-27; `Lint:BaselinePath`, `knapper lint --accept`,
  `LintBaselineTests`) — which was the gate on the timer, since a monitor that
  fires on a backlog forever is dead while still running. Built as specified,
  with three choices the proposal left open: the baseline is a commit in a
  state file OUTSIDE the vault, not a git ref (obsidian-headless can write
  `.git/`, and the baseline decides what is silenced); the baseline side is
  re-linted from the commit's tree on first use and cached per commit, never
  stored as a findings list (so a check added later does not report its
  whole first run as new); and identity is counted, not a set (a second
  identical broken link in one note is new). Accept COMMITS first, so the
  baseline is the vault as the operator sees it, not as of the last tick.
  Decided 2026-09-27 (Dan; detail in the proposal's §13): tier 1 on by
  default, suppression by baseline only (no in-vault ignore comments), and
  the assertions file is a note, not a `.yml`.
- **Obsidian-flavored queries** (backlinks, tags-as-index) — backlinks BUILT
  2026-12-28 as `vault_backlinks`, over `LinkGraph`, which lint now shares
  (decided 2026-09-27: one graph, never a second index). It covers wikilinks
  and embeds only: the parser does not read markdown-style links, and the
  tool's description says so. Tags-as-index stays gated on agents demonstrably needing more than frontmatter +
  full-text.
- **Archived subtrees** — BUILT 2026-09-05 (`Vault:ArchivedPrefixes`). Grew
  out of the entry below: instructing agents to leave `Archive/` alone only
  works if they read the instruction, and the whole point of that entry is
  that they often do not. Configuration rather than a marker in the vault is
  the load-bearing choice — the rule constrains agents, agents can write any
  vault path, so a rule stored in the vault can be switched off by the thing
  it is aimed at.

  What is NOT in scope for it, and why: `/health`, `/up` and the conflict and
  oversized scans stay whole-vault. Those answer a question about the
  filesystem, not about query scope — a Sync conflict file inside `Archive/`
  still has to block mutations to its original, and an oversized file there is
  still stranded. `vault_read` and `vault_stat` also stay open: reaching an
  archived note by NAME is the documented way to read one, and lint needs
  those bytes for the link index.

  The residual worth naming: `scannedFiles` on a search carrying `extensions`
  counts archived files whose matches were then withheld, because the rg-side
  glob loses to the extension whitelist and the ordinal filter is what does
  the work. That OVERSTATES coverage rather than understating it, which is the
  safe direction — the dangerous failure is claiming exhaustiveness over a gap
  the caller cannot see, and `excludedPrefixes` closes that one.

- **Getting the vault's own conventions in front of an agent** — phases 1
  and 3 built (phase 1 2026-09-05, made configurable with phase 3 in 0.10.0);
  phase 2 scoped. The problem: agents routinely do
  not read the vault's `CLAUDE.md`, so notes arrive with markdown links
  instead of `[[wikilinks]]`, frontmatter added to notes that had none, and
  files dropped outside `Quicknotes/`. Three channels can carry the fix and
  they are not interchangeable:

  1. **Tool descriptions — BUILT** (`VaultConventions`, spliced into every
     non-read-only tool but `vault_delete`, pinned by
     `ConventionsWireTests.Every_tool_that_writes_states_the_configured_conventions`).
     The only channel that arrives at the moment of DRAFTING rather than
     thousands of tokens earlier. Until 0.10.0 the text was compile-time
     constants, which shipped ONE vault's conventions — its `Quicknotes/`
     folder included — to every deployment of this public build. It is now
     composed at startup from `Conventions:*` (all off by default;
     `ToolManifestTests.An_unconfigured_deployment_states_no_conventions`),
     and startup refuses a composition that pushes a description over the
     delivery budget, since the served string is no longer a constant a build
     test can read. Still only for rules that are stable and actionable at
     the instant of a write — the folder map and the per-type frontmatter
     table belong to phase 2.
  2. **A `vaultConventions` field on the read/query envelope — NOT BUILT.**
     Responses are the one channel with room: descriptions and instructions
     are both capped at 2048 characters per field, while a `vault_read` of the
     vault's 11,266-byte `CLAUDE.md` returns whole (measured 2026-09-05). So
     this is where the evolving material belongs — the folder map, the
     per-type frontmatter table — extracted from a marked region of the note
     itself, which is what makes it editable with no deploy.

     Three things a naive version gets wrong. **Invalidation:** "every write
     goes through Knapper" is FALSE — Dan's Obsidian apps write their replicas
     and Sync delivers them, so a cache keyed on Knapper's own writes serves a
     stale digest indefinitely after a phone edit. Revalidate on a
     non-following stat, or hang it off `VaultGenerationCounter`, which
     already watches the tree. (A stat is acceptable HERE and nowhere near the
     commit path: no correctness property rides on it, and the worst case is
     one call carrying advisory text one generation old.) **Framing:** the
     field must be bounded server-side and named for its provenance, and the
     instructions must say it governs HOW a note is written, never WHETHER to
     act — otherwise it is a channel that turns note content into something an
     agent reads as server authority, which the TRUST MODEL exists to deny.
     The residual is real and is the accepted cost: anything that can write
     the vault can shape that field, including any agent, since Knapper has no
     path exemptions. **Do not key it per session:** ~68% of relay tool calls
     arrive with no client identity at all (`docs/call-economics.md`), and
     `clientInfo` is per-REQUEST and must never be cached, so a
     once-per-window scheme has no usable key on the busiest surface.
     Always-on and compact is the only shape that works.
  3. **Convention warnings on the mutation response — BUILT in 0.10.0**
     (`ConventionChecker`, `ConventionCheckerTests`, `ConventionsWireTests`).
     Three checks, each enabled by the same `Conventions:*` flag that puts
     its sentence in the descriptions, so claim and check cannot drift:
     `markdown_internal_link`, `frontmatter_added`, `tags_added`. Every one
     judges what the write ADDED against the bytes the mutation already held
     from its fresh read — a note that broke a convention before the agent
     arrived must not warn on every later edit. Frontmatter and tags are not
     checked on CREATE (which note types carry frontmatter is a per-vault rule
     a flag cannot express). Warnings only, by design: the check runs after
     the commit and verification and never throws, because an exception there
     would turn a landed write into an error receipt and invite a retry of a
     write that already happened. Every receipt and batch item carries
     `warnings` (empty when none), per the required-property rule.

     Why configuration and not the vault's `CLAUDE.md`: prose cannot be turned
     into mechanical checks reliably, and a rule read from the vault could be
     switched off by the agents it constrains — the `ArchivedPrefixes`
     argument. Added in 0.11.0: `note_at_vault_root`, the one placement
     case a flag CAN judge ("clearly fits" is a judgement; the root is never
     a folder, so it never fits), driven by `NewNoteFolder` and also applied
     to a move's destination; and a `ConventionWarnings` counter in
     `metrics.json`, a trend rather than a monitor threshold. And each write's
     "ok" audit entry names the rule codes it broke (`Warnings`), which is
     what attributes a convention break to a CLIENT — codes only, never the
     messages, since those quote note content and the audit never carries it.

  Rejected: an MCP **resource** with `annotations: {audience, priority}`.
  Claude Code is the primary surface and does not auto-load them, so it would
  add a `resources` capability to a deliberately locked surface and put a
  third copy of the same text on a channel nobody here reads. Re-opens if a
  host that honors annotations becomes primary.
- **Bulk ingest of large files** — deliberately NOT built;
  [proposals/bulk-ingest.md](proposals/bulk-ingest.md) records why the
  obvious tool is the wrong first move. ⚠️ A successor design exists and is
  BUILT: [proposals/transfer-grants.md](proposals/transfer-grants.md)
  (2026-09-05, consolidated 2026-11-07; formerly `upload-grants.md`). Both
  directions exist, off by default (usage.md): downloads since 2026-11-08
  (`vault_download_prepare`, `GET /transfer/downloads/*`), uploads built the
  same day (`vault_upload_prepare`/`commit`/`status`, `PUT /transfer/uploads/*`).
  It
  answers the `Verified: true` objection below by binding a locally computed
  source hash into the grant and requiring the commit receipt to equal it,
  adds the reverse direction (download grants that put vault bytes, binaries
  included, on an agent's disk), and makes plain `curl` plus a SHA-256 tool
  the required client in any harness. Its rule for uploads: the transport is
  for content whose base the caller does NOT hold, or that is not text; an
  anchored `vault_edit` stays the cheaper and better-guarded path for evolving
  text at any size. `vault_read` still refuses binaries; a download grant is
  how their bytes leave the vault, and an upload grant how files already on an
  agent's disk enter it. The entry below is the history this design answers. Knapper has no upload-from-path, so
  content not already in the vault enters only through model output tokens.
  Chunked `vault_append` costs `B·(N−1)/2` re-sent tokens (quadratic in
  chunk count — smaller chunks are WORSE) and, the argument that survives a
  free budget, `Verified: true` covers sent→disk but NOT source→sent: a
  transcribed CSV can lose rows and still produce a perfect receipt. The
  answer depends on where the bytes ARE, which is the whole proposal:
  - **On Dan's Mac** — no code needed. Drop it in via Obsidian Sync (the
    sanctioned human channel) and let an agent `vault_move` it into place.
    A `vault_ingest` tool would only RELOCATE the manual step here (scp
    instead of Finder), which is why nothing is built yet.
  - **Fetched by an agent** (a product photo for a research note) — §3b, and
    the strongest argument for eventually building `vault_ingest`: the asset
    lands on disk byte-exact at zero token cost, so every step but the last
    hop already works, and unlike the case above the agent can do that hop
    itself — removing the human rather than relocating them.
  - **Never** by having the SERVER fetch a URL (§6). CT 106 is a trusted
    host on the homelab LAN, so an agent-supplied URL there is an SSRF
    primitive aimed at Proxmox/Synology/HA, driven by an agent reading
    attacker-influenceable pages. Ingest stays a FILESYSTEM operation.

  If it is ever built: three invariants a naive version misses (staging dir
  outside the vault forced at boot, symlink confinement on the SOURCE chain,
  non-regular refusal), and it SHOULD move binary without inspecting
  encoding — the invariant that seems to forbid that, "everything in the
  vault is readable through the tool surface", is already false (Helios holds
  two JPEGs that arrived via Sync), and `vault_stat`'s sha256 keeps the
  mutation loop closed for files `vault_read` refuses. Note that for a
  graphic Claude AUTHORS the answer is not a tool at all: emit SVG or a
  mermaid fence, which is text, renders in Obsidian, and diffs in git.
- **Data Protection's three startup warnings** — option (1) BUILT in 0.11.1
  as `Mcp:DataProtectionKeysPath` (`DataProtectionStartupTests` reproduces
  the warnings with an unwritable HOME, then proves a persisted ring removes
  them). One correction to the measurement below: EventId 35 does not fire
  "once, then never again" — it fires once per key CREATION, i.e. the first
  start and then at the framework's ~90-day rotation. The history, kept for
  the reasoning and the ⚠️ at its end, which still stands (observed CT 106,
  2026-08-13): ASP.NET Core finds nowhere to persist a key ring under
  `ProtectHome=true` with no user profile, and logs in-memory repository /
  ephemeral keys / no XML encryptor on every start. Harmless here — no
  cookies, no sessions, and Access validation uses fetched public keys — but
  this deployment holds a **zero-warn baseline as policy**, and permanent
  benign warnings are what train an operator to stop reading the log.

  The three are `EventId` **50** (`…Repositories.EphemeralXmlRepository`,
  "Using an in-memory repository"), **59** and **35**
  (`…KeyManagement.XmlKeyManager`, "Neither user profile nor HKLM registry
  available" and "No XML encryptor configured") — measured 2026-08-13 by
  forcing the no-key-ring path, not read off a doc page. Note `env -u HOME`
  does NOT reproduce it: .NET falls back to the passwd entry, so the probe
  needs `HOME` pointed at an unwritable directory.

  Three options, and the cheapest-looking one is worse than it appears:

  1. **Persist the key ring** to `/var/lib/knapper` (already in the unit's
     `ReadWritePaths`). Silences 50 and 59 permanently; 35 fires once when
     the first key is created, then never again. Cost: a real key ring on
     disk for a feature nothing here uses.
  2. **Drop the whole `Microsoft.AspNetCore.DataProtection` category** to
     Error. One line, but 59 and 35 share `XmlKeyManager` with genuine
     warnings (key-element parse failures, decryption errors), so this
     really does blind us — the objection stands.
  3. **Filter exactly those three EventIds.** Correct in principle, but
     `ILoggingBuilder.AddFilter` cannot do it: filters key on
     (provider, category, level) and have no access to the `EventId`. It
     needs a custom `ILoggerProvider` decorator wrapping every registered
     provider — permanent machinery in the log path, which is more than
     either alternative costs.

  **Decided: (1), built in 0.11.1.** On the measurements it was the choice: it is
  the only one that removes the cause rather than hiding the symptom, and
  its downside is a file, not a blind spot. The objection to it — "that puts
  real keys on disk for a feature nothing uses" — is weak in exactly
  proportion to the "nothing uses": keys protecting nothing have no exposure
  value, and the missing XML encryptor (EventId 35) is therefore not an
  at-rest question today.

  ⚠️ **That argument expires the moment Data Protection gains a real
  consumer** — antiforgery tokens, cookie auth, `IDataProtector` called from
  anywhere in this codebase. The keys stop being inert on that day, the absent
  encryptor becomes a genuine at-rest question, and nothing about the key ring
  itself will have changed to announce it. So whoever makes that true owns
  re-opening this, and the trigger belongs in the same commit as the feature.
  This is the one entry here whose reasoning depends on a fact about the rest
  of the system rather than on a measurement.

## Open decisions (owners, and what re-opens them)

Consolidated from five review rounds so they are decided once, here — not
re-litigated per review.

- **A pre-landing secret scan for the TEXT write tools** — CLOSED 2026-12-28
  (Dan): built. Every content write runs `SecretScanPolicy.Scan` inside
  `VaultMutationService` and refuses a match `SecretDetected`; it is the
  committer's rule, never a second one. Two consequences were accepted. The
  whole resulting file is judged, so a note that already holds a match can
  only be edited by removing it; judging just the added text would let an
  unrelated edit stage the note and stop every commit. And a false positive
  refuses the write, where before it refused the commits: fix the pattern in
  `SecretScanner`, never add a bypass argument (an agent would use it).
  Moves are not scanned, unless a rename makes a file over the scan cap one
  the committer reads. Re-opens on a commit wedge traced to an agent's write.

- **Git remote for the vault repo** — Dan's call, blocked on the
  credential sweep closing (brief §10). Until then the repo is local-only;
  `knapper doctor` fails loud if a remote appears. Nothing in this repo
  should add push/remote support before that decision.
- **Monitor thresholds** (`MAX_QUERY_TIMEOUTS` etc. in
  `knapper-monitor.conf`) — shipped as educated guesses, explicitly to be
  tuned after observing real traffic post-cutover.
- **Cursor HMAC** — deferred twice (round 3 + security review agree):
  cursors are forgeable only within the same query and only self-harming.
  Re-opens ONLY if the threat model ever includes hostile MCP clients.
- **B1 server-native OAuth** — the brief's original ingress, superseded by
  B2 (Cloudflare Access) per the sanctioned deviation. Re-opens only if
  Access becomes a limitation (e.g. a client surface that can't do
  Managed OAuth or service tokens).
- **§8b re-run cadence** — the behavioral smoke test re-runs after major
  Claude model updates (steering drifts); failures fix descriptions and
  instructions, never the contract.
- **Oversized notes made on another device** — CLOSED 2026-09-26 as a
  documented limit of the completeness contract. It was open as "files
  Helios has that CT 106 does not": a note over Sync's per-file ceiling,
  created on one of Dan's Macs, never reaches the CT, so `vault_read` answers
  `[NotFound]` and searches report `truncated: false` without it.

  The measurement that closed it (2026-09-26): two synthetic notes of
  5,100,000 and 6,000,000 bytes were dropped into Helios on a Mac. The Mac's
  own Obsidian client logged `File too large to sync (5.72 MB, max 5.00 MB)`
  for the larger one and never uploaded it; the smaller one uploaded and
  arrived on CT 106 byte-exact (SHA-256 matched). So the refusal happens at
  the ORIGIN's upload. The note never reaches Sync's servers, so it reaches
  no other replica — not CT 106, and not Dan's phones either. That removes
  the premise: this is not a gap between Helios and the CT, it is a file
  that exists on one device only, exactly like any file that never synced.

  Consequences, and why no detector is being built:
  - **There is no evidence on the CT to detect.** The one local candidate
    was ob's `sync.log`, on the hope that a refused DOWNLOAD would be logged
    by name. There is no download: the CT's ob is never told the file
    exists. Neither `OversizedFiles.Scan` (finds files PRESENT) nor
    `Sync__MaxFileBytes` (guards Knapper's own writes) could ever see it.
  - **The contract is stated, not weakened.** `truncated: false` means
    exhaustive over the vault as Sync carries it. That is the only vault any
    replica other than the origin can see, and it is the one Knapper serves.
  - The only possible detector runs on the ORIGIN device — a human-run
    check of that Mac's own replica for files over 5 MiB. Not built. Agents
    must never do it (the local replica is off-limits to them).

  Re-opens on: a Sync plan change (a plan with a higher per-file limit could
  let an origin upload what the CT's `ob` then refuses to download — the
  case the `sync.log` idea was for), or an `obsidian-headless` upgrade.
  Re-measure with the same two-file procedure before relying on this entry.

  The same measurement settled the unit: `ob`'s "MB" is MiB (6,000,000 bytes
  printed as 5.72). A follow-up the same day pinned the byte — 5,242,879 and
  5,242,880 synced, 5,242,881 was refused — so the `Sync__MaxFileBytes`
  default is now 5,242,880 (it was a conservative 5,000,000).

Decided and CLOSED (do not re-open without new evidence): no case-folding
of paths (ext4 legitimately distinguishes; the requirement is a
case-sensitive FS); dot-paths unaddressable on the mutation surface
(hidden on BOTH surfaces); multiline `-U` column semantics past the first
line (accuracy nit, documented); the batch-read worst-case memory ceiling
(designed scale); `CreateDirectory` holding no per-path lock (no content
involved); resolver-gate rejections staying unaudited (no vault object to
audit).

`CreateDirectory` was re-raised by the 2026-08-19 production-safety review
and stays closed. The two consequences it named are real and neither is
silent corruption: two concurrent calls can both report success (mkdir is
idempotent, and the directory that results is the one both asked for), and
a creation can overlap the exclusive git snapshot lock (git does not track
empty directories, so a snapshot cannot capture a half-made one). Taking
the global shared lock would be three lines if it ever buys something;
today it buys tidiness in a document, and the closed list exists so that
does not keep being rediscovered. Confirmed closed by the reviewer on the
third pass, in their words: "its idempotent empty-directory semantics do not
create the content-loss or corruption shape under review".

A second review (2026-08-19) overturned one thing the first round closed, and
the correction is worth keeping because the wrong answer looked principled:
**pathname ownership was decided by comparing CONTENT, and a byte-identical
replacement was documented as safe to delete "because no distinct content is
lost".** Both halves were wrong. A pathname belongs to whoever created it,
whatever its bytes; and after an external rename that pathname can be the only
place the note still exists, so deleting it loses the note. The review also
demonstrated the larger version of the same mistake: the source was re-verified
by content and then `File.Delete`d, so an external writer replacing it in that
window had its write destroyed while the move reported SUCCESS.

The fix was an algorithm change, not another check, and it closes the question
rather than answering it: move and delete now CAPTURE the source pathname with
`rename(2)` and commit the destination with `link(2)`, so the only names
Knapper ever deletes are its own GUID temps. Nothing destructive hangs on a
content comparison any more — a comparison that comes out wrong now costs a
spurious failure and some hidden residue, never a deletion. **Do not
reintroduce a content-conditional delete of a publicly-named path**, and do not
close a finding of that shape as acceptable: "retain uncertain data and fail
loudly" is always available, so an unlink of an ambiguous pathname is a design
choice rather than a constraint.

A third review then rejected the ordering that fix used. Capturing the source
before publishing the destination left an instant — fsynced, so it survived a
crash — in which the note existed only under hidden names, invisible to every
surface while Sync propagated the deletion. The order is now publish-then-
capture, which makes that window not exist. Its cost is stated where it is
paid: a source replaced in the window before the capture leaves the published
destination standing, because retracting a public pathname is the banned
operation. **Do not flip this order back**, and do not "fix" the duplicate by
retracting.

Crash residue was ruled release-blocking while the capture came first, and is
closed by the same reorder: with the destination published before the source is
captured, a hidden temp is always a DUPLICATE of content that also sits at a
normal pathname, never the only copy (`CrashDurabilityTests` asserts exactly
that, per kill point). So no journal, no startup recovery pass, and no sweeper
is needed — and a sweeper, if one is ever added for `AtomicFile`'s temps, is
safe for these too. That safety is a consequence of the ordering, not a
property of the temps: **flip the order back and a sweeper becomes capable of
deleting the last copy of a note.**

What remains constrained, and is NOT closed: the instant between a
directory-chain symlink check and the `link(2)` through it. The post-commit
`realpath` check catches the escape before the source is captured, so nothing
is lost and no success is reported — but a link containing note bytes can
briefly exist outside the vault and is deliberately left there rather than
unlinked. **Descriptor-relative `openat`/`linkat` does not close this**, which
is worth stating because it reads like the obvious fix: the demonstrated
attack MOVES the directory out of the vault and symlinks its old name, and a
handle opened before the move follows the directory to its new location. No
in-process design can prevent writing into a directory that was taken out from
under it; what is achievable is detection before the destructive step, which is
what is implemented. The residual disclosure is nil in practice — an actor who
can move a vault directory can already read the vault.

Also closed: **birth time is not preserved on the Linux CT, and nothing
here reads it.** `ob sync` restores mtime but not btime — the package ships
btime-setting binaries for darwin and win32 only, because Linux has no API
to set a file's creation time, so a synced note on CT 106 is born at
download time while its mtime stays correct. Verified 2026-08-12 during
deployment (birth 23:00:56 = the download, mtime 18:53:13 = the source
edit). Knapper never reads creation time on any surface: `read_file` and
`stat` report mtime, `list_files` filters on `mtimeAfter`/`mtimeBefore`,
and `VaultReadService`/`VaultFileLister`/`FileAgeSyncGate` all read
`LastWriteTimeUtc`. The sole `Created` in the codebase is a
`FileSystemWatcher` event kind, which is an event name, not a timestamp
read. Permanent, cosmetic, and outside every contract — re-opens only if a
tool ever starts exposing or filtering on creation time, which would mean
that tool reports a value that is wrong in production and right in dev.
