using System.Text.RegularExpressions;

namespace Knapper.Core.Git;

/// <summary>
/// Pre-commit credential scan (brief §10): once git history exists in the
/// vault, a committed secret is forever — Sync can restore files but never
/// erase history, and the 2026-08-01 credential sweep is still open. The
/// commit job refuses to snapshot staged content matching these shapes.
/// Patterns favor precision over recall — this is a tripwire against
/// obvious credentials landing in notes, not a DLP product.
/// </summary>
public static partial class SecretScanner
{
    public sealed record Finding(string File, int Line, string Kind, string Masked);

    private static readonly (string Kind, Regex Pattern)[] Patterns =
    [
        ("private-key", PrivateKey()),
        ("aws-access-key", AwsAccessKey()),
        ("github-token", GitHubToken()),
        ("slack-token", SlackToken()),
        ("stripe-key", StripeKey()),
        ("google-api-key", GoogleApiKey()),
        ("jwt", Jwt()),
        ("api-key-like", ApiKeyLike()),
        ("bearer-token", BearerToken()),
    ];

    [GeneratedRegex(@"-----BEGIN [A-Z ]*PRIVATE KEY-----")]
    private static partial Regex PrivateKey();

    [GeneratedRegex(@"\bAKIA[0-9A-Z]{16}\b")]
    private static partial Regex AwsAccessKey();

    // Classic (ghp_), OAuth (gho_), user-to-server (ghu_), server-to-server
    // (ghs_) and refresh (ghr_) tokens share one shape; fine-grained PATs differ.
    [GeneratedRegex(@"\b(gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,})")]
    private static partial Regex GitHubToken();

    [GeneratedRegex(@"\bxox[bpoas]-[A-Za-z0-9-]{10,}")]
    private static partial Regex SlackToken();

    [GeneratedRegex(@"\b[rs]k_(live|test)_[A-Za-z0-9]{16,}")]
    private static partial Regex StripeKey();

    [GeneratedRegex(@"\bAIza[0-9A-Za-z_\-]{35}")]
    private static partial Regex GoogleApiKey();

    // Header and payload are base64url JSON, so both open with "eyJ" ('{"').
    //
    // Anchored to the START of an unbroken run of token characters, then
    // atomically to the first "eyJ" in it. `-` is in the class, so with a bare
    // `\beyJ` a run of "eyJ-eyJ-…" restarted at every fourth character and
    // re-read the rest of the run each time: quadratic, minutes for one
    // crafted 5 MB line, under the vault locks. Every start in a run ends at
    // the same place, so the first one matches whenever any does. The match
    // therefore includes whatever is joined to the front of the token; the
    // `token` group is what may be masked and shown.
    [GeneratedRegex(@"(?<![A-Za-z0-9_\-])(?>[A-Za-z0-9_\-]*?\b(?=eyJ))(?<token>eyJ[A-Za-z0-9_\-]{10,}\.eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,})")]
    private static partial Regex Jwt();

    // No leading \b, so compound names match too (openaiApiKey, client_secret,
    // accessToken, CF-Access-Client-Secret). An optional closing quote before
    // the separator, because the likeliest place for a key in this vault is a
    // plugin's JSON settings file — `"apiKey": "…"` — and the separator used
    // to have to follow the name directly, so every JSON key walked past.
    //
    // The separator is NOT a bare `\s*[:=]\s*`. In shell and env syntax,
    // whitespace AFTER `=` ends the assignment: `-e DB_PASSWORD= name` sets
    // an EMPTY variable and `name` is the next argument. A trailing `\s*`
    // skipped that space and read the next token as the value — a docker
    // container name refused every vault commit for hours (2026-09-26). So
    // whitespace follows `=` only when it also precedes it (INI:
    // `key = value`) or a quote opens the value (`KEY= "value"`); `:` keeps
    // its free spacing (YAML, JSON).
    //
    // The value is NOT an absolute path under a well-known root. A note that
    // records WHERE a credential lives is the opposite of a leak, and the
    // forms that say so put the path right after the name: systemd's
    // `LoadCredential=gh-token:/etc/app/gh-token`, a compose secret mount
    // `./token:/run/secrets/api-token`, `token: /var/lib/app/token`. `/` has to
    // stay in the value class (base64), so such a path read as a 28-character
    // key and refused every vault commit for ninety minutes (2026-12-21).
    // The exemption is the ROOT LIST, deliberately not "starts with `/`": one
    // base64 secret in 64 starts with `/`, and about half of those hold a
    // second one, so a shape test would wave real keys through. A secret
    // opening with `/etc/` by chance is one in a billion. The roots are
    // case-sensitive inside a case-insensitive pattern for the same reason.
    [GeneratedRegex("""(?i)(api[_-]?key|secret|token|passwd|password)["']?(?:\s*:\s*["']?|=["']?|\s+=\s*["']?|=\s+["'])(?!(?-i:/(?:etc|run|var|opt|usr|srv|mnt|tmp|home|root|proc|sys|dev|data|config|secrets|Users|Volumes|volume[0-9]+)/))[A-Za-z0-9_\-/+]{20,}""")]
    private static partial Regex ApiKeyLike();

    [GeneratedRegex(@"\b(sk-[A-Za-z0-9_\-]{20,}|Bearer\s+[A-Za-z0-9_\-\.=]{30,})")]
    private static partial Regex BearerToken();

    /// <summary>Scan one file's text; line numbers are 1-based.</summary>
    public static IReadOnlyList<Finding> Scan(string file, string content)
    {
        var findings = new List<Finding>();
        var lines = content.Split('\n');
        for (var i = 0; i < lines.Length; i++)
        {
            foreach (var (kind, pattern) in Patterns)
            {
                var match = pattern.Match(lines[i]);
                if (!match.Success)
                    continue;
                var token = match.Groups["token"];
                findings.Add(new Finding(file, i + 1, kind, Mask(token.Success ? token.Value : match.Value)));
            }
        }
        return findings;
    }

    /// <summary>Enough to locate the hit, never enough to reconstruct it.</summary>
    /// <summary>
    /// Enough to IDENTIFY the finding (which token type, roughly where),
    /// never enough to reconstruct it: 4 leading chars — which for most
    /// token formats is just the recognizable prefix (AKIA, ghp_, xoxb) —
    /// plus the length. The old 8+2 shape leaked 10 of 13 chars of a short
    /// secret to anyone who could read the refusal message.
    /// </summary>
    private static string Mask(string value) =>
        $"{value[..Math.Min(4, value.Length)]}… ({value.Length} chars)";
}
