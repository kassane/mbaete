/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.ui;

import core.sys.posix.sys.ioctl : TIOCGWINSZ, ioctl, winsize;
import core.thread : Thread;
import core.time : Duration, msecs;
import std.array : join, replicate;
import std.format : format;
import std.math : fmod;
import std.process : environment;
import std.stdio : File, stderr, stdout;
import std.string : indexOf, splitLines, strip, toLower;

import mbaete.markdown : highlightMarkdown;
import mbaete.sanitize : stripControls;
import mbaete.tokens : truncateBytes;

version (Posix) import core.sys.posix.unistd : isatty;

/++
Presentation layer: what a run prints around the answer. Formatters
return text and never write, so every layout is unit-tested; only the
tty probes touch the process, and the wordmark's gradient is the one
exception -- it redraws itself in place, like the spinner. Color
follows the usual contract, off unless the stream is a terminal,
NO_COLOR is unset and TERM is not
dumb (no-color.org). Symbols stay in the output either way, so a
captured log of a colored session still reads.

The layout is our own: a wordmark reflected on its horizon, a context gauge opening
each turn, a call marked and its result dimmed, and a bar on model
text. Spinners and markdown rendering wait for a live display and a
renderer.
+/

/// Env var that disables color whatever its value.
enum noColorEnv = "NO_COLOR";
/// Env var naming the terminal type.
enum termEnv = "TERM";
/// Env var that turns the decorative animations off when it names one.
enum animationsEnv = "MBAETE_ANIMATIONS";
/// Words in the animations env var that mean off.
private enum string[] animationsOff = ["0", "off", "no", "false"];
/// Terminal type that means no styling at all.
enum dumbTerm = "dumb";
/// Prompt marker before user input.
enum promptMark = ">>>";
/// Esc abandons the line being typed; Ctrl-C interrupts. Neither quits.
enum escapeKey = "\x1b";
/// The dim line an interrupted turn or an abandoned line leaves behind.
enum interruptedText = "interrupted";
/// Marker for a tool call the model asked for.
enum toolCallMark = "▶";
/// Marker for a tool result that came back.
enum toolOkMark = "✓";
/// Bar in front of every line of model text.
enum answerBar = "│";
/// Cells the answer's bar row takes: two spaces, the bar, a space.
enum size_t answerBarCells = 4;
/// Narrowest an answer may wrap, whatever the window says.
enum size_t minAnswerWidth = 20;
/// Columns assumed when the terminal will not say.
enum size_t fallbackColumns = 80;
/// Cells across the context gauge.
enum gaugeCells = 24;
/// Filled cell of the context gauge.
enum gaugeOn = "█";
/// Empty cell of the context gauge.
enum gaugeOff = "░";
/// Percent of the window at which the gauge turns yellow.
enum gaugeWarmPercent = 50;
/// Percent of the window at which the gauge turns red.
enum gaugeHotPercent = 75;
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
/// Densities of the wordmark's reflection, nearest the horizon first:
/// the mirror thins the way a reflection leaves the surface it stands on.
enum string[] reflectionShades = ["▓", "▒"];
/// Seconds in one millisecond, for the elapsed-time line.
enum millisPerSecond = 1000;

private enum ansiReset = "\033[0m";
private enum ansiBold = "\033[1m";
private enum ansiDim = "\033[2m";
private enum ansiGreen = "\033[32m";
private enum ansiYellow = "\033[33m";
private enum ansiRed = "\033[31m";
private enum ansiMagenta = "\033[35m";
private enum ansiCyan = "\033[36m";
/// Cursor up by the banner's lines, to rewrite them in place.
private enum bannerUpFormat = "\033[%sA";
/// Erase from the cursor to the end of the screen.
private enum eraseBelow = "\033[J";

/// One end of the wordmark's color ramp.
private struct Rgb
{
    ubyte r, g, b;
}

private enum rampFrom = Rgb(0xe0, 0x54, 0x2b); // urucum, annatto red
private enum rampTo = Rgb(0xf3, 0xc2, 0x50); // wattle gold

/// The wordmark, block letters, one row per line.
private static immutable string[] logo = [
    "█   █ ████    █   █████ █████ █████",
    "██ ██ █   █  █ █  █       █   █    ",
    "█ █ █ █   █ █   █ █████   █   █████",
    "█   █ ████  █████ █       █   █    ",
    "█   █ █   █ █   █ █       █   █    ",
    "█   █ ████  █   █ █████   █   █████"
];

/// Frames the wordmark's gradient flows through before it settles.
enum bannerFrames = 12;
/// Gradient cycles those frames cover, shifting the ramp sideways.
enum bannerCycles = 1.5;
/// Milliseconds each frame holds before the next one lands.
enum bannerFrameMillis = 16;
/// Lines the banner spans: the wordmark, its horizon, its reflection.
enum bannerLineCount = logo.length + 1 + reflectionShades.length;

/// True when the stream is a terminal.
bool isTerminal(File stream)
{
    version (Posix)
        return isatty(stream.fileno()) != 0;
    else
        return false;
}

/// Set once from the flags: --color forces the stderr console,
/// --no-color silences every stream.
private bool forceStderrColor;
private bool disableColor;

/// Carry the --color / --no-color decisions into the color contract.
void colorPolicy(const bool force, const bool disable)
{
    forceStderrColor = force;
    disableColor = disable;
}

/// Styling for a stream: a terminal, with NO_COLOR unset and TERM sane.
/// A forced stderr beats NO_COLOR the way the reference's console
/// does; a dumb terminal still has no color to force.
bool colorFor(File stream)
{
    if (disableColor)
        return false;
    if (forceStderrColor && stream.fileno() == stderr.fileno())
        return environment.get(termEnv) != dumbTerm;
    if (environment.get(noColorEnv).length)
        return false;
    if (environment.get(termEnv) == dumbTerm)
        return false;
    return isTerminal(stream);
}

/// Whether the reference's console writes to this stream: a real
/// terminal, or stderr with --color forcing output into a pipe.
bool consoleWrites(File stream)
{
    return isTerminal(stream)
        || (forceStderrColor && stream.fileno() == stderr.fileno());
}

/// Whether the decorative animations may play: the env var is unset
/// or truthy, read live so a change takes effect immediately. The
/// caller has already checked that the stream wants color.
bool animationsEnabled()
{
    const setting = strip(environment.get(animationsEnv, "1")).toLower;
    foreach (const off; animationsOff)
        if (setting == off)
            return false;
    return true;
}

/// The wordmark standing on its horizon, ramped across its width, with
/// the reflection that thins as it leaves that surface. The horizon is
/// dim: the art carries the color, the line holds it. `phase` slides
/// the ramp along the wordmark; zero settles it where it stands.
string banner(const bool color, const double phase = 0)
{
    const horizon = paint(ansiDim, "\u2500".replicate(logoWidth), color);
    string[] rows;
    foreach (const row; logo)
        rows ~= rampRow(row, color, phase);
    rows ~= horizon;
    foreach (const k; 0 .. reflectionShades.length)
        rows ~= reflectionRow(logo[$ - 1 - k], reflectionShades[k], color, phase);
    return rows.join("\n");
}

/// One frame of the wordmark's gradient: `frame` counts up to
/// `bannerFrames`, and the last frame is the settled banner the loop
/// leaves on screen.
string bannerFrame(const bool color, const size_t frame)
{
    if (frame + 1 >= bannerFrames)
        return banner(color);
    immutable phase = (1.0 - cast(double) frame / (bannerFrames - 1)) * bannerCycles;
    return banner(color, phase);
}

/// Play the wordmark's gradient in place, one frame every
/// `bannerFrameMillis`, then leave the settled banner standing.
/// Animation needs a real terminal: without one, without color, or
/// with the animations off, it writes the settled banner once.
void animateBanner(File stream, const bool color)
{
    if (!color || !isTerminal(stream) || !animationsEnabled())
    {
        stream.writeln(banner(color));
        return;
    }
    stream.writeln(bannerFrame(color, 0));
    const up = format(bannerUpFormat, bannerLineCount);
    foreach (frame; 1 .. bannerFrames)
    {
        Thread.sleep(bannerFrameMillis.msecs);
        stream.write(up, eraseBelow, bannerFrame(color, frame), "\n");
    }
}

/// One row of the wordmark: each block carries its column's color, the
/// gaps stay blank.
private string rampRow(const(string) row, const bool color, const double phase = 0)
{
    if (!color)
        return row;
    string line;
    size_t col;
    foreach (const dchar ch; row)
    {
        if (ch == ' ')
        {
            line ~= ' ';
        }
        else
        {
            const c = ramp(col, phase);
            line ~= format("\033[38;2;%s;%s;%sm%s%s", c.r, c.g, c.b, ch, ansiReset);
        }
        col++;
    }
    return line;
}

/// One row of the reflection: the mirrored blocks in a density that
/// thins with distance from the horizon, dimmed against the wordmark.
private string reflectionRow(const(string) src, const(string) shade, const bool color,
    const double phase = 0)
{
    string line;
    size_t col;
    foreach (const dchar ch; src)
    {
        if (ch == ' ')
        {
            line ~= ' ';
        }
        else if (!color)
        {
            line ~= shade;
        }
        else
        {
            const c = ramp(col, phase);
            line ~= format("\033[2;38;2;%s;%s;%sm%s%s", c.r, c.g, c.b, shade, ansiReset);
        }
        col++;
    }
    return line;
}

/// The line under the wordmark: what is running, how much room it has,
/// and how to leave.
string header(const(string) model, const size_t windowTokens, const bool color)
{
    return paint(ansiDim, format("mbaete \u00b7 %s \u00b7 %s tok window \u00b7 Ctrl-C interrupts \u00b7 Ctrl-D to quit",
            stripControls(model), windowTokens), color);
}

/// The prompt shown before reading input.
string prompt(const bool color)
{
    return paint(ansiBold ~ ansiCyan, promptMark, color) ~ " ";
}

/// The submitted prompt, left in scrollback when the terminal driver
/// cannot echo it back: the marker the user saw, then the line itself.
string promptEcho(const(string) text, const bool color)
{
    return prompt(color) ~ paint(ansiBold ~ ansiCyan, stripControls(text), color);
}

/// Model text behind a left bar, one bar per line.
string answerBlock(const(string) text, const bool color)
{
    return barBlock(stripControls(text), color);
}

/// The same, laid out by the reference's markdown highlighter at the
/// window's width; color carries the styling through.
string answerBlock(const(string) text, const bool color, File stream)
{
    return barBlock(highlightMarkdown(text, color, answerWidth(stream)), color);
}

/// Lines already stripped or colored behind the left bar: stripping
/// here would eat the escapes a highlight just wrote.
private string barBlock(const(string) text, const bool color)
{
    const bar = "  " ~ paint(ansiDim ~ ansiCyan, answerBar, color);
    string[] rows;
    foreach (const line; text.splitLines)
        rows ~= line.length ? bar ~ " " ~ line : bar;
    return rows.join("\n");
}

/// Columns the answer wraps at: the window minus the bar, held to
/// the floor when the terminal is narrow or will not say.
private size_t answerWidth(File stream)
{
    const cols = streamWidth(stream);
    const span = cols ? cols : fallbackColumns;
    const usable = span > answerBarCells ? span - answerBarCells : 0;
    return usable > minAnswerWidth ? usable : minAnswerWidth;
}

/// libc's TIOCGWINSZ on the stream's descriptor: the pointer is
/// handed to the kernel for the call and comes straight back, which
/// is what the safety rules cannot see through a variadic prototype.
private ushort streamWidth(File stream) @trusted
{
    winsize size;
    if (ioctl(stream.fileno, TIOCGWINSZ, &size) == 0)
        return size.ws_col;
    return 0;
}

/// A tool call about to run: mark and name, arguments clipped below.
string callBlock(const(string) name, const(string) args, const bool color)
{
    string line = "  " ~ paint(ansiMagenta, toolCallMark ~ " " ~ stripControls(name), color);
    if (args.length)
        line ~= "\n" ~ subIndent ~ paint(ansiDim,
            clip(firstLine(stripControls(args)), toolArgsChars), color);
    return line;
}

/// A tool result: mark, name and elapsed time, preview clipped below.
string resultBlock(const(string) name, const Duration elapsed,
    const(string) result, const bool color)
{
    const seconds = elapsed.total!"msecs" / cast(double) millisPerSecond;
    string text = "  " ~ toolOkMark ~ " " ~ stripControls(name) ~ format(" %.1fs", seconds);
    const preview = firstLine(stripControls(result));
    if (preview.length)
        text ~= "\n" ~ subIndent ~ clip(preview, resultPreviewChars);
    return paint(ansiDim, text, color);
}

/// The turn line: which turn, how much of the window the conversation
/// already claims, and a gauge for it. The gauge is the house style,
/// block cells like the wordmark, green while there is room and yellow
/// then red as the window fills. It counts the conversation before any
/// of it is pruned, which is the number that gets a run into trouble.
string turnRule(const size_t turn, const size_t usedTokens,
    const size_t allowedTokens, const bool color)
{
    const percent = allowedTokens ? usedTokens * 100 / allowedTokens : 0;
    const filled = allowedTokens ? usedTokens * gaugeCells / allowedTokens : 0;
    const on = filled < gaugeCells ? filled : gaugeCells;
    const pressure = percent >= gaugeHotPercent ? ansiRed : percent >= gaugeWarmPercent ? ansiYellow
        : ansiGreen;
    return format("turn %s ", turn)
        ~ paint(pressure, gaugeOn.replicate(on), color)
        ~ paint(ansiDim, gaugeOff.replicate(gaugeCells - on), color)
        ~ paint(ansiDim, format(" %s/%s tok", usedTokens, allowedTokens), color);
}

/// The line a stopped turn or an abandoned read leaves on the chrome.
string interruptedLine(const bool color)
{
    return paint(ansiDim, interruptedText, color);
}

/// What an idle Ctrl-C says when it wants to be pressed once more.
enum quitHintText = "press Ctrl-C again or Ctrl-D to quit";

/// A nudge, quieter than an error and just as control-free.
string hintLine(const(string) text, const bool color)
{
    return paint(ansiDim, stripControls(text), color);
}

/// A failure, said once and said loudly; terminal controls never pass.
string errorBlock(const(string) text, const bool color)
{
    return paint(ansiBold ~ ansiRed, stripControls(text), color);
}

/// Something went around the target: yellow, never red, and stripped.
string warningBlock(const(string) text, const bool color)
{
    return paint(ansiBold ~ ansiYellow, stripControls(text), color);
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
    /// Skip the per-turn request spinner: while a batch of side loops
    /// runs, one outside spinner owns the line.
    bool quiet;
    /// Turn and tool events for a live progress board; null stays silent.
    void delegate(size_t turn, const(string) tool) onEvent;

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
        progress.writeln(paint(ansiDim, contextPrefix ~ detail, color));
    }

    /// A failure: said on the run's own stream, and said loudly.
    void error(const(string) text)
    {
        progress.writeln(errorBlock(text, color));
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
    return text.length <= limit ? text : truncateBytes(text, limit) ~ "...";
}

/// Dim, bold or plain: styling only ever wraps whole runs.
private string paint(const(string) code, const(string) text, const bool color)
{
    return color && text.length ? code ~ text ~ ansiReset : text;
}

/// Ramp position for one column of the wordmark, slid along it by
/// `phase` cycles and folded back at the far end, so the ramp's two
/// colors never meet in a hard seam.
private Rgb ramp(const size_t col, const double phase = 0)
{
    const span = logoWidth > 1 ? logoWidth - 1 : 1;
    auto t = cast(double)(col < span ? col : span) / span;
    if (phase != 0)
    {
        t = fmod(t + phase, 2.0);
        if (t > 1.0)
            t = 2.0 - t;
    }
    return Rgb(cast(ubyte)(rampFrom.r + (rampTo.r - rampFrom.r) * t),
        cast(ubyte)(rampFrom.g + (rampTo.g - rampFrom.g) * t),
        cast(ubyte)(rampFrom.b + (rampTo.b - rampFrom.b) * t));
}

version (unittest)
{
    import std.algorithm : canFind, count;
    import core.time : msecs;

    @("wordmark renders plain or fully ramped, never half-styled")
    unittest
    {
        const plain = banner(false);
        assert(plain.canFind("█"));
        assert(!plain.canFind("\033"));
        // six rows of letters, the horizon, then the reflection
        const lines = plain.splitLines;
        assert(lines.length == 6 + 1 + reflectionShades.length);
        assert(lines[6] == "\u2500".replicate(logoWidth));
        // the mirror carries the shape of the word, densest at the horizon
        assert(lines[7].canFind("▓") && lines[8].canFind("▒"));
        assert(lines[7].length == lines[5].length);
        assert(lines[8].length == lines[4].length);
        const ramped = banner(true);
        assert(ramped.canFind("\033[38;2;"));
        assert(ramped.canFind("\033[0m"));
        // the reflection is dimmed against the wordmark
        assert(ramped.canFind("\033[2;38;2;"));
    }

    @("gradient frames sweep the ramp, then settle on the banner itself")
    unittest
    {
        const settled = banner(true);
        assert(bannerFrame(true, 0) != settled);
        assert(bannerFrame(true, bannerFrames - 1) == settled);
        assert(bannerFrame(true, bannerFrames) == settled);
        // every frame spans the lines the in-place rewrite will cross
        foreach (frame; 0 .. bannerFrames)
            assert(bannerFrame(true, frame).splitLines.length == bannerLineCount);
        // the sweep carries the first block of the wordmark along with it
        const first = (const string text)
        {
            const start = text.indexOf("\033[38;2;");
            assert(start >= 0);
            return text[start .. text.indexOf('m', start)];
        };
        assert(first(bannerFrame(true, 0)) != first(bannerFrame(true, bannerFrames / 2)));
        // without color there is nothing to sweep: every frame is the banner
        foreach (frame; 0 .. bannerFrames)
            assert(bannerFrame(false, frame) == banner(false));
    }

    @("the animations env var gates the decoration")
    unittest
    {
        const saved = environment.get(animationsEnv);
        scope (exit)
        {
            if (saved.length)
                environment[animationsEnv] = saved;
            else
                environment.remove(animationsEnv);
        }
        environment.remove(animationsEnv);
        assert(animationsEnabled()); // unset: on
        environment[animationsEnv] = "0";
        assert(!animationsEnabled());
        environment[animationsEnv] = "OFF";
        assert(!animationsEnabled());
        environment[animationsEnv] = "yes";
        assert(animationsEnabled());
        environment[animationsEnv] = "  ";
        assert(animationsEnabled()); // blank is not one of the off words
    }

    @("a stream that is not a terminal gets no color")
    unittest
    {
        auto tmp = File.tmpfile();
        assert(!isTerminal(tmp));
        assert(!colorFor(tmp));
    }

    @("the color flags beat the environment the way the reference does")
    unittest
    {
        const savedNoColor = environment.get(noColorEnv);
        const savedTerm = environment.get(termEnv);
        scope (exit)
        {
            if (savedNoColor.length)
                environment[noColorEnv] = savedNoColor;
            else
                environment.remove(noColorEnv);
            if (savedTerm.length)
                environment[termEnv] = savedTerm;
            else
                environment.remove(termEnv);
            colorPolicy(false, false);
        }
        environment.remove(noColorEnv);
        environment[termEnv] = "xterm-256color";
        colorPolicy(true, false);
        assert(colorFor(stderr));      // forced: ignores isatty and NO_COLOR
        environment[noColorEnv] = "1";
        assert(colorFor(stderr));      // --color beats NO_COLOR
        assert(consoleWrites(stderr)); // and opens the console to the pipe
        environment[termEnv] = dumbTerm;
        assert(!colorFor(stderr));     // a dumb terminal still wins
        colorPolicy(false, true);
        assert(!colorFor(stderr) && !colorFor(stdout)); // silences every stream
        assert(consoleWrites(stderr) == isTerminal(stderr)); // writes follow the tty
    }

    @("model text sits behind a bar on every line")
    unittest
    {
        assert(answerBlock("a\nb", false) == "  │ a\n  │ b");
        assert(answerBlock("a", true).canFind("\033[36m"));
        assert(answerBlock("a\n\nb", false).splitLines.length == 3);
    }

    @("the answer wraps at the window and carries the highlighter's color")
    unittest
    {
        auto tmp = File.tmpfile();
        const shown = answerBlock("# head\n", true, tmp);
        assert(shown.canFind("\033[1m# head\033[0m") && shown.canFind(answerBar));
        assert(answerBlock("# head\n", false, tmp) == answerBlock("# head\n", false));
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

    @("a call stays visible while its result reads dimmed")
    unittest
    {
        const shown = callBlock("read_file", "", true);
        assert(shown.canFind("\033[35m") && !shown.canFind("\033[2m"));
        const aside = resultBlock("read_file", 300.msecs, "ok", true);
        assert(aside.canFind("\033[2m"));
    }

    @("the prompt is plain ASCII and the echo repeats the line")
    unittest
    {
        assert(prompt(false) == ">>> ");
        assert(prompt(true).canFind("\033[36m"));
        assert(promptEcho("hello", false) == ">>> hello");
        assert(promptEcho("hello", true).canFind("\033[1m"));
    }

    @("interrupt is a dim stop line and the header says what the keys do")
    unittest
    {
        assert(interruptedLine(false) == interruptedText);
        assert(interruptedLine(true).canFind("\033[2m"));
        assert(header("m", 100, false).canFind("Ctrl-C interrupts"));
        assert(header("m", 100, false).canFind("Ctrl-D to quit"));
    }

    @("foreign text is inert wherever it is rendered")
    unittest
    {
        const injected = "\x1b[2Kboom\x07";
        assert(!answerBlock(injected, false).canFind("\x1b[2K"));
        assert(!callBlock("read_file", injected, false).canFind("\x1b[2K"));
        assert(!resultBlock("read_file", 0.msecs, injected, false).canFind("\x1b[2K"));
        assert(!header(injected, 100, false).canFind("\x1b[2K"));
        assert(!promptEcho(injected, false).canFind("\x1b[2K"));
        assert(answerBlock(injected, false).canFind("boom"));
    }

    @("failures are red and bold")
    unittest
    {
        assert(errorBlock("error: boom", false) == "error: boom");
        const loud = errorBlock("error: boom", true);
        assert(loud.canFind("\033[31m") && loud.canFind("\033[1m"));
    }

    @("the turn line names the turn and gauges the window")
    unittest
    {
        const rule = turnRule(3, 1_234, 30_768, false);
        assert(rule.canFind("turn 3") && rule.canFind("1234/30768"));
        assert(rule.canFind("░") && !rule.canFind("\033"));
        assert(turnRule(3, 15_384, 30_768, false).canFind("█")); // half full

        // green under half, yellow under three quarters, red past it
        assert(turnRule(1, 5_000, 30_768, true).canFind("\033[32m"));
        assert(turnRule(1, 18_000, 30_768, true).canFind("\033[33m"));
        assert(turnRule(1, 25_000, 30_768, true).canFind("\033[31m"));
        assert(turnRule(1, 40_000, 30_768, false).count("█") == gaugeCells);
    }

    @("progress lines carry the context prefix")
    unittest
    {
        auto tmp = File.tmpfile();
        auto view = TurnView(tmp, false, false);
        view.context("1 tool results pruned");
        view.error("warning: max turns reached, agent stopped.");
        tmp.rewind();
        assert(tmp.readln().strip == "context> 1 tool results pruned");
        assert(tmp.readln().strip == "warning: max turns reached, agent stopped.");
    }
}
