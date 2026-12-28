using ModelContextProtocol.Protocol;

namespace Knapper.Mcp.Tools;

/// <summary>
/// Holds a tool call's log line until its response has been serialized, so
/// the line can carry the response's size. <see cref="ToolSupport"/> knows the
/// outcome but runs BEFORE the SDK turns the result into a text block; the
/// tools/call filter (Program.cs) sees the finished block but not the
/// outcome. Measuring in <see cref="ToolSupport"/> instead would mean
/// serializing every result twice, and would measure a copy of the payload
/// rather than the one the client gets.
///
/// <see cref="AsyncLocal{T}"/> for the reason given on
/// <see cref="CallingClient"/>. It holds a mutable object because a value the
/// tool body assigned would not flow back OUT to the filter.
/// </summary>
internal sealed class PendingCallLog
{
    private static readonly AsyncLocal<PendingCallLog?> Ambient = new();

    /// <summary>Null when no filter is in the path; the caller then logs at once.</summary>
    internal static PendingCallLog? Current => Ambient.Value;

    /// <summary>Writes the line. Null means the size is unknown, never zero.</summary>
    internal Action<int?>? Write { get; set; }

    /// <summary>
    /// Runs the call and then writes its line, on the failure path too: a
    /// call whose result never materialized must still be logged.
    /// </summary>
    internal static async ValueTask<CallToolResult> Around(Func<ValueTask<CallToolResult>> call)
    {
        var pending = new PendingCallLog();
        Ambient.Value = pending;
        int? chars = null;
        try
        {
            var result = await call();
            chars = TextChars(result);
            return result;
        }
        finally
        {
            pending.Write?.Invoke(chars);
        }
    }

    /// <summary>
    /// The text block's length in characters, JSON escaping included: what a
    /// client's output cap is measured against. The length only; no content
    /// may reach the log.
    /// </summary>
    internal static int TextChars(CallToolResult result) =>
        result.Content?.OfType<TextContentBlock>().Sum(block => block.Text.Length) ?? 0;
}
