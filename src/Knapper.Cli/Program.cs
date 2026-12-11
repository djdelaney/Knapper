// knapper — the vault's admin binary. Four small commands, hand-dispatched
// (no CLI framework: nothing here needs option parsing beyond a count).
//
//   knapper git-init            init the vault repo + .gitignore (deliberate act; brief §10)
//   knapper commit              snapshot under the vault-wide commit lock (systemd timer runs this)
//   knapper status              one-screen operational summary
//   knapper doctor              config/dependency checks; exit 1 on any failure
//   knapper audit-tail [n]      last n audit entries (default 20)
//   knapper lint --accept       commit, then accept HEAD's findings as the lint baseline
//   knapper version             the build identity of THIS binary
//   knapper verify --url …      READ-ONLY checks against a DEPLOYED server
//
// Configuration: appsettings.json next to the binary (same schema as the MCP
// server's Vault/Sync sections) + environment variables (Vault__RootPath=…).
// `verify` is the exception: it is a pure client and reads no vault config,
// so it runs from anywhere that can reach the URL.

using Knapper.Core;
using Knapper.Core.Git;
using Knapper.Core.Locking;
using Knapper.Core.Mutation;
using Knapper.Core.Options;
using Knapper.Core.Query;
using Knapper.Core.Vault;
using Microsoft.Extensions.Configuration;

var configuration = new ConfigurationBuilder()
    .SetBasePath(AppContext.BaseDirectory)
    .AddJsonFile("appsettings.json", optional: true)
    .AddEnvironmentVariables()
    .Build();
var vaultOptions = configuration.GetSection(VaultOptions.SectionName).Get<VaultOptions>() ?? new VaultOptions();
var syncOptions = configuration.GetSection(SyncOptions.SectionName).Get<SyncOptions>() ?? new SyncOptions();
var conventionsOptions = configuration.GetSection(ConventionsOptions.SectionName).Get<ConventionsOptions>() ?? new ConventionsOptions();
var lintOptions = configuration.GetSection(LintOptions.SectionName).Get<LintOptions>() ?? new LintOptions();

try
{
    return args.FirstOrDefault() switch
    {
        "git-init" => GitInit(),
        "commit" => Commit(),
        "status" => Status(),
        "doctor" => Doctor(),
        "audit-tail" => AuditTail(args.Length > 1 && int.TryParse(args[1], out var n) ? n : 20),
        "lint" => Lint(args),
        "version" or "--version" or "-v" => Version(),
        "verify" => Knapper.Cli.Verify.Run(args),
        _ => Usage(),
    };
}
catch (KnapperException e)
{
    Console.Error.WriteLine($"[{e.Code}] {e.Message}");
    return 1;
}

int Usage()
{
    Console.Error.WriteLine(
        "usage: knapper <git-init|commit|status|doctor|audit-tail [n]|lint --accept|version|" +
        "verify --url <url> [--expect-version X.Y.Z] [--client-id ID]  (secrets: CF_ACCESS_CLIENT_SECRET env only)>");
    return 2;
}

// Bare string on stdout, nothing else: this is read by scripts (the runbook
// compares it against what the deployed server reports) as often as by people.
int Version()
{
    Console.WriteLine(BuildInfo.Version);
    return 0;
}

(VaultPathResolver Resolver, VaultLockManager Locks) Open()
{
    if (string.IsNullOrWhiteSpace(vaultOptions.RootPath))
        throw new KnapperException(VaultErrorCode.IoError, "Vault:RootPath is not configured");
    if (string.IsNullOrWhiteSpace(vaultOptions.LockDirectory))
        throw new KnapperException(VaultErrorCode.IoError, "Vault:LockDirectory is not configured");
    return (new VaultPathResolver(vaultOptions.RootPath), new VaultLockManager(vaultOptions.LockDirectory));
}

int GitInit()
{
    var (resolver, locks) = Open();
    new GitCommitJob(resolver, locks).Init();
    Console.WriteLine($"initialized git repository in {resolver.Root} with the standard .gitignore");
    Console.WriteLine("REMINDER (brief §10): local-only — NO remote until the credential sweep closes; " +
                      "PBS backups are now the only protection for vault history.");
    return 0;
}

int Commit()
{
    var (resolver, locks) = Open();
    var outcome = new GitCommitJob(resolver, locks).Commit(
        TimeSpan.FromMilliseconds(vaultOptions.LockTimeoutMs),
        vaultOptions.CommitStampPath);
    Console.WriteLine(outcome.Committed ? $"committed {outcome.CommitSha}: {outcome.Message}" : outcome.Message);
    return 0;
}

// Accepting a baseline is the ONE way it moves (proposal §5): no run ever
// advances it, because a run that absorbed its own findings would report each
// exactly once and forgive it forever after. It commits first so the baseline
// is the vault as it stands now, not as it stood at the last timer tick —
// otherwise edits since then would stay "new" after the operator accepted
// them, and the operator would not know why.
int Lint(string[] args)
{
    if (args.Length != 2 || args[1] != "--accept")
    {
        Console.Error.WriteLine(
            "usage: knapper lint --accept   (commit, then accept HEAD's findings as the lint baseline). " +
            "Reporting from the CLI arrives with the monitor timer; agents lint through vault_lint.");
        return 2;
    }
    var (resolver, locks) = Open();
    if (string.IsNullOrWhiteSpace(lintOptions.BaselinePath))
    {
        throw new KnapperException(VaultErrorCode.InvalidArgument,
            "Lint:BaselinePath is not configured — set it (outside the vault, e.g. /var/lib/knapper/lint-baseline.json) " +
            "for both this CLI and the server");
    }
    if (LintBaselineStore.ValidatePath(lintOptions.BaselinePath, resolver.Root) is { } pathError)
        throw new KnapperException(VaultErrorCode.InvalidArgument, pathError);

    var commit = new GitCommitJob(resolver, locks).Commit(
        TimeSpan.FromMilliseconds(vaultOptions.LockTimeoutMs),
        vaultOptions.CommitStampPath);
    Console.WriteLine(commit.Committed ? $"committed {commit.CommitSha}: {commit.Message}" : $"commit: {commit.Message}");

    var accepted = LintService(resolver).Accept(DateTimeOffset.UtcNow);
    Console.WriteLine($"accepted {accepted.Commit} as the lint baseline " +
                      (accepted.PreviousCommit is { } previous ? $"(replacing {previous})" : "(the first one)"));
    Console.WriteLine($"{accepted.AcceptedFindings} finding(s) are now the accepted backlog" +
                      (accepted.ByCheck.Count == 0
                          ? ""
                          : ": " + string.Join(", ", accepted.ByCheck.OrderBy(c => c.Key, StringComparer.Ordinal)
                              .Select(c => $"{c.Key} {c.Value}"))));
    if (accepted.UnexaminedFiles.Count > 0)
    {
        Console.WriteLine($"warn  {accepted.UnexaminedFiles.Count} note(s) could not be examined at this commit, so " +
                          "their findings are not in the baseline and will report as new once readable:");
        foreach (var f in accepted.UnexaminedFiles.Take(20))
            Console.WriteLine($"      {f}");
    }
    if (accepted.NotInCommit.Count > 0)
    {
        Console.WriteLine($"warn  {accepted.NotInCommit.Count} visible file(s) are not in {accepted.Commit} (gitignored, " +
                          "or created since the commit). No baseline can hold them: findings IN them, and links they " +
                          "make ambiguous, will report as new after every accept. Un-ignore them to accept them:");
        foreach (var f in accepted.NotInCommit.Take(20))
            Console.WriteLine($"      {f}");
    }
    Console.WriteLine("vault_lint now reports only findings absent from this baseline (all=true shows the backlog). " +
                      "Nothing advances it but this command.");
    return 0;
}

VaultLintService LintService(VaultPathResolver resolver)
{
    var archived = new ArchivedPrefixes(vaultOptions.ArchivedPrefixes);
    var generation = new Knapper.Core.Generation.VaultGenerationCounter();
    return new VaultLintService(
        resolver,
        new VaultFileLister(resolver, generation, vaultOptions, archived),
        new VaultReadService(resolver, vaultOptions, generation),
        generation,
        vaultOptions,
        archived,
        new LintBaselineStore(lintOptions.BaselinePath));
}

int Status()
{
    var (resolver, locks) = Open();
    var job = new GitCommitJob(resolver, locks);
    // Bounded like every other vault walk, and "could not tell" is not
    // "none": a status line reading `conflicts: none` off a walk that never
    // finished is the one answer this command must never give.
    IReadOnlyList<string>? conflicts;
    string? conflictScanError = null;
    try
    {
        conflicts = new ConflictDetector(resolver).ScanAll();
    }
    catch (Exception e) when (e is IOException or UnauthorizedAccessException or TimeoutException)
    {
        conflicts = null;
        conflictScanError = e.Message;
    }
    Console.WriteLine($"vault:      {resolver.Root}");
    Console.WriteLine($"locks:      {vaultOptions.LockDirectory}");
    Console.WriteLine($"audit:      {vaultOptions.AuditLogPath}");
    Console.WriteLine($"conflicts:  {(conflicts is null
        ? $"UNKNOWN — the walk could not complete: {conflictScanError}"
        : conflicts.Count == 0 ? "none" : string.Join(", ", conflicts))}");
    Console.WriteLine($"git:        {(job.RepoExists ? $"repo present, last commit {Describe(job.LastCommitAgeSeconds())}" : "NO repo (knapper git-init)")}");
    Console.WriteLine($"lint:       {DescribeBaseline()}");
    Console.WriteLine($"sync gate:  {syncOptions.Mode}" + (string.Equals(syncOptions.Mode, "heartbeat", StringComparison.OrdinalIgnoreCase)
        ? string.IsNullOrWhiteSpace(syncOptions.HeartbeatPath)
            ? " — NO heartbeat path configured (mutations would be blocked; set Sync__HeartbeatPath)"
            : $" — heartbeat {Describe(new FileAgeSyncGate(syncOptions).HeartbeatAgeSeconds())} (max {syncOptions.MaxAgeSeconds}s)"
        : " (mutations NOT gated — dev only)"));
    return conflicts is { Count: 0 } ? 0 : 1;

    static string Describe(double? ageSeconds) =>
        ageSeconds is { } age ? $"{age:F0}s ago" : "never/missing";

    string DescribeBaseline()
    {
        if (string.IsNullOrWhiteSpace(lintOptions.BaselinePath))
            return "no baseline (Lint:BaselinePath unset) — vault_lint reports every finding";
        try
        {
            return new LintBaselineStore(lintOptions.BaselinePath).Read() is { } baseline
                ? $"baseline {baseline.Commit} accepted {baseline.AcceptedAt:yyyy-MM-dd HH:mm}Z"
                : "no baseline accepted yet (knapper lint --accept) — vault_lint reports every finding";
        }
        catch (KnapperException e)
        {
            return $"UNUSABLE — {e.Message} [{lintOptions.BaselinePath}]";
        }
    }
}

int Doctor()
{
    var failures = 0;
    Check("Vault:RootPath configured and exists",
        () => !string.IsNullOrWhiteSpace(vaultOptions.RootPath) && Directory.Exists(vaultOptions.RootPath));
    Check("Vault:LockDirectory configured, outside the vault",
        () => !string.IsNullOrWhiteSpace(vaultOptions.LockDirectory)
              && !PathContainment.IsInsideOrEqual(vaultOptions.LockDirectory, vaultOptions.RootPath));
    Check("Vault:AuditLogPath configured, outside the vault",
        () => !string.IsNullOrWhiteSpace(vaultOptions.AuditLogPath)
              && !PathContainment.IsInsideOrEqual(vaultOptions.AuditLogPath, vaultOptions.RootPath));
    // WARN, not FAIL: nothing is broken, but nothing else would ever say it.
    // AuditLog creates the file 0600, and UnixCreateMode applies at CREATION
    // only — so a wider mode means the file was made out-of-band (an operator
    // pre-creating it with a default umask of 022 is the observed case,
    // §8b's "fresh audit log", 2026-08-16) and the server has been appending
    // to it ever since. Audit lines carry vault-relative paths and the calling
    // client's identity. metrics.json is deliberately world-readable — the
    // monitor runs as another user and reads it — so the two files are NOT
    // the same posture and this check is only about the audit log.
    if (!string.IsNullOrWhiteSpace(vaultOptions.AuditLogPath) && File.Exists(vaultOptions.AuditLogPath))
    {
        const UnixFileMode Wider = UnixFileMode.GroupRead | UnixFileMode.GroupWrite
            | UnixFileMode.OtherRead | UnixFileMode.OtherWrite;
        var mode = File.GetUnixFileMode(vaultOptions.AuditLogPath);
        if ((mode & Wider) != 0)
        {
            Console.WriteLine(
                $"warn  audit log is readable beyond its owner ({mode}) — Knapper creates it 0600, so this " +
                "file was created out-of-band and kept its creator's umask; `chmod 600 " +
                $"{vaultOptions.AuditLogPath}`");
        }
    }
    Check("vault filesystem is case-SENSITIVE (hard production requirement)",
        () => !string.IsNullOrWhiteSpace(vaultOptions.RootPath)
              && Directory.Exists(vaultOptions.RootPath)
              && !CaseSensitivityProbe.IsCaseInsensitive(vaultOptions.RootPath));
    // The configured prefixes are in the LABEL, like ripgrep's version and
    // resolved path, and for the same reason: the quiet failure here is an
    // operator who set the env var, did not restart, and believes an archive
    // is protected that is not. Reading the setting back off the running
    // configuration is the only thing that answers that, and a bare "ok" would
    // not — this must PRINT what it parsed, including "none".
    {
        var archivedLabel = "none";
        try
        {
            var parsed = new ArchivedPrefixes(vaultOptions.ArchivedPrefixes);
            if (parsed.Any)
                archivedLabel = string.Join(", ", parsed.Prefixes);
        }
        catch (KnapperException e)
        {
            archivedLabel = $"INVALID — {e.Message}";
        }
        Check($"Vault:ArchivedPrefixes parses ({archivedLabel})",
            () => !archivedLabel.StartsWith("INVALID", StringComparison.Ordinal));
    }
    // Printed for the reason the archived prefixes are: the quiet failure is
    // an operator who set Conventions__* and did not restart, and believes
    // agents are being told (and checked against) rules they are not. The
    // default states nothing, so "none" is a real answer, not an error.
    {
        var parts = new List<string>();
        if (conventionsOptions.WikilinksOnly)
            parts.Add("wikilinks-only");
        if (conventionsOptions.NoNewFrontmatter)
            parts.Add("no-new-frontmatter");
        if (conventionsOptions.NoNewTags)
            parts.Add("no-new-tags");
        if (!string.IsNullOrWhiteSpace(conventionsOptions.Style))
            parts.Add("style text");
        if (!string.IsNullOrWhiteSpace(conventionsOptions.NewNoteFolder))
            parts.Add($"new notes in {conventionsOptions.NewNoteFolder.Trim().Trim('/')}/");
        var problems = conventionsOptions.Validate();
        var label = problems.Count > 0
            ? "INVALID — " + string.Join("; ", problems)
            : parts.Count == 0 ? "none" : string.Join(", ", parts);
        Check($"Conventions parse ({label})", () => problems.Count == 0);
    }
    {
        // The SAME validator startup runs, so doctor and the server can never
        // disagree about a coherent transfer configuration (transfer-grants §10).
        var transfer = configuration.GetSection(TransferOptions.SectionName).Get<TransferOptions>() ?? new TransferOptions();
        var download = configuration.GetSection(DownloadOptions.SectionName).Get<DownloadOptions>() ?? new DownloadOptions();
        var upload = configuration.GetSection(UploadOptions.SectionName).Get<UploadOptions>() ?? new UploadOptions();
        var mcp = configuration.GetSection(McpOptions.SectionName).Get<McpOptions>() ?? new McpOptions();
        var problems = Knapper.Core.Transfer.TransferConfiguration.Validate(transfer, download, upload, mcp, syncOptions.MaxFileBytes);
        var state = download.Enabled
            ? $"downloads ON, {download.AllowedPrefixes.Count(p => !string.IsNullOrWhiteSpace(p))} allowed prefix(es)"
            : "downloads off";
        var uploadState = upload.Enabled
            ? $"uploads ON ({(upload.AllowReplace ? "replace allowed" : "create only")})"
            : "uploads off";
        var label = problems.Count > 0 ? "INVALID — " + string.Join(" ", problems) : state + ", " + uploadState;
        Check($"Transfer configuration coherent ({label})", () => problems.Count == 0);
    }
    {
        // The posture, stated so an operator sees it without reading a
        // startup log — AND the server's own refusal, from the one definition
        // both share (IngressConfiguration). Restating it here let doctor
        // print "ok Ingress" over an Access block with no audience, and over
        // a public AllowedHosts entry with Access off, both of which the
        // server refuses to start on (security review 2026-11-24).
        var mcp = configuration.GetSection(McpOptions.SectionName).Get<McpOptions>() ?? new McpOptions();
        var loopbackBind = System.Net.IPAddress.TryParse(mcp.BindAddress, out var bind) && System.Net.IPAddress.IsLoopback(bind);
        var label = mcp.Access.Enabled
            ? "Access ENABLED" + (!mcp.Access.AllowLoopback
                ? "; no loopback exemption"
                : mcp.Access.AllowLoopbackMcp
                    ? "; loopback callers exempt INCLUDING the MCP endpoint — no other reverse proxy may front this port"
                    : "; loopback exempt on /health and /up only")
            : mcp.Access.AllowPublicHostsWithoutAccess
                ? "Access DISABLED with AllowPublicHostsWithoutAccess — test rigs only, never production"
                : loopbackBind
                    ? "Access DISABLED, loopback bind — dev only: every local process is the vault owner"
                    : $"Access DISABLED on non-loopback bind {mcp.BindAddress} — the server refuses to start";
        var refusal = IngressConfiguration.StartupError(mcp);
        Check(refusal is null ? $"Ingress ({label})" : $"Ingress (the server REFUSES TO START: {refusal})",
            () => refusal is null
                && (mcp.Access.Enabled || (loopbackBind && !mcp.Access.AllowPublicHostsWithoutAccess)));
    }
    Check($"Vault:HealthScanBudgetMs within {VaultOptions.MinHealthScanBudgetMs}–{VaultOptions.MaxHealthScanBudgetMs} ({vaultOptions.HealthScanBudgetMs} ms)",
        () => VaultOptions.ValidateHealthScanBudget(vaultOptions.HealthScanBudgetMs) is null);
    Check("Vault:CommitStampPath outside the vault (or unset)",
        () => string.IsNullOrWhiteSpace(vaultOptions.CommitStampPath)
              || !PathContainment.IsInsideOrEqual(vaultOptions.CommitStampPath, vaultOptions.RootPath));
    {
        var dpKeys = configuration[$"{McpOptions.SectionName}:{nameof(McpOptions.DataProtectionKeysPath)}"];
        Check("Mcp:DataProtectionKeysPath absolute and outside the vault (or unset)",
            () => string.IsNullOrWhiteSpace(dpKeys)
                  || (Path.IsPathRooted(dpKeys) && !PathContainment.IsInsideOrEqual(dpKeys, vaultOptions.RootPath)));
    }
    Check("Lint:BaselinePath absolute and outside the vault (or unset)",
        () => string.IsNullOrWhiteSpace(vaultOptions.RootPath)
              || LintBaselineStore.ValidatePath(lintOptions.BaselinePath, vaultOptions.RootPath) is null);
    // An accepted baseline that no longer resolves fails every default
    // vault_lint call, loudly — this is where the operator finds out why
    // BEFORE an agent does. Absent is fine: it means "no baseline yet".
    if (!string.IsNullOrWhiteSpace(lintOptions.BaselinePath) && !string.IsNullOrWhiteSpace(vaultOptions.RootPath)
        && Directory.Exists(vaultOptions.RootPath))
    {
        LintBaseline? baseline = null;
        string? unreadable = null;
        try
        {
            baseline = new LintBaselineStore(lintOptions.BaselinePath).Read();
        }
        catch (KnapperException e)
        {
            unreadable = e.Message;
        }
        if (unreadable is not null)
            Check("lint baseline record is usable", () => throw new InvalidOperationException(unreadable));
        else if (baseline is not null)
        {
            Check($"lint baseline commit {baseline.Commit} is in the vault repository",
                () => new Knapper.Core.Git.GitTreeReader(new VaultPathResolver(vaultOptions.RootPath).Root).CommitExists(baseline.Commit));
        }
    }
    Check("Vault:MetricsPath outside the vault (or unset)",
        () => string.IsNullOrWhiteSpace(vaultOptions.MetricsPath)
              || !PathContainment.IsInsideOrEqual(vaultOptions.MetricsPath, vaultOptions.RootPath));
    // The DETECTED version AND the resolved path are in the label, not just in
    // the failure message: a wrong rg is then caught by reading doctor's
    // output, instead of by someone remembering why the version matters.
    // Probed BEFORE the check so both can go in the label:
    // on a pass, `doctor` then names the rg it actually found, and a wrong
    // build is caught by reading the output rather than by remembering that
    // the version matters at all. On a failure the label says where it looked,
    // because the PATH doctor inherits from the operator's shell is not the
    // PATH systemd gives the service — see RipgrepVersion.Probe.
    var probe = RipgrepVersion.Read(vaultOptions.RipgrepPath);
    var firstLine = probe.Output?.Split('\n')[0].Trim() ?? "not found";
    Check($"ripgrep runs and is {RipgrepVersion.MinimumMajor}+ " +
          $"({vaultOptions.RipgrepPath} → {RipgrepVersion.Describe(vaultOptions.RipgrepPath, probe)})", () =>
    {
        // Thrown, not returned false: Check appends the message, and WHICH rg
        // was found is the whole diagnosis — "too old" without a version sends
        // the operator back to the shell to find out.
        if (probe.Error is { } probeError)
            throw new InvalidOperationException(probeError);
        var version = probe.Output!;
        if (RipgrepVersion.ParseMajor(version) is not { } major)
            throw new InvalidOperationException($"unrecognized `rg --version` output: '{firstLine}'");
        if (major < RipgrepVersion.MinimumMajor)
            throw new InvalidOperationException(
                $"found '{firstLine}', need {RipgrepVersion.MinimumMajor}+ — rg 14 reports \"searches\": 0 " +
                "for a query with no matches, which empties the scannedFiles evidence behind every " +
                "\"no match\" answer, and rg 15 lets a glob character class match '/', so vault_search " +
                "and vault_files disagree about what a glob means. Install the pinned release build " +
                "(runbook §3); Debian's apt package is still 14.x.");
        return true;
    });
    Check("git repo is LOCAL-ONLY — no remote (brief §10, hard prohibition)", () =>
        string.IsNullOrWhiteSpace(vaultOptions.RootPath)
        || string.IsNullOrWhiteSpace(vaultOptions.LockDirectory)
        || !Directory.Exists(Path.Combine(vaultOptions.RootPath, ".git"))
        || !new GitCommitJob(
                new VaultPathResolver(vaultOptions.RootPath),
                new VaultLockManager(vaultOptions.LockDirectory)).HasRemote());
    Check("git runs", () =>
    {
        var psi = new System.Diagnostics.ProcessStartInfo { FileName = "git", RedirectStandardOutput = true };
        psi.ArgumentList.Add("--version");
        using var p = System.Diagnostics.Process.Start(psi);
        p!.WaitForExit(5000);
        return p.ExitCode == 0;
    });
    // The server's own gate, built and ASKED the way a mutation asks it — not
    // a restatement. `age <= max` here passed a heartbeat stamped in the
    // FUTURE (a restored CT, a stepped clock) that the gate blocks every
    // mutation on, and a case-sensitive mode compare read `Heartbeat` as open
    // (security review 2026-11-24).
    {
        ISyncGate? gate = null;
        Check($"Sync:Mode is 'open' or 'heartbeat' ({syncOptions.Mode})", () =>
        {
            gate = SyncGates.Create(syncOptions);
            return true;
        });
        if (gate is FileAgeSyncGate)
        {
            Check($"sync heartbeat fresh (<{syncOptions.MaxAgeSeconds}s old, not in the future; {syncOptions.HeartbeatPath})", () =>
            {
                gate.AssertMutationsAllowed();
                return true;
            });
        }
        else if (gate is not null)
        {
            Console.WriteLine("warn  sync gate is OPEN — dev only; production sets Sync:Mode=heartbeat");
        }
    }
    // WARN, not FAIL. doctor's failures stop a deployment, and an oversized
    // file blocks nothing: the rest of the vault syncs normally and no human
    // has to reconcile anything (unlike a conflict file). It still has to be
    // said out loud, because Sync will not — it logs the rejection and prints
    // "Fully synced" in the same millisecond, so the file is stranded with
    // every signal green. Same reasoning as /up carrying this as a warning
    // rather than a 503.
    if (!string.IsNullOrWhiteSpace(vaultOptions.RootPath) && Directory.Exists(vaultOptions.RootPath))
    {
        try
        {
            var oversized = OversizedFiles.Scan(vaultOptions.RootPath, syncOptions.MaxFileBytes,
                TimeSpan.FromMilliseconds(vaultOptions.HealthScanBudgetMs));
            if (oversized.Count > 0)
            {
                Console.WriteLine(
                    $"warn  {oversized.Count} file(s) exceed Sync:MaxFileBytes ({syncOptions.MaxFileBytes}) — " +
                    "Obsidian Sync will not carry these, and says nothing when it refuses them:");
                foreach (var f in oversized.Take(20))
                    Console.WriteLine($"      {f}");
                if (oversized.Count > 20)
                    Console.WriteLine($"      … and {oversized.Count - 20} more");
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or TimeoutException)
        {
            // "Could not tell" is not "none found". This is also the line an
            // operator is sent to when /up degrades with oversized.ok false:
            // /up says only THAT the scan is unusable, doctor says why.
            Console.WriteLine($"warn  could not scan for oversized files: {e.Message}");
        }
    }
    return failures == 0 ? 0 : 1;

    void Check(string what, Func<bool> probe)
    {
        bool ok;
        try
        {
            ok = probe();
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            ok = false;
            what += $" ({e.Message})";
        }
        Console.WriteLine($"{(ok ? "ok   " : "FAIL ")} {what}");
        if (!ok)
            failures++;
    }
}

int AuditTail(int count)
{
    if (string.IsNullOrWhiteSpace(vaultOptions.AuditLogPath) || !File.Exists(vaultOptions.AuditLogPath))
    {
        Console.WriteLine("no audit log");
        return 0;
    }
    foreach (var line in File.ReadLines(vaultOptions.AuditLogPath).TakeLast(count))
        Console.WriteLine(line);
    return 0;
}
