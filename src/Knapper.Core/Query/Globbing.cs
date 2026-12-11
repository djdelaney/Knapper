using System.Text;
using System.Text.RegularExpressions;
using Knapper.Core.Vault;

namespace Knapper.Core.Query;

/// <summary>
/// rg/gitignore-style glob → regex, used by the NATIVE file lister so its
/// glob semantics match what ripgrep applies during searches (the
/// equivalence suite holds the two implementations together):
/// a pattern without '/' matches basenames at any depth; with '/' it is
/// anchored to the full relative path. '*' and '?' never cross '/',
/// '**' does, '[...]' classes ('!' negation INSIDE a class), '{a,b}'
/// alternation. A leading '!' on the whole pattern is REFUSED, not honored
/// — see <see cref="Validate"/>.
/// </summary>
internal static class Globbing
{
    /// <summary>Bounds on agent-supplied globs — generous for real use, hostile to regex bombs.</summary>
    private const int MaxGlobLength = 256;
    private const int MaxWildcards = 32;

    /// <summary>
    /// The ONE reading of the <c>extensions</c> parameter, on BOTH surfaces:
    /// leading dots dropped, lower-cased, at most
    /// <see cref="VaultSearchService.MaxListItems"/> entries, each a plain
    /// extension. <c>vault_search</c> validated; the lister only trimmed and
    /// lower-cased, so <c>extensions: ["*.md"]</c> — a glob in the wrong
    /// parameter — matched no file and answered an exhaustive-looking
    /// <c>totalMatches: 0</c>, and <c>[""]</c> or <c>["."]</c> matched every
    /// EXTENSIONLESS file where search refused the same input (security
    /// review 2026-11-24). Same string, two meanings, both confident — the
    /// defect <see cref="Validate"/> exists to prevent for globs.
    /// </summary>
    public static IReadOnlyList<string> NormalizeExtensions(IReadOnlyList<string>? extensions)
    {
        if (extensions is null || extensions.Count == 0)
            return [];
        if (extensions.Count > VaultSearchService.MaxListItems)
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                $"{extensions.Count} extensions; the cap is {VaultSearchService.MaxListItems}");
        }
        return extensions.Select(e =>
        {
            var ext = e?.TrimStart('.') ?? "";
            if (ext.Length == 0 || !ext.All(c => char.IsAsciiLetterOrDigit(c) || c is '_' or '-' or '+' or '~'))
            {
                throw new KnapperException(VaultErrorCode.InvalidArgument,
                    $"'{e}' is not a plain file extension — use a glob for patterns");
            }
            return ext.ToLowerInvariant();
        }).ToList();
    }

    /// <summary>
    /// The ONE precondition every agent-supplied glob passes, on BOTH
    /// surfaces — the native lister via <see cref="Translate"/> and
    /// <c>vault_search</c>'s include/exclude lists, which never reach
    /// <see cref="Translate"/> because rg does its own matching. Two
    /// validators would be free to drift, and a glob that means different
    /// things on the two surfaces is the exact defect this closes.
    ///
    /// A LEADING '!' is refused rather than honored. rg's own --glob spells
    /// exclusion that way, and both tool descriptions say "rg-style glob",
    /// so agents write it — but the two surfaces disagreed about what it
    /// meant. `vault_search` handed it to rg, which excluded (measured, rg
    /// 15.2.0); the lister translated it as a literal '!' and matched
    /// nothing, answering with an exhaustive-looking `totalMatches: 0` — a
    /// confidently empty result to a question the caller never asked. And
    /// `excludeGlobs: ["!x"]` became `--glob=!!x`, which excludes only names
    /// literally starting with '!'. Exclusion is expressed STRUCTURALLY here
    /// (`excludeGlobs`), so a leading '!' is redundant where it worked and
    /// silently wrong everywhere else; refusing it is the only answer that
    /// makes both surfaces agree.
    /// </summary>
    internal static void Validate(string glob)
    {
        if (string.IsNullOrWhiteSpace(glob) || glob.Contains('\0'))
            throw new KnapperException(VaultErrorCode.InvalidArgument, "glob is empty or contains NUL");
        // Length here, not only in Translate: vault_search's globs never reach
        // Translate, and an unbounded one became an rg argument long enough
        // for execve to refuse (E2BIG).
        if (glob.Length > MaxGlobLength)
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                $"glob is {glob.Length} characters; the cap is {MaxGlobLength}");
        }
        if (glob[0] == '!')
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                $"a leading '!' is not negation here: {glob} — vault_search spells exclusion with " +
                "exclude_globs (pass the pattern WITHOUT the '!'), and vault_files has no exclusion " +
                "filter, so narrow it positively with glob, extensions or path_prefix");
        }
        // A POSIX class inside a bracket expression ("[[:digit:]]") is
        // REFUSED, the leading-'!' rule again. ripgrep 16 reads it as a class
        // (#2962); ripgrep 15 read the same string as the class "[:digit:"
        // followed by a literal ']' and matched nothing; the native lister
        // reads it as 15 did. Same string, two meanings, both confident — and
        // which one vault_search gives depends on the rg build on the box.
        // Refusing any "[:" inside a class is slightly broader than the POSIX
        // syntax ("[[:]" is a legal class of '[' and ':'), which costs nothing:
        // the spelled-out range ("[0-9]", "[a-zA-Z]") means one thing everywhere.
        for (var i = 0; i < glob.Length; i++)
        {
            if (glob[i] != '[')
                continue;
            var end = ClassEnd(glob, i);
            if (end < 0)
                break; // unbalanced — Translate and rg each refuse it themselves
            if (glob.AsSpan(i + 1, end - i - 1).IndexOf("[:", StringComparison.Ordinal) >= 0)
            {
                throw new KnapperException(VaultErrorCode.InvalidArgument,
                    $"POSIX character classes ('[:name:]' inside '[...]') are not supported: {glob} — " +
                    "ripgrep releases disagree about what they mean; spell the range out instead, " +
                    "e.g. [0-9] or [a-zA-Z]");
            }
            i = end;
        }
    }

    /// <summary>
    /// Index of the ']' closing the class opened at <paramref name="start"/>,
    /// or -1 when it is unbalanced. A ']' first in the class (after an
    /// optional '!') is literal, as in rg's globset.
    /// </summary>
    private static int ClassEnd(string glob, int start)
    {
        var end = glob.IndexOf(']', start + 1);
        // "[]abc]" — a ']' first in the class is literal.
        if (end == start + 1 || (end == start + 2 && glob[start + 1] == '!'))
            end = glob.IndexOf(']', end + 1);
        return end;
    }

    /// <summary>
    /// The refusal for a path prefix that is not a directory, shared by every
    /// query surface. Agents scope to one note by passing ITS path as a
    /// prefix; a bare "does not exist or is not a directory" sent them
    /// guessing — 33 such refusals in 2026-09's transcripts, nearly all
    /// followed by a retry with <c>**/name.md</c>, which matches every note
    /// of that name in any folder. So when the prefix is a file, the message
    /// names the one glob that matches exactly it, and only when one exists
    /// on BOTH surfaces: the path must contain '/' (a glob without one
    /// matches the basename at every depth) and no glob metacharacter (the
    /// native translator has no escape syntax, so a literal '[' cannot be
    /// spelled identically for rg and for the lister). Otherwise it points
    /// at the parent directory rather than suggest a glob that over-matches.
    /// </summary>
    /// <param name="globArgument">How the surface's glob parameter is
    /// written with <c>{0}</c> for the path, or null when it has none.</param>
    internal static KnapperException PrefixNotADirectory(VaultPath prefix, string? globArgument)
    {
        var relative = prefix.Relative;
        if (!File.Exists(prefix.Absolute))
        {
            return new KnapperException(VaultErrorCode.NotFound,
                $"path prefix does not exist: {relative}");
        }
        var head = $"path prefix is a file, not a directory: {relative} — prefixes scope to directories; ";
        var rootLevel = !relative.Contains('/');
        var hasMeta = relative.AsSpan().IndexOfAny("*?[]{}\\") >= 0;
        if (globArgument is not null && !rootLevel && !hasMeta)
        {
            return new KnapperException(VaultErrorCode.NotFound,
                head + "to target this one file, pass " + string.Format(globArgument, relative) +
                " instead (a glob containing '/' matches the whole vault-relative path)");
        }
        var why = globArgument is null ? ""
            : rootLevel ? "a glob without '/' matches its name at every depth, so "
            : "its name holds glob metacharacters, so no glob names it exactly; ";
        var parent = rootLevel ? "the whole vault (omit the prefix)" : $"\"{relative[..relative.LastIndexOf('/')]}\"";
        return new KnapperException(VaultErrorCode.NotFound,
            head + why + $"scope to {parent} instead, or read the file with vault_read");
    }

    internal static Regex Translate(string glob)
    {
        Validate(glob);
        // This is .NET regex, not rg's linear-time engine: stacked '**' and
        // '{...}' alternations translate to nested unbounded quantifiers,
        // and a backtracking match against a long failing path goes
        // super-polynomial — an agent-suppliable request-thread hang. The
        // complexity cap bounds construction cost, NonBacktracking (below)
        // makes matching linear-time like rg's own engine.
        var wildcards = glob.Count(ch => ch is '*' or '?' or '{');
        if (glob.Length > MaxGlobLength || wildcards > MaxWildcards)
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                $"glob is too complex ({glob.Length} chars, {wildcards} wildcards — " +
                $"caps are {MaxGlobLength} and {MaxWildcards})");
        }

        var sb = new StringBuilder(glob.Contains('/') ? "^" : "(?:^|/)");
        var braceDepth = 0;
        var i = 0;
        while (i < glob.Length)
        {
            var c = glob[i];
            switch (c)
            {
                case '*' when i + 1 < glob.Length && glob[i + 1] == '*':
                    if (i + 2 < glob.Length && glob[i + 2] == '/')
                    {
                        sb.Append("(?:.*/)?"); // "a/**/b" also matches "a/b"
                        i += 3;
                    }
                    else
                    {
                        sb.Append(".*");
                        i += 2;
                    }
                    break;
                case '*':
                    sb.Append("[^/]*");
                    i++;
                    break;
                case '?':
                    sb.Append("[^/]");
                    i++;
                    break;
                case '[':
                    i = TranslateClass(glob, i, sb);
                    break;
                case '{':
                    braceDepth++;
                    sb.Append("(?:");
                    i++;
                    break;
                case '}' when braceDepth > 0:
                    braceDepth--;
                    sb.Append(')');
                    i++;
                    break;
                case ',' when braceDepth > 0:
                    sb.Append('|');
                    i++;
                    break;
                default:
                    sb.Append(Regex.Escape(c.ToString()));
                    i++;
                    break;
            }
        }
        if (braceDepth != 0)
            throw new KnapperException(VaultErrorCode.InvalidArgument, $"unbalanced '{{' in glob: {glob}");
        sb.Append('$');
        // NonBacktracking = linear-time matching (the guarantee rg's Rust
        // regex gives); the timeout is belt-and-suspenders should the
        // pattern ever pick up a construct that forces the backtracking
        // engine. Both must stay.
        try
        {
            return new Regex(sb.ToString(),
                RegexOptions.CultureInvariant | RegexOptions.NonBacktracking,
                TimeSpan.FromMilliseconds(250));
        }
        catch (ArgumentException)
        {
            // The rules above should make this unreachable; if a construct
            // slips past them it is still the caller's glob, not a server
            // fault — never an [Internal].
            throw new KnapperException(VaultErrorCode.InvalidArgument, $"glob could not be translated: {glob}");
        }
    }

    /// <summary>
    /// A character class read EXACTLY as rg's globset reads it, as explicit
    /// ranges — never by pasting the body into a .NET class, which differs in
    /// three silent ways and one loud one. globset EXTENDS the previous range
    /// on a further "-c": "[0-1-3]" is 0..3 to rg, while .NET reads 0..1, '-'
    /// and '3' and misses '2'. .NET's "-[...]" is class SUBTRACTION; to globset
    /// '[' is an ordinary character. A leading or trailing '-' is literal in
    /// both. And a range ending below its start ("[z-a]", or "[a-z-[" which
    /// extends a..z down to '[') is an error in globset — it reached the .NET
    /// parser here and came back an untyped [Internal] from vault_files while
    /// vault_search, which lets rg parse, answered [InvalidArgument].
    /// Measured against rg 15.1 and re-measured on rg 16.0; the differential
    /// test pins the agreement. That '/' is never in a class is applied by the
    /// caller, after these ranges are read.
    /// </summary>
    private static List<(char Lo, char Hi)> RgClassRanges(string body, string glob)
    {
        var ranges = new List<(char Lo, char Hi)>();
        var inRange = false;
        for (var i = 0; i < body.Length; i++)
        {
            var c = body[i];
            if (c == '-' && i == 0)
            {
                ranges.Add(('-', '-'));
            }
            else if (c == '-' && !inRange)
            {
                inRange = true;
            }
            else if (inRange)
            {
                var (lo, _) = ranges[^1];
                if (c < lo)
                {
                    throw new KnapperException(VaultErrorCode.InvalidArgument,
                        $"invalid range '{lo}-{c}' in glob character class: {glob}");
                }
                ranges[^1] = (lo, c);
                inRange = false;
            }
            else
            {
                ranges.Add((c, c));
            }
        }
        if (inRange)
            ranges.Add(('-', '-'));
        return ranges;
    }

    private static string EscapeInClass(char c) =>
        c is '\\' or ']' or '[' or '^' or '-' ? "\\" + c : c.ToString();

    /// <summary>Matches a normalized vault-relative path against a translated glob.</summary>
    internal static bool IsMatch(Regex translated, string relativePath)
    {
        try
        {
            return translated.IsMatch(relativePath);
        }
        catch (RegexMatchTimeoutException)
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                "glob match timed out — the pattern is pathological; simplify it");
        }
    }

    private static int TranslateClass(string glob, int start, StringBuilder sb)
    {
        var end = ClassEnd(glob, start);
        if (end < 0)
            throw new KnapperException(VaultErrorCode.InvalidArgument, $"unbalanced '[' in glob: {glob}");

        var body = glob[(start + 1)..end];
        var negated = body.StartsWith('!');
        if (negated)
            body = body[1..];
        var ranges = RgClassRanges(body, glob);
        // A class NEVER matches '/', negated or not (ripgrep 16, #2745 —
        // globset with literal_separator, which is how rg builds --glob and
        // --iglob overrides). rg 15 let "Notes[!x]Daily.md" match
        // "Notes/Daily.md" and "[.-0]" match '/', and so did this translator;
        // on rg 16 vault_search stopped matching them while vault_files kept
        // on, in the green — the glob differential had no class that could
        // meet a separator. A negated class adds '/' to what it excludes; a
        // positive one has '/' carved out of every range that spans it.
        if (negated)
        {
            ranges.Add(('/', '/'));
        }
        else
        {
            var carved = new List<(char Lo, char Hi)>(ranges.Count + 1);
            foreach (var (lo, hi) in ranges)
            {
                if (hi < '/' || lo > '/')
                {
                    carved.Add((lo, hi));
                    continue;
                }
                if (lo < '/')
                    carved.Add((lo, (char)('/' - 1)));
                if (hi > '/')
                    carved.Add(((char)('/' + 1), hi));
            }
            ranges = carved;
            if (ranges.Count == 0)
            {
                // "[/]" — a class of nothing but the separator matches nothing.
                sb.Append(@"[^\u0000-\uFFFF]");
                return end + 1;
            }
        }
        sb.Append('[').Append(negated ? "^" : "");
        foreach (var (lo, hi) in ranges)
        {
            sb.Append(EscapeInClass(lo));
            if (hi != lo)
                sb.Append('-').Append(EscapeInClass(hi));
        }
        sb.Append(']');
        return end + 1;
    }
}
