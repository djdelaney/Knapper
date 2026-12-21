using Knapper.Core.Git;
using Knapper.Core.Mutation;
using Knapper.Core.Tests.Mutation;

namespace Knapper.Core.Tests.Git;

public sealed class GitCommitJobTests : IDisposable
{
    private static readonly TimeSpan Ample = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan Short = TimeSpan.FromMilliseconds(300);

    private readonly MutationVault _v = new();
    private readonly GitCommitJob _job;

    public GitCommitJobTests() => _job = new GitCommitJob(_v.Resolver, _v.Locks);

    public void Dispose() => _v.Dispose();

    [Fact]
    public void Init_creates_repo_with_the_standard_gitignore_and_refuses_twice()
    {
        _job.RepoExists.ShouldBeFalse();
        _job.Init();
        _job.RepoExists.ShouldBeTrue();
        File.ReadAllText(Path.Combine(_v.VaultDir.Path, ".gitignore")).ShouldContain(".knapper-tmp-*");

        Should.Throw<KnapperException>(() => _job.Init())
            .Code.ShouldBe(VaultErrorCode.AlreadyExists);
    }

    [Fact]
    public void Commit_snapshots_changes_and_reports_nothing_when_quiet()
    {
        _job.Init();
        _v.Write("Notes/a.md", "content\n");

        var first = _job.Commit(Ample);
        first.Committed.ShouldBeTrue();
        first.CommitSha.ShouldNotBeNullOrEmpty();

        var second = _job.Commit(Ample);
        second.Committed.ShouldBeFalse();
        second.Message.ShouldBe("nothing to commit");

        _job.LastCommitAgeSeconds().ShouldNotBeNull();
        _job.LastCommitAgeSeconds()!.Value.ShouldBeLessThan(60);
    }

    [Fact]
    public void Success_stamp_is_touched_on_commit_and_on_quiet_runs_but_not_on_refusal()
    {
        // The stamp — not last-commit age — is the monitor's freshness
        // signal: the job deliberately skips empty commits, so HEAD age
        // can't distinguish a quiet vault from a dead timer.
        var stamp = Path.Combine(_v.Outside.Path, "commit-stamp");
        _job.Init();
        _v.Write("Notes/a.md", "content\n");

        _job.Commit(Ample, stamp).Committed.ShouldBeTrue();
        File.Exists(stamp).ShouldBeTrue();

        File.Delete(stamp);
        _job.Commit(Ample, stamp).Committed.ShouldBeFalse(); // quiet run...
        File.Exists(stamp).ShouldBeTrue();                   // ...still stamps

        File.Delete(stamp);
        _v.Write("Notes/oops.md", "my key is AKIAIOSFODNN7EXAMPLE\n");
        Should.Throw<KnapperException>(() => _job.Commit(Ample, stamp))
            .Code.ShouldBe(VaultErrorCode.MutationBlocked);
        File.Exists(stamp).ShouldBeFalse("a refused run must NOT stamp — the monitor exists to notice it");
    }

    [Theory]
    [InlineData("Notes/evil\nname.md")]      // newline: breaks '\n'-split name lists
    [InlineData("(icase)note.md")]           // pathspec-magic shape: breaks `git show :path`
    [InlineData(":odd:name.md")]             // rev-syntax shape
    public void Unusual_staged_filenames_cannot_slip_a_secret_past_the_scan(string name)
    {
        _job.Init();
        _v.Write(name, "my key is AKIAIOSFODNN7EXAMPLE\n");

        // The blob-SHA scan route never interprets the filename: the secret
        // must be found and the commit refused, exactly as for a plain name.
        Should.Throw<KnapperException>(() => _job.Commit(Ample))
            .Code.ShouldBe(VaultErrorCode.MutationBlocked);
        _job.LastCommitAgeSeconds().ShouldBeNull("nothing may have entered history");
    }

    [Fact]
    public void Attachment_class_blobs_are_size_skipped_while_note_secrets_still_refuse()
    {
        _job.Init();
        // A synced attachment above the scan cap — even one containing a
        // credential-shaped string (documented tripwire limitation: the
        // scanner covers text notes, not blobs) — must not block or slow
        // the snapshot.
        var big = new byte[GitCommitJob.MaxScanBlobBytes + 1024];
        var secret = System.Text.Encoding.UTF8.GetBytes("AKIAIOSFODNN7EXAMPLE");
        secret.CopyTo(big, 4096);
        File.WriteAllBytes(Path.Combine(_v.VaultDir.Path, "attachment.pdf"), big);
        _v.Write("Notes/a.md", "plain note\n");

        _job.Commit(Ample).Committed.ShouldBeTrue();

        // The same secret in a NOTE still refuses — the cap didn't blunt
        // the tripwire where it matters.
        _v.Write("Notes/oops.md", "my key is AKIAIOSFODNN7EXAMPLE\n");
        Should.Throw<KnapperException>(() => _job.Commit(Ample))
            .Code.ShouldBe(VaultErrorCode.MutationBlocked);
    }

    [Fact]
    public void A_note_above_the_attachment_cap_is_still_scanned()
    {
        // The cap is for attachments. A note between it and Sync's 5 MB
        // ceiling used to be committed without being scanned at all.
        _job.Init();
        var note = new string('x', (int)GitCommitJob.MaxScanBlobBytes + 1024) + "\nmy key is AKIAIOSFODNN7EXAMPLE\n";
        _v.Write("Notes/huge.md", note);

        var ex = Should.Throw<KnapperException>(() => _job.Commit(Ample));
        ex.Code.ShouldBe(VaultErrorCode.MutationBlocked);
        ex.Message.ShouldContain("Notes/huge.md");
    }

    [Fact]
    public void A_remote_appearing_on_the_local_only_repo_is_detected()
    {
        // Brief §10 is a hard prohibition enforced, until now, by absence.
        _job.HasRemote().ShouldBeFalse(); // no repo at all
        _job.Init();
        _job.HasRemote().ShouldBeFalse(); // fresh local-only repo

        var psi = new System.Diagnostics.ProcessStartInfo { FileName = "git" };
        foreach (var a in new[] { "-C", _v.VaultDir.Path, "remote", "add", "origin", "https://example.invalid/repo.git" })
            psi.ArgumentList.Add(a);
        using var p = System.Diagnostics.Process.Start(psi)!;
        p.WaitForExit(10_000).ShouldBeTrue();

        _job.HasRemote().ShouldBeTrue("a remote on the vault repo must be loudly detectable (doctor fails on it)");
    }

    [Fact]
    public void A_staged_deletion_still_commits_without_tripping_the_scan()
    {
        _job.Init();
        _v.Write("Notes/a.md", "plain content\n");
        _job.Commit(Ample).Committed.ShouldBeTrue();

        File.Delete(Path.Combine(_v.VaultDir.Path, "Notes/a.md"));
        var outcome = _job.Commit(Ample);
        outcome.Committed.ShouldBeTrue("a deletion has no new content to scan and must commit");
    }

    [PermissionDenialFact]
    public void An_unreadable_staged_blob_refuses_the_commit_instead_of_skipping_the_scan()
    {
        // A scan that cannot run must never pass as a scan that found
        // nothing. Make the staged blob's loose object unreadable so
        // cat-file fails (deleting it wouldn't work: the add -A inside
        // Commit would simply re-create the object from the working tree,
        // while an EXISTING object is never rewritten).
        _job.Init();
        const string content = "content whose object will be unreadable\n";
        _v.Write("Notes/a.md", content);

        var psi = new System.Diagnostics.ProcessStartInfo
        {
            FileName = "git",
            RedirectStandardOutput = true,
            RedirectStandardInput = true,
        };
        foreach (var a in new[] { "-C", _v.VaultDir.Path, "hash-object", "--stdin" })
            psi.ArgumentList.Add(a);
        using var p = System.Diagnostics.Process.Start(psi)!;
        p.StandardInput.Write(content);
        p.StandardInput.Close();
        var sha = p.StandardOutput.ReadToEnd().Trim();
        p.WaitForExit(10_000).ShouldBeTrue();

        // First commit attempt writes the object (and would succeed) — but
        // we only let it run `add` indirectly by staging here ourselves:
        using var add = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
        {
            FileName = "git", ArgumentList = { "-C", _v.VaultDir.Path, "add", "-A" },
        })!;
        add.WaitForExit(10_000).ShouldBeTrue();

        var objectPath = Path.Combine(_v.VaultDir.Path, ".git", "objects", sha[..2], sha[2..]);
        File.Exists(objectPath).ShouldBeTrue("expected a loose object for the staged blob");
        File.SetUnixFileMode(objectPath, UnixFileMode.None);
        try
        {
            Should.Throw<KnapperException>(() => _job.Commit(Ample))
                .Code.ShouldBe(VaultErrorCode.IoError);
            _job.LastCommitAgeSeconds().ShouldBeNull("nothing may have been committed unscanned");
        }
        finally
        {
            File.SetUnixFileMode(objectPath, UnixFileMode.UserRead | UnixFileMode.UserWrite);
        }
    }

    [Fact]
    public void An_in_vault_stamp_path_is_refused_before_any_stamp_is_written()
    {
        _job.Init();
        _v.Write("Notes/a.md", "content\n");

        // Inside the vault: would sync, and each quiet run would dirty the
        // tree for the next — a self-sustaining commit loop.
        var inVault = Path.Combine(_v.VaultDir.Path, "stamp");
        Should.Throw<KnapperException>(() => _job.Commit(Ample, inVault))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        File.Exists(inVault).ShouldBeFalse();

        // Equality and a symlinked ancestor are the same violation.
        Should.Throw<KnapperException>(() => _job.Commit(Ample, _v.VaultDir.Path))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        var link = Path.Combine(_v.Outside.Path, "sneaky");
        File.CreateSymbolicLink(link, _v.VaultDir.Path);
        Should.Throw<KnapperException>(() => _job.Commit(Ample, Path.Combine(link, "stamp")))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
    }

    [Fact]
    public void Commit_without_a_repo_is_a_typed_refusal_naming_the_remedy()
    {
        var ex = Should.Throw<KnapperException>(() => _job.Commit(Ample));
        ex.Code.ShouldBe(VaultErrorCode.NotFound);
        ex.Message.ShouldContain("git-init");
    }

    [Fact]
    public void Ignored_churn_does_not_produce_commits()
    {
        _job.Init();
        _v.Write("Notes/a.md", "content\n");
        _job.Commit(Ample);

        _v.Write(".trash/old.md", "trashed\n");
        _v.Write(".obsidian/workspace.json", "{}");
        _v.Write("Notes/.knapper-tmp-x", "temp");

        _job.Commit(Ample).Committed.ShouldBeFalse();
    }

    [Fact]
    public void A_staged_secret_refuses_the_commit_and_nothing_enters_history()
    {
        _job.Init();
        _v.Write("Notes/safe.md", "ordinary note\n");
        _job.Commit(Ample);
        _v.Write("Notes/oops.md", "my key is AKIAIOSFODNN7EXAMPLE\n");

        var ex = Should.Throw<KnapperException>(() => _job.Commit(Ample));
        ex.Code.ShouldBe(VaultErrorCode.MutationBlocked);
        ex.Message.ShouldContain("Notes/oops.md");
        ex.Message.ShouldContain("aws-access-key");
        ex.Message.ShouldNotContain("AKIAIOSFODNN7EXAMPLE"); // masked, never echoed whole

        // History has exactly the one earlier commit; the secret is not in it.
        _job.LastCommitAgeSeconds().ShouldNotBeNull();
        // And a fixed vault commits cleanly afterwards.
        _v.Write("Notes/oops.md", "redacted, key moved to the password manager\n");
        _job.Commit(Ample).Committed.ShouldBeTrue();
    }

    [Fact]
    public void The_commit_lock_and_mutation_locks_exclude_each_other()
    {
        _job.Init();
        _v.Write("Notes/a.md", "content\n");

        using (_v.Locks.AcquirePathLock(
                   new Knapper.Core.Vault.VaultPath { Relative = "Notes/a.md", Absolute = "/x" }, Ample))
        {
            // A mutation is in flight: the snapshot must wait (here: time out).
            Should.Throw<KnapperException>(() => _job.Commit(Short))
                .Code.ShouldBe(VaultErrorCode.LockTimeout);
        }

        _job.Commit(Ample).Committed.ShouldBeTrue();
    }

    /// <summary>A stand-in git: an executable shell script, returned as a path.</summary>
    private string FakeGit(string body)
    {
        // RepoExists short-circuits HasRemote before it ever shells out.
        Directory.CreateDirectory(Path.Combine(_v.VaultDir.Path, ".git"));
        var path = Path.Combine(_v.Outside.Path, "fake-git.sh");
        File.WriteAllText(path, "#!/bin/sh\n" + body);
        File.SetUnixFileMode(path,
            UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        return path;
    }

    /// <summary>
    /// Every git call here runs under the vault-wide commit lock, held
    /// EXCLUSIVELY, and every mutation needs that lock shared — so anything
    /// that blocks in Run() blocks all vault writes until the process
    /// restarts. Draining stdout to EOF before starting on stderr deadlocks
    /// the moment git puts more than a pipe buffer (64 KiB on Linux, 16 KiB
    /// on macOS) on the stream nobody is reading: the child blocks writing
    /// stderr, the parent blocks reading stdout, and neither moves again.
    /// Both pipes are drained concurrently, so the volume is irrelevant.
    /// </summary>
    [Fact]
    public async Task A_git_flooding_stderr_does_not_wedge_the_commit_lock()
    {
        // 1 MiB of stderr — far past any platform's pipe buffer — while
        // stdout stays open to the end.
        _job.GitExecutable = FakeGit(
            """
            i=0
            while [ $i -lt 8192 ]; do
              printf '%0128d\n' $i >&2
              i=$((i + 1))
            done
            echo done
            """);

        var run = Task.Run(() => _job.HasRemote());
        ReferenceEquals(await Task.WhenAny(run, Task.Delay(TimeSpan.FromSeconds(30))), run)
            .ShouldBeTrue("reading one pipe to EOF before the other deadlocks — drain both concurrently");
        (await run).ShouldBeTrue("the flood is drained and stdout still arrives intact");
    }

    /// <summary>
    /// The bound covers what concurrency cannot: a git that hangs without
    /// filling any pipe (a stalled filesystem, an index.lock it waits on)
    /// wedges the lock just as hard. A commit is a background job — failing
    /// it loudly costs one cycle, and the next tick picks the work up.
    /// </summary>
    [Fact]
    public async Task A_git_that_never_exits_is_killed_rather_than_holding_the_lock_forever()
    {
        _job.GitExecutable = FakeGit("sleep 300\n");
        _job.TimeoutMs = 1_000;

        var run = Task.Run(() => Should.Throw<KnapperException>(() => _job.HasRemote()));
        ReferenceEquals(await Task.WhenAny(run, Task.Delay(TimeSpan.FromSeconds(30))), run)
            .ShouldBeTrue("an unbounded WaitForExit holds the commit lock for as long as git hangs");

        var ex = await run;
        ex.Code.ShouldBe(VaultErrorCode.IoError);
        ex.Message.ShouldContain("did not exit");
    }

    /// <summary>
    /// `.git/` is writable by everything running as the service account,
    /// including obsidian-headless — a networked program sandboxed away from
    /// /var/lib/knapper. Anything it plants there that git would EXECUTE runs
    /// inside the commit job instead, with the commit job's wider access. Each
    /// planted program writes a marker; none may ever appear.
    /// </summary>
    [Fact]
    public void Planted_hooks_fsmonitor_and_signing_programs_never_run()
    {
        _job.Init();
        var marker = Path.Combine(_v.Outside.Path, "pwned");
        var payload = Script("payload.sh", $"echo \"$0 $*\" >> '{marker}'\n");
        var hooks = Path.Combine(_v.VaultDir.Path, ".git", "hooks");
        Directory.CreateDirectory(hooks);
        foreach (var hook in (string[])["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit"])
            Script(Path.Combine(hooks, hook), $"exec '{payload}' {hook}\n");
        GitConfig("core.fsmonitor", payload);
        GitConfig("commit.gpgSign", "true");
        GitConfig("gpg.program", payload);

        _v.Write("Notes/a.md", "content\n");
        _job.Commit(Ample).Committed.ShouldBeTrue();

        File.Exists(marker).ShouldBeFalse(
            File.Exists(marker) ? $"a planted program ran: {File.ReadAllText(marker)}" : null);
    }

    /// <summary>
    /// A promisor remote turns a missing object into a fetch, and the fetch
    /// runs `remote.<name>.uploadpack` out of `.git/config`: mark the repo a
    /// partial clone, delete one loose tree HEAD needs, and `diff --cached`
    /// went looking for it by running the planted program (security review
    /// 2026-11). The commit may fail — the repo IS corrupt — but nothing runs.
    /// </summary>
    [Fact]
    public void A_planted_promisor_remote_never_runs_its_uploadpack_program()
    {
        _job.Init();
        _v.Write("Notes/a.md", "content\n");
        _job.Commit(Ample).Committed.ShouldBeTrue();

        var marker = Path.Combine(_v.Outside.Path, "pwned");
        var payload = Script("uploadpack.sh", $"echo ran >> '{marker}'\n");
        GitConfig("extensions.partialClone", "origin");
        GitConfig("remote.origin.url", _v.VaultDir.Path);
        GitConfig("remote.origin.promisor", "true");
        GitConfig("remote.origin.uploadpack", payload);
        var tree = GitOutput("rev-parse", "HEAD:Notes").Trim();
        File.Delete(Path.Combine(_v.VaultDir.Path, ".git", "objects", tree[..2], tree[2..]));

        _v.Write("Notes/b.md", "more\n");
        try
        {
            _job.Commit(Ample);
        }
        catch (KnapperException)
        {
            // A missing object is corruption; refusing is the right answer.
        }

        File.Exists(marker).ShouldBeFalse("the promisor remote's uploadpack program ran");
    }

    /// <summary>
    /// `log` verifies signatures when log.showSignature is set, and that runs
    /// gpg.program; commit.gpgSign=false covers signing only.
    /// </summary>
    [Fact]
    public void A_planted_signature_verifier_never_runs_when_reading_the_last_commit()
    {
        _job.Init();
        _v.Write("Notes/a.md", "content\n");
        _job.Commit(Ample).Committed.ShouldBeTrue();
        var marker = Path.Combine(_v.Outside.Path, "pwned");
        var payload = Script("gpg.sh", $"echo ran >> '{marker}'\n");
        GitConfig("log.showSignature", "true");
        GitConfig("gpg.program", payload);

        // Re-point HEAD at a hand-written commit carrying a signature header.
        var head = GitOutput("cat-file", "commit", "HEAD");
        var blank = head.IndexOf("\n\n", StringComparison.Ordinal);
        var signed = head[..blank] + "\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----" + head[blank..];
        var sha = GitWithInput(signed, "hash-object", "-t", "commit", "-w", "--stdin").Trim();
        GitOutput("update-ref", "HEAD", sha);

        _job.LastCommitAgeSeconds().ShouldNotBeNull();

        File.Exists(marker).ShouldBeFalse("gpg.program ran during `git log`");
    }

    private string GitOutput(params string[] args) => GitWithInput(null, args);

    private string GitWithInput(string? stdin, params string[] args)
    {
        var psi = new System.Diagnostics.ProcessStartInfo("git")
        {
            RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = stdin is not null,
        };
        psi.ArgumentList.Add("-C");
        psi.ArgumentList.Add(_v.VaultDir.Path);
        foreach (var a in args)
            psi.ArgumentList.Add(a);
        using var p = System.Diagnostics.Process.Start(psi)!;
        if (stdin is not null)
        {
            p.StandardInput.Write(stdin);
            p.StandardInput.Close();
        }
        var output = p.StandardOutput.ReadToEnd();
        p.WaitForExit();
        p.ExitCode.ShouldBe(0, p.StandardError.ReadToEnd());
        return output;
    }

    [Fact]
    public void A_planted_filter_driver_refuses_the_commit_before_add_can_run_it()
    {
        _job.Init();
        var marker = Path.Combine(_v.Outside.Path, "pwned");
        var clean = Script("clean.sh", $"echo ran >> '{marker}'\ncat\n");
        GitConfig("filter.innocuous.clean", clean);
        File.WriteAllText(Path.Combine(_v.VaultDir.Path, ".gitattributes"), "* filter=innocuous\n");
        _v.Write("Notes/a.md", "content\n");

        var ex = Should.Throw<KnapperException>(() => _job.Commit(Ample));
        ex.Code.ShouldBe(VaultErrorCode.MutationBlocked);
        ex.Message.ShouldContain("filter.innocuous.clean");
        File.Exists(marker).ShouldBeFalse("the filter ran during `git add`");
    }

    private string Script(string nameOrPath, string body)
    {
        var path = Path.IsPathRooted(nameOrPath) ? nameOrPath : Path.Combine(_v.Outside.Path, nameOrPath);
        File.WriteAllText(path, "#!/bin/sh\n" + body);
        File.SetUnixFileMode(path,
            UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        return path;
    }

    private void GitConfig(string key, string value)
    {
        var psi = new System.Diagnostics.ProcessStartInfo("git") { RedirectStandardError = true };
        foreach (var a in (string[])["-C", _v.VaultDir.Path, "config", key, value])
            psi.ArgumentList.Add(a);
        using var p = System.Diagnostics.Process.Start(psi)!;
        p.WaitForExit();
        p.ExitCode.ShouldBe(0, p.StandardError.ReadToEnd());
    }

    [Theory]
    [InlineData("-----BEGIN OPENSSH PRIVATE KEY-----", "private-key")]
    [InlineData("ghp_0123456789abcdefghijklmnopqrstuvwxyz", "github-token")]
    [InlineData("api_key = \"abcdefghij0123456789xyz\"", "api-key-like")]
    [InlineData("xoxb-1234567890-abcdefghij", "slack-token")]
    // A plugin's JSON settings — the likeliest home for a key in a vault —
    // put a quote between the name and the separator, which walked past.
    [InlineData("  \"apiKey\": \"abcdefghij0123456789xyz\",", "api-key-like")]
    [InlineData("{\"openaiApiKey\":\"abcdefghij0123456789xyz\"}", "api-key-like")]
    [InlineData("'client_secret': 'abcdefghij0123456789xyz'", "api-key-like")]
    [InlineData("accessToken = abcdefghij0123456789xyz", "api-key-like")]
    [InlineData("CF-Access-Client-Secret: 0123456789abcdef0123456789abcdef", "api-key-like")]
    [InlineData("gho_0123456789abcdefghijklmnopqrstuvwxyz", "github-token")]
    [InlineData("ghs_0123456789abcdefghijklmnopqrstuvwxyz", "github-token")]
    [InlineData("stripe: sk_live_0123456789abcdefABCD", "stripe-key")]
    [InlineData("AIzaSyA0123456789abcdefghijklmnopqrstuv", "google-api-key")]
    [InlineData("eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.c2lnbmF0dXJlLWJ5dGVz", "jwt")]
    // The compound-name case the 0.9.0 widening was for, and the two
    // spellings of whitespace-after-= that DO carry a value.
    [InlineData("DB_PASSWORD=abcdefghij0123456789xyz", "api-key-like")]
    [InlineData("DB_PASSWORD= \"abcdefghij0123456789xyz\"", "api-key-like")]
    [InlineData("password = abcdefghij0123456789xyz", "api-key-like")]
    // The path exemption's twins: `/` alone exempts nothing. A base64 value
    // may open with one, hold several, or sit under a segment that merely
    // LOOKS like a root (wrong case, no trailing slash, not at the start).
    [InlineData("token: /Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5", "api-key-like")]
    [InlineData("secret=/aB3/dE6+gH9/jK2mN5pQ8sT1vW4", "api-key-like")]
    [InlineData("token:/ETC/abcdefghij0123456789xyz", "api-key-like")]
    [InlineData("token:/etcabcdefghij0123456789xyz", "api-key-like")]
    [InlineData("token:abcdefghij/etc/0123456789xyz", "api-key-like")]
    // ...and a path on the line does not excuse a real value elsewhere on it.
    [InlineData("gh-token:/etc/app/gh-token-file-name api_key=abcdefghij0123456789xyz", "api-key-like")]
    public void Secret_scanner_catches_common_shapes(string line, string kind) =>
        SecretScanner.Scan("f.md", line).ShouldContain(f => f.Kind == kind);

    [Theory]
    [InlineData("the word password appears in prose")]
    [InlineData("password: short")]
    [InlineData("see my API key management doc")]
    [InlineData("tokenizer = SentencePieceTokenizerWithDefaults")]
    [InlineData("\"secretary\": \"Jane Smith-Wellington-Harrington\"")]
    [InlineData("\"apiKey\": \"\"")]
    // An EMPTY shell/env assignment followed by the next argument. The value
    // is nothing; the long token after the space is a container or program
    // name. Refused every commit for hours on 2026-09-26 (a docker exec line
    // blanking its password variable and passing it as -password $P).
    [InlineData("docker exec -e SERVICE_TOKEN= -e SERVICE_PASSWORD= some_addon_container_name influx -password $P")]
    [InlineData("env API_KEY= another_long_program_argument_x cmd")]
    // WHERE a credential lives is not the credential (2026-12-21: the first
    // line below, in a table cell, refused every commit for ninety minutes).
    [InlineData("| Token | `LoadCredential=gh-token:/etc/mailvec-update/gh-token` (root 0600) |")]
    [InlineData("      - ./secrets/api-token:/run/secrets/upstream-api-token:ro")]
    [InlineData("token: /var/lib/some-service/credentials/token")]
    [InlineData("PASSWORD_FILE=/run/secrets/database-password")]
    [InlineData("secret = \"/Users/someone/Library/Application-Support/app/key\"")]
    [InlineData("api_key: /volume1/docker/stack/secrets/api-key")]
    public void Secret_scanner_leaves_ordinary_prose_alone(string line) =>
        SecretScanner.Scan("f.md", line).ShouldBeEmpty();
}
