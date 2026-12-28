using System.Diagnostics;
using System.Text;
using System.Text.RegularExpressions;
using Knapper.Core.Git;
using Knapper.Core.Mutation;

namespace Knapper.Core.Tests.Mutation;

/// <summary>
/// A write that would leave a credential-shaped string in a note is refused
/// on every content path, before anything lands. The git committer scans the
/// WHOLE staged file and refuses every vault commit over one match, so the
/// verdict here is about the finished bytes, never only the added text.
/// </summary>
public sealed class SecretWriteTests
{
    private const string Key = "AKIAIOSFODNN7EXAMPLE"; // AWS's published example key

    private static void ShouldRefuse(MutationVault v, Action write)
    {
        var e = Should.Throw<KnapperException>(write);
        e.Code.ShouldBe(VaultErrorCode.SecretDetected);
        e.Message.ShouldNotContain(Key);
        e.Message.ShouldContain("aws-access-key");
        v.TempFiles().ShouldBeEmpty();
        var audit = string.Join("\n", v.AuditLines());
        audit.ShouldNotContain(Key);
        audit.ShouldContain("\"SecretDetected\"");
        audit.ShouldNotContain("\"ok\"");
    }

    [Fact]
    public void Create_refuses_and_nothing_lands()
    {
        using var v = new MutationVault();
        ShouldRefuse(v, () => v.Service.Create("a.md", $"key {Key}\n"));
        File.Exists(v.Absolute("a.md")).ShouldBeFalse();
    }

    [Fact]
    public void Byte_create_and_replace_refuse()
    {
        using var v = new MutationVault();
        var sha = v.Write("b.bin", "old");
        var bytes = Encoding.Latin1.GetBytes($"caf\u00e9 {Key}\n");
        ShouldRefuse(v, () => v.Service.CreateBytes("a.bin", bytes));
        ShouldRefuse(v, () => v.Service.ReplaceBytes("b.bin", sha, bytes));
        File.Exists(v.Absolute("a.bin")).ShouldBeFalse();
        v.ReadText("b.bin").ShouldBe("old");
    }

    [Fact]
    public void Edit_refuses_and_leaves_the_note_untouched()
    {
        using var v = new MutationVault();
        var sha = v.Write("a.md", "one\ntwo\n");
        ShouldRefuse(v, () => v.Service.Edit("a.md", sha, [new EditSpec("two", Key, 1)]));
        v.ReadText("a.md").ShouldBe("one\ntwo\n");
    }

    /// <summary>Neither half matches alone: only the finished bytes show it.</summary>
    [Fact]
    public void Append_refuses_a_secret_completed_across_the_join()
    {
        using var v = new MutationVault();
        var before = "key " + Key[..10];
        var sha = v.Write("a.md", before);
        SecretScanPolicy.Scan("a.md", Encoding.UTF8.GetBytes(Key[10..])).ShouldBeEmpty();
        ShouldRefuse(v, () => v.Service.Append("a.md", sha, Key[10..]));
        v.ReadText("a.md").ShouldBe(before);
    }

    [Theory]
    [InlineData(BatchItemKind.Create)]
    [InlineData(BatchItemKind.Edit)]
    [InlineData(BatchItemKind.Append)]
    public void One_batch_item_with_a_secret_fails_the_whole_batch_untouched(BatchItemKind kind)
    {
        using var v = new MutationVault();
        var sha = v.Write("z.md", "body\n");
        var bad = kind switch
        {
            BatchItemKind.Create => new BatchItem(kind, "new.md", Text: Key),
            BatchItemKind.Edit => new BatchItem(kind, "z.md", ExpectSha256: sha, Edits: [new EditSpec("body", Key, 1)]),
            _ => new BatchItem(kind, "z.md", ExpectSha256: sha, Text: Key),
        };
        ShouldRefuse(v, () => v.Service.Batch([new BatchItem(BatchItemKind.Create, "good.md", Text: "fine"), bad]));
        File.Exists(v.Absolute("good.md")).ShouldBeFalse();
        File.Exists(v.Absolute("new.md")).ShouldBeFalse();
        v.ReadText("z.md").ShouldBe("body\n");
    }

    /// <summary>
    /// The committer would stage and scan the old match too, so an unrelated
    /// edit is refused; the edit that removes it must get through, or nobody
    /// could clean the note up.
    /// </summary>
    [Fact]
    public void A_note_already_holding_a_secret_accepts_only_the_write_that_removes_it()
    {
        using var v = new MutationVault();
        var sha = v.Write("a.md", $"intro\nkey {Key}\n");
        ShouldRefuse(v, () => v.Service.Edit("a.md", sha, [new EditSpec("intro", "opening", 1)]));

        v.Service.Edit("a.md", sha, [new EditSpec(Key, "in 1Password", 1)]).Verified.ShouldBeTrue();
        v.ReadText("a.md").ShouldBe("intro\nkey in 1Password\n");
    }

    /// <summary>Moving and deleting carry no new content, and are how a human's mistake gets put away.</summary>
    [Fact]
    public void Move_and_delete_are_not_scanned()
    {
        using var v = new MutationVault();
        var sha = v.Write("a.md", $"key {Key}\n");
        v.Service.Move("a.md", "b.md", sha);
        v.Service.Delete("b.md", sha);
        File.Exists(v.Absolute("b.md")).ShouldBeFalse();
    }

    /// <summary>
    /// Above the scan cap only text extensions are scanned, so a rename alone
    /// can bring unscanned bytes into the committer's view. That one move is
    /// judged; a rename the committer would still skip is not.
    /// </summary>
    [Fact]
    public void A_move_that_makes_a_large_file_scannable_is_scanned()
    {
        using var v = new MutationVault();
        var bytes = Encoding.UTF8.GetBytes($"key {Key}\n" + new string('\n', (int)SecretScanPolicy.MaxScanBytes));
        var sha = v.Service.CreateBytes("blob.bin", bytes).NewSha256;
        v.Service.Move("blob.bin", "other.bin", sha);

        var e = Should.Throw<KnapperException>(() => v.Service.Move("other.bin", "blob.md", sha));
        e.Code.ShouldBe(VaultErrorCode.SecretDetected);
        e.Message.ShouldNotContain(Key);
        File.Exists(v.Absolute("other.bin")).ShouldBeTrue();
        File.Exists(v.Absolute("blob.md")).ShouldBeFalse();
        v.TempFiles().ShouldBeEmpty();
    }

    /// <summary>The JWT match starts at the run, but the mask must show the token, never the text before it.</summary>
    [Theory]
    [InlineData("")]
    [InlineData("x=hunter2-")]
    public void A_masked_jwt_never_shows_the_text_joined_to_it(string prefix)
    {
        const string token = "eyJabcdefghij.eyJabcdefghij.abcdefghij";
        var finding = SecretScanner.Scan("a.md", prefix + token).ShouldHaveSingleItem();
        finding.Kind.ShouldBe("jwt");
        finding.Masked.ShouldBe($"eyJa… ({token.Length} chars)");
    }

    [Fact]
    public void Text_about_credentials_is_not_refused()
    {
        using var v = new MutationVault();
        v.Service.Create("a.md", "password: op://Homelab/item/password\ntoken: /etc/app/token\n").Verified.ShouldBeTrue();
    }

    /// <summary>
    /// Edits, appends and batches scan under the path locks, so the cost must not blow up on
    /// crafted input. The JWT pattern was quadratic on this line: 0.2 s at
    /// 200 KB, minutes at this size.
    /// </summary>
    [Theory]
    [InlineData("")]
    [InlineData("eyJaaaaaaaaaaaa.")]
    public void A_crafted_line_cannot_stall_the_scan(string prefix)
    {
        var line = prefix + string.Concat(Enumerable.Repeat("eyJ-", 1_250_000));
        var clock = Stopwatch.StartNew();
        SecretScanPolicy.Scan("a.md", Encoding.UTF8.GetBytes(line)).ShouldBeEmpty();
        clock.Elapsed.ShouldBeLessThan(TimeSpan.FromSeconds(20));
    }

    /// <summary>The linear JWT pattern accepts exactly the lines the obvious one does.</summary>
    [Fact]
    public void The_linear_jwt_pattern_finds_what_the_plain_one_finds()
    {
        var plain = new Regex(@"\beyJ[A-Za-z0-9_\-]{10,}\.eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}");
        string[] parts = ["eyJ", ".eyJ", ".eyJ", ".", "-", "_", "a", "é", " ", "abcdefghij", "0123456789", "-eyJ123456789"];
        var random = new Random(20261228);
        var hits = 0;
        for (var i = 0; i < 200_000; i++)
        {
            var line = string.Concat(Enumerable.Range(0, random.Next(5, 14)).Select(_ => parts[random.Next(parts.Length)]));
            var expected = plain.IsMatch(line);
            hits += expected ? 1 : 0;
            SecretScanner.Scan("a.md", line).Any(f => f.Kind == "jwt").ShouldBe(expected, line);
        }
        hits.ShouldBeGreaterThan(1_000, "the generator must actually produce tokens");
    }
}
