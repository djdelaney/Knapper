using System.Diagnostics;
using Knapper.Core.Query;
using Knapper.Core.Vault;

namespace Knapper.Core.Tests.Query;

public sealed class VaultFileListerTests : IClassFixture<FixtureVault>
{
    private readonly FixtureVault _vault;

    public VaultFileListerTests(FixtureVault vault) => _vault = vault;

    [Fact]
    public void Lists_every_visible_file_in_ordinal_order_and_nothing_hidden()
    {
        var result = _vault.Lister.List(new VaultFilesQuery { Kind = EntryKind.File });
        result.Items.Select(i => i.Path).ShouldBe(FixtureVault.VisibleFiles);
        result.Truncated.ShouldBeFalse();
        result.TotalMatches.ShouldBe(FixtureVault.VisibleFiles.Length);
    }

    [Fact]
    public void Agrees_with_ripgrep_about_what_exists()
    {
        // The lister is native; searches go through rg. This differential
        // check is what keeps the two implementations from ever disagreeing
        // about which files are visible.
        var rgFiles = RipgrepFiles();

        var ours = _vault.Lister.List(new VaultFilesQuery { Kind = EntryKind.File })
            .Items.Select(i => i.Path).Order(StringComparer.Ordinal).ToArray();
        ours.ShouldBe(rgFiles);
    }

    // The glob patterns the differential below runs through BOTH
    // implementations. Every construct Globbing translates appears here:
    // basename-vs-anchored, '*' and '?' not crossing '/', '**' crossing it
    // (and "a/**/b" also matching "a/b"), '[...]' classes and their '!'
    // negation, '{a,b}' alternation, plus spaces and non-ASCII in names.
    public static TheoryData<string> DifferentialGlobs() =>
    [
        "*.md", "*.sh", "*.bin",
        "Notes/*.md", "Notes/**/*.md", "**/Deep.md", "**/*.md",
        "fm/?.md", "many/needles-[01].md", "many/needles-[!01].md",
        // Class shapes where a pasted-in .NET class disagrees with rg's
        // globset: '[' is an ordinary character (not "-[" subtraction), a
        // leading '-' is literal, and a further "-c" EXTENDS the previous
        // range — "[0-1-3]" is 0..3 to rg (needles-2 included), and
        // "[0-9-[]" extends 0..9 up to '['.
        "many/needles-[[0].md", "many/needles-[-2].md",
        "many/needles-[0-1-3].md", "many/needles-[0-9-[].md", "many/needles-[1-].md",
        // A class never matches '/', negated or not (rg 16, #2745). rg 15
        // matched every one of these against a path through the separator,
        // and so did the translator; none of the cases above could tell,
        // because no class in them ever stood where a '/' could be.
        "Notes[!x]Daily.md", "Notes[!a-z]Sub/Deep.md", "*[!x]Deep.md",
        "Notes[/]Daily.md", "Notes[.-0]Daily.md", "many/needles-[.-1].md",
        "{Notes,fm}/*.md", "*.{md,sh}",
        "with spaces/*.md", "Projects/pröject.md",
        // The exact-path globs a file-as-prefix refusal hands out
        // (Globbing.PrefixNotADirectory): one file, on both surfaces.
        "Notes/Sub/Deep.md", "with spaces/nöte – ünïcode.md",
        "nope/*.md",
    ];

    [Theory]
    [MemberData(nameof(DifferentialGlobs))]
    public void Agrees_with_ripgrep_about_what_a_glob_MEANS(string glob)
    {
        // The visibility differential above passes no glob, so for six
        // releases every glob semantic was unverified across the two
        // implementations — which is how a leading '!' came to mean
        // "exclude" on vault_search (rg's own syntax) and "match nothing"
        // on vault_files. Translation is the half that can drift silently:
        // both surfaces answer confidently either way, and only comparing
        // them can tell you they disagree.
        var ours = _vault.Lister.List(new VaultFilesQuery { Kind = EntryKind.File, Glob = glob })
            .Items.Select(i => i.Path).Order(StringComparer.Ordinal).ToArray();
        RipgrepFiles("--glob=" + glob).ShouldBe(ours, $"glob: {glob}");
    }

    [Fact]
    public void A_leading_bang_is_refused_identically_on_both_surfaces()
    {
        // rg WOULD honor it as exclusion (measured, rg 15.2.0), which is
        // exactly why refusing it has to happen before rg ever sees it.
        Should.Throw<KnapperException>(() => Globbing.Validate("!*.md"))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        Should.Throw<KnapperException>(() => _vault.Lister.List(
            new VaultFilesQuery { Glob = "!*.md" })).Code.ShouldBe(VaultErrorCode.InvalidArgument);

        // A '!' INSIDE a class is untouched — that one really is negation.
        Should.NotThrow(() => Globbing.Validate("many/needles-[!01].md"));
    }

    [Theory]
    [InlineData("many/needles-[[:digit:]].md")]
    [InlineData("many/needles-[![:alpha:]].md")]
    [InlineData("many/needles-[0[:digit:]].md")]
    [InlineData("[[:upper:]]*/*.md")]
    public void A_posix_class_is_refused_identically_on_both_surfaces(string glob)
    {
        // rg 16 reads "[[:digit:]]" as a class of digits; rg 15 read it as
        // the class "[:digit:" plus a literal ']' and matched nothing, which
        // is also what the translator would do. Refused before either
        // reading can answer.
        Should.Throw<KnapperException>(() => Globbing.Validate(glob))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        Should.Throw<KnapperException>(() => _vault.Lister.List(new VaultFilesQuery { Glob = glob }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        Should.Throw<KnapperException>(() => _vault.Search.SearchMatches(
            new VaultSearchQuery { Pattern = "needle", IncludeGlobs = [glob] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        Should.Throw<KnapperException>(() => _vault.Search.SearchMatches(
            new VaultSearchQuery { Pattern = "needle", ExcludeGlobs = [glob] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
    }

    [Fact]
    public void A_colon_class_that_is_not_posix_shaped_still_works()
    {
        // Only "[:" INSIDE a class is refused; a class that merely contains
        // ':' (or starts with it) means the same thing to every rg.
        Should.NotThrow(() => Globbing.Validate("many/needles-[:0].md"));
        _vault.Lister.List(new VaultFilesQuery { Glob = "many/needles-[:0].md" })
            .Items.Select(i => i.Path).ShouldBe(["many/needles-0.md"]);
    }

    private string[] RipgrepFiles(params string[] extra)
    {
        var psi = new ProcessStartInfo
        {
            FileName = "rg",
            WorkingDirectory = _vault.Resolver.Root,
            RedirectStandardOutput = true,
        };
        foreach (var a in (string[])["--files", "--no-config", "--no-ignore", "--no-follow", "--sort=path"])
            psi.ArgumentList.Add(a);
        foreach (var a in extra)
            psi.ArgumentList.Add(a);
        // Mirrors VaultSearchService: the hidden guard goes LAST, after any
        // include glob, or rg's override whitelist re-exposes dot-files. A
        // differential that omitted it would compare the lister against a
        // command production never runs.
        psi.ArgumentList.Add("--iglob=!.*");
        using var rg = Process.Start(psi)!;
        var files = rg.StandardOutput.ReadToEnd()
            .Split('\n', StringSplitOptions.RemoveEmptyEntries)
            .Order(StringComparer.Ordinal)
            .ToArray();
        rg.WaitForExit();
        return files;
    }

    [Fact]
    public void Directories_are_listed_when_asked()
    {
        var result = _vault.Lister.List(new VaultFilesQuery { Kind = EntryKind.Directory });
        result.Items.ShouldAllBe(i => i.IsDirectory && i.Size == null);
        result.Items.Select(i => i.Path).ShouldContain("Notes/Sub");
        result.Items.Select(i => i.Path).ShouldNotContain(".git");
    }

    [Fact]
    public void Glob_and_extension_and_prefix_filters_work()
    {
        _vault.Lister.List(new VaultFilesQuery { Glob = "*.sh" })
            .Items.Select(i => i.Path).ShouldBe(["scripts/backup.sh"]);

        _vault.Lister.List(new VaultFilesQuery { Glob = "many/needles-[01].md" })
            .Items.Select(i => i.Path).ShouldBe(["many/needles-0.md", "many/needles-1.md"]);

        _vault.Lister.List(new VaultFilesQuery { Extensions = [".bin"] })
            .Items.Select(i => i.Path).ShouldBe(["raw/blob.bin"]);

        _vault.Lister.List(new VaultFilesQuery { PathPrefix = "Notes", Kind = EntryKind.File })
            .Items.Select(i => i.Path).ShouldBe(["Notes/Daily.md", "Notes/Sub/Deep.md"]);
    }

    [Fact]
    public void Size_and_mtime_filters_work()
    {
        _vault.Lister.List(new VaultFilesQuery { MinSize = 1 })
            .Items.Select(i => i.Path).ShouldNotContain("empty.md");

        var future = DateTimeOffset.UtcNow.AddHours(1);
        _vault.Lister.List(new VaultFilesQuery { MtimeAfter = future, Kind = EntryKind.File })
            .Items.ShouldBeEmpty();
        _vault.Lister.List(new VaultFilesQuery { MtimeBefore = future, Kind = EntryKind.File })
            .Items.Count.ShouldBe(FixtureVault.VisibleFiles.Length);
    }

    [Fact]
    public void Pagination_recombines_exactly()
    {
        var query = new VaultFilesQuery { Kind = EntryKind.File, MaxResults = 5 };
        var all = new List<string>();
        string? cursor = null;
        while (true)
        {
            var page = _vault.Lister.List(query with { Cursor = cursor });
            all.AddRange(page.Items.Select(i => i.Path));
            page.TotalMatches.ShouldBe(FixtureVault.VisibleFiles.Length); // known on every page: the walk completes
            if (!page.Truncated)
                break;
            cursor = page.NextCursor.ShouldNotBeNull();
        }
        all.ShouldBe(FixtureVault.VisibleFiles);
    }

    [Fact]
    public void Sha_metadata_is_optional_and_correct()
    {
        var withSha = _vault.Lister.List(new VaultFilesQuery { Glob = "empty.md", IncludeSha = true });
        withSha.Items.ShouldHaveSingleItem().Sha256
            .ShouldBe("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"); // sha256 of empty
        _vault.Lister.List(new VaultFilesQuery { Glob = "empty.md" })
            .Items.ShouldHaveSingleItem().Sha256.ShouldBeNull();
    }

    [Fact]
    public void A_file_given_as_prefix_names_the_glob_that_lists_exactly_it()
    {
        var ex = Should.Throw<KnapperException>(() =>
            _vault.Lister.List(new VaultFilesQuery { PathPrefix = "Notes/Sub/Deep.md" }));
        ex.Code.ShouldBe(VaultErrorCode.NotFound);
        ex.Message.ShouldContain("is a file, not a directory");
        var glob = System.Text.RegularExpressions.Regex.Match(ex.Message, "glob: \"([^\"]+)\"").Groups[1].Value;
        glob.ShouldBe("Notes/Sub/Deep.md");
        _vault.Lister.List(new VaultFilesQuery { Glob = glob })
            .Items.ShouldHaveSingleItem().Path.ShouldBe("Notes/Sub/Deep.md");
    }

    [Fact]
    public void A_root_level_file_as_prefix_is_never_offered_a_glob_that_matches_at_every_depth()
    {
        var ex = Should.Throw<KnapperException>(() =>
            _vault.Lister.List(new VaultFilesQuery { PathPrefix = "empty.md" }));
        ex.Message.ShouldNotContain("glob: \"");
        ex.Message.ShouldContain("omit the prefix");
    }

    [Fact]
    public void A_surface_with_no_glob_points_a_file_prefix_at_its_parent()
    {
        // Frontmatter search shares the lister's prefix check and has no glob.
        var ex = Should.Throw<KnapperException>(() =>
            _vault.Frontmatter.Search(new FrontmatterQuery { Field = "status", PathPrefix = "fm/a.md" }));
        ex.Code.ShouldBe(VaultErrorCode.NotFound);
        ex.Message.ShouldContain("scope to \"fm\"");
        ex.Message.ShouldNotContain("glob");
    }

    [Fact]
    public void A_file_prefix_whose_name_holds_glob_metacharacters_is_not_offered_a_glob()
    {
        // The native translator has no escape syntax, so no one spelling
        // matches "[x]" literally on both surfaces.
        using var dir = new TempDir();
        dir.File("a/[x].md", "x\n");
        var vp = new VaultPathResolver(dir.Path).Resolve("a/[x].md");
        var message = Globbing.PrefixNotADirectory(vp, "glob: \"{0}\"").Message;
        message.ShouldNotContain("pass glob");
        message.ShouldContain("scope to \"a\"");
    }

    [Fact]
    public void Missing_prefix_is_NotFound_and_banned_prefix_is_BannedPath()
    {
        Should.Throw<KnapperException>(() => _vault.Lister.List(new VaultFilesQuery { PathPrefix = "nope" }))
            .Code.ShouldBe(VaultErrorCode.NotFound);
        Should.Throw<KnapperException>(() => _vault.Lister.List(new VaultFilesQuery { PathPrefix = ".git" }))
            .Code.ShouldBe(VaultErrorCode.BannedPath);
    }

    [Fact]
    public void Symlinks_are_not_listed()
    {
        using var other = new TempDir();
        other.File("outside.md", "outside");
        var link = Path.Combine(_vault.Dir.Path, "linked.md");
        File.CreateSymbolicLink(link, Path.Combine(other.Path, "outside.md"));
        try
        {
            _vault.Lister.List(new VaultFilesQuery { Kind = EntryKind.File })
                .Items.Select(i => i.Path).ShouldNotContain("linked.md");
        }
        finally
        {
            File.Delete(link);
        }
    }

    /// <summary>
    /// Class shapes rg itself refuses. vault_files used to hand them to the
    /// .NET regex parser and answer an untyped [Internal]; vault_search, which
    /// lets rg parse the glob, answered [InvalidArgument]. The same string
    /// must be the same kind of error on both surfaces.
    /// </summary>
    [Theory]
    [InlineData("[z-a].md")]
    [InlineData("many/needles-[a-z-[b].md")]
    [InlineData("many/needles-[3-1].md")]
    public void Class_shapes_rg_refuses_are_InvalidArgument_on_both_surfaces(string glob)
    {
        Should.Throw<KnapperException>(() => _vault.Lister.List(new VaultFilesQuery { Glob = glob }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        Should.Throw<KnapperException>(() => _vault.Search.SearchFilesOnly(
                new VaultSearchQuery { Pattern = "x", IncludeGlobs = [glob] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
    }

    // ---- security review 2026-11-24 F8: `extensions` means one thing ------

    /// <summary>
    /// A glob in the extensions parameter matched no file and answered an
    /// exhaustive-looking empty list; an empty extension matched every
    /// extensionless file. vault_search refused both — and now the lister
    /// refuses them with it, from the one shared reading.
    /// </summary>
    [Theory]
    [InlineData("*.md")]
    [InlineData("")]
    [InlineData(".")]
    [InlineData("md/x")]
    [InlineData("m d")]
    public void What_is_not_a_plain_extension_is_refused_by_the_lister_and_by_search_alike(string extension)
    {
        Should.Throw<KnapperException>(() => _vault.Lister.List(new VaultFilesQuery { Extensions = [extension] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        Should.Throw<KnapperException>(() => _vault.Search.SearchMatches(
                new VaultSearchQuery { Pattern = "needle", Extensions = [extension] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
    }

    [Fact]
    public void The_lister_caps_the_extension_list_like_search_does() =>
        Should.Throw<KnapperException>(() => _vault.Lister.List(
                new VaultFilesQuery { Extensions = [.. Enumerable.Repeat("md", VaultSearchService.MaxListItems + 1)] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);

    [Theory]
    [InlineData(".BIN")]
    [InlineData("bin")]
    [InlineData("Bin")]
    public void A_plain_extension_still_matches_with_or_without_a_dot_in_any_case(string extension) =>
        _vault.Lister.List(new VaultFilesQuery { Extensions = [extension] })
            .Items.Select(i => i.Path).ShouldBe(["raw/blob.bin"]);
}
