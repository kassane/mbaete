module mbaete.ui;

import core.time : Duration;
import std.array : join;
import std.format : format;
import std.process : environment;
import std.stdio : File;
import std.string : indexOf, splitLines, strip;

import mbaete.tokens : truncateToTokens;

version (Posix)
    import core.sys.posix.unistd : isatty;

/++
Presentation layer: what a run prints around the answer. Formatters
return text and never write, so every layout is unit-tested; only the
tty probes touch the process. Color follows the usual contract, off
unless the stream is a terminal, NO_COLOR is unset and TERM is not
dumb (no-color.org). Symbols stay in the output either way, so a
captured log of a colored session still reads.

Layout follows the reference's fmt module: the wordmark, the turn
rule, tool call and result lines, and a left bar on model text.
Spinners and markdown rendering wait for a live display and a
renderer.
+/

/// Env var that disables color whatever its value.
enum noColorEnv = "NO_COLOR";
/// Env var naming the terminal type.
enum termEnv = "TERM";
/// Terminal type that means no styling at all.
enum dumbTerm = "dumb";
/// Prompt marker before user input.
enum promptMark = "❯";
/// Marker for a tool call the model asked for.
enum toolCallMark = "▶";
/// Marker for a tool result that came back.
enum toolOkMark = "✓";
/// Bar in front of every line of model text.
enum answerBar = "│";
/// Prefix on a context-sizing line.
enum contextPrefix = "context> ";
/// Indent under a call or result line.
enum subIndent = "    ";
/// Bytes of a tool's arguments one line shows.
enum toolArgsChars = 160;
/// Bytes of a tool result one line shows.
enum resultPreviewChars = 200;
/// Width of the wordmark, which sets the color ramp's span.
enum logoWidth = 35;
/// Seconds in one millisecond, for the elapsed-time line.
enum millisPerSecond = 1000;

private enum ansiReset = "\033[0m";
private enum ansiBold = "\033[1m";
private enum ansiDim = "\033[2m";
private enum ansiBlue = "\033[34m";
private enum ansiGreen = "\033[32m";
private enum ansiMagenta = "\033[35m";
private enum ansiCyan = "\033[36m";

/// One end of the wordmark's color ramp.
private struct Rgb
{
    ubyte r, g, b;
}

private enum rampFrom = Rgb(0x22, 0xd3, 0xee); // cyan
private enum rampTo = Rgb(0xe8, 0x79, 0xf9); // magenta

/// The wordmark, block letters, one row per line.
private static immutable string[] logo = [
    "█   █ ████   ███  █████ █████ █████",
    "██ ██ █   █ █   █ █       █   █",
    "█ █ █ █   █ █   █ ████    █   ████",
    "█   █ ████  █████ █       █   █",
    "█   █ █   █ █   █ █       █   █",
    "█   █ ████  █   █ █████   █   █████"
];

/// True when the stream is a terminal.
bool isTerminal(File stream)
{
    version (Posix)
        return isatty(stream.fileno()) != 0;
    else
        return false;
}

/// Styling for a stream: a terminal, with NO_COLOR unset and TERM sane.
bool colorFor(File stream)
{
    if (environment.get(noColorEnv).length)
        return false;
    if (environment.get(termEnv) == dumbTerm)
        return false;
    return isTerminal(stream);
}

/// The wordmark, ramped across its width when color is on.
string banner(const bool color)
{
    if (!color)
        return logo.join("\n");
    string[] rows;
    foreach (const row; logo)
    {
        string line;
        foreach (const col, const ch; row)
        {
            if (ch == ' ')
            {
                line ~= ' ';
                continue;
            }
            const c = ramp(col);
            line ~= format("\033[38;2;%s;%s;%sm%s%s", c.r, c.g, c.b, ch, ansiReset);
        }
        rows ~= line;
    }
    return rows.join("\n");
}

/// The prompt shown before reading input.
string prompt(const bool color)
{
    return paint(ansiGreen ~ ansiBold, promptMark, color) ~ " ";
}

/// Model text behind a left bar, one bar per line.
string answerBlock(const(string) text, const bool color)
{
    const bar = "  " ~ paint(ansiBlue, answerBar, color);
    string[] rows;
    foreach (const line; text.splitLines)
        rows ~= line.length ? bar ~ " " ~ line : bar;
    return rows.join("\n");
}

/// A tool call about to run: mark and name, arguments clipped below.
string callBlock(const(string) name, const(string) args, const bool color)
{
    string line = "  " ~ paint(ansiMagenta, toolCallMark ~ " " ~ name, color);
    if (args.length)
        line ~= "\n" ~ subIndent ~ paint(ansiDim,
            clip(firstLine(args), toolArgsChars), color);
    return line;
}

/// A tool result: mark, name and elapsed time, preview clipped below.
string resultBlock(const(string) name, const Duration elapsed,
    const(string) result, const bool color)
{
    const seconds = elapsed.total!"msecs" / cast(double) millisPerSecond;
    string line = "  " ~ paint(ansiGreen, toolOkMark ~ " " ~ name, color)
        ~ " " ~ paint(ansiDim, format("%.1fs", seconds), color);
    const preview = firstLine(result);
    if (preview.length)
        line ~= "\n" ~ subIndent ~ paint(ansiDim,
            clip(preview, resultPreviewChars), color);
    return line;
}

/// The turn separator: which turn, and where the conversation stands
/// against the prompt allowance, counted the way the budget counts it
/// before any of it is pruned.
string turnRule(const size_t turn, const size_t usedTokens,
    const size_t allowedTokens, const bool color)
{
    return paint(ansiCyan, format("── turn %s · ~%s/%s tok ──",
        turn, usedTokens, allowedTokens), color);
}

/++
Where one run reports itself, and how. Progress goes to progress
(stderr in task mode, stdout in the REPL); the final answer is printed
by the caller, not here.
+/
struct TurnView
{
    /// Progress stream: stderr in task mode, stdout in the REPL.
    File progress;
    /// Run the full thinking sanitizer instead of the light head pass.
    bool cleanThinking;
    /// Style progress lines when the stream is a terminal.
    bool color;

    /// One plain progress line.
    void line(const(string) text)
    {
        progress.writeln(text);
    }

    /// Model text between tool calls, behind the left bar.
    void answer(const(string) text)
    {
        progress.writeln(answerBlock(text, color));
    }

    /// A tool call about to run, arguments clipped.
    void toolCall(const(string) name, const(string) args)
    {
        progress.writeln(callBlock(name, args, color));
    }

    /// A tool result, with how long it took and a clipped preview.
    void toolResult(const(string) name, const Duration elapsed,
        const(string) result)
    {
        progress.writeln(resultBlock(name, elapsed, result, color));
    }

    /// What the context sizing did this turn.
    void context(const(string) detail)
    {
        progress.writeln(contextPrefix ~ detail);
    }
}

/// First line of text, or all of it when there is no newline.
private string firstLine(const(string) text)
{
    const end = indexOf(text, '\n');
    return end < 0 ? text : text[0 .. end];
}

/// Text capped at limit bytes plus an ellipsis, never mid-codepoint.
private string clip(const(string) text, const size_t limit)
{
    return text.length <= limit ? text : truncateToTokens(text, limit) ~ "...";
}

/// Dim, bold or plain: styling only ever wraps whole runs.
private string paint(const(string) code, const(string) text, const bool color)
{
    return color ? code ~ text ~ ansiReset : text;
}

/// Ramp position for one column of the wordmark.
private Rgb ramp(const size_t col)
{
    const span = logoWidth > 1 ? logoWidth - 1 : 1;
    const t = cast(double) (col < span ? col : span) / span;
    return Rgb(cast(ubyte) (rampFrom.r + (rampTo.r - rampFrom.r) * t),
        cast(ubyte) (rampFrom.g + (rampTo.g - rampFrom.g) * t),
        cast(ubyte) (rampFrom.b + (rampTo.b - rampFrom.b) * t));
}

version (unittest)
{
    import std.algorithm : canFind;
    import std.array : replicate;
    import core.time : msecs;

    @("wordmark renders plain or fully ramped, never half-styled")
    unittest
    {
        const plain = banner(false);
        assert(plain.canFind("█"));
        assert(!plain.canFind("\033"));
        assert(plain.splitLines.length == 6);
        const ramped = banner(true);
        assert(ramped.canFind("\033[38;2;"));
        assert(ramped.canFind("\033[0m"));
    }

    @("a stream that is not a terminal gets no color")
    unittest
    {
        auto tmp = File.tmpfile();
        assert(!isTerminal(tmp));
        assert(!colorFor(tmp));
    }

    @("model text sits behind a bar on every line")
    unittest
    {
        assert(answerBlock("a\nb", false) == "  │ a\n  │ b");
        assert(answerBlock("a", true).canFind("\033[34m"));
        assert(answerBlock("a\n\nb", false).splitLines.length == 3);
    }

    @("tool lines carry marks, elapsed time and a clipped preview")
    unittest
    {
        const call = callBlock("read_file", "{\"file_path\":\"x\"}", false);
        assert(call.canFind("▶ read_file") && call.canFind("file_path"));

        const result = resultBlock("read_file", 300.msecs, "first\nmore", false);
        assert(result.canFind("✓ read_file") && result.canFind("0.3s"));
        assert(result.canFind("first") && !result.canFind("more"));

        const huge = resultBlock("read_file", 0.msecs, "x".replicate(500), false);
        assert(huge.canFind("..."));
        assert(huge.length < 500);
    }

    @("the turn rule names the turn and the allowance")
    unittest
    {
        const rule = turnRule(3, 1_234, 30_768, false);
        assert(rule.canFind("turn 3") && rule.canFind("1234/30768"));
        assert(!rule.canFind("\033") && turnRule(1, 1, 1, true).canFind("\033[36m"));
    }

    @("progress lines carry the context prefix")
    unittest
    {
        auto tmp = File.tmpfile();
        auto view = TurnView(tmp, false, false);
        view.context("1 tool results pruned");
        tmp.rewind();
        assert(tmp.readln().strip == "context> 1 tool results pruned");
    }
}
