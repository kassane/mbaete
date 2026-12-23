/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.spinner;

import core.time : msecs;
import std.algorithm : endsWith, startsWith;
import core.atomic : atomicLoad, atomicStore;
import std.datetime : MonoTime;
import std.format : format;
import std.stdio : stderr;
import std.string : indexOf, strip;
import core.sync.mutex : Mutex;
import core.thread : Thread;

import mbaete.ui : colorFor, consoleWrites;

/// Redraws per second, so a frame steps well inside one tick.
enum spinnerRefreshHz = 16;
/// Milliseconds one spinner's frames step by, before the speed factor.
enum spinnerFrameMillis = 80;
/// Speed factor every phase animates at.
enum spinnerSpeed = 1.5;
/// Clear to the start of the line, then to its end: how a redraw erases
/// what it drew last time.
private enum lineClear = "\r\033[K";

private enum ansiReset = "\033[0m";
private enum ansiCyan = "\033[36m";
private enum ansiBlue = "\033[34m";
private enum ansiMagenta = "\033[35m";

/// Glyph tables, one frame per spinner style.
private immutable string[] dotsFrames =
    ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
private immutable string[] dots2Frames =
    ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"];
private immutable string[] dots3Frames =
    ["⠋", "⠙", "⠚", "⠞", "⠖", "⠦", "⠴", "⠲", "⠳", "⠓"];

/// A stretch of a request, and how it announces itself.
private struct SpinnerPhase
{
    double atSeconds; /// where the phase begins in a request's life
    immutable string[] frames; /// the glyph table while it runs
    string colorCode; /// the ANSI code the glyph wears
    string verb; /// what the display claims is happening
}

/// Ordered by `atSeconds`; the newest one past the clock is in effect.
private static immutable SpinnerPhase[] phases = [
    SpinnerPhase(0, dotsFrames, ansiCyan, "Thinking"),
    SpinnerPhase(3, dots2Frames, ansiCyan, "Reasoning"),
    SpinnerPhase(8, dots3Frames, ansiBlue, "Composing"),
    SpinnerPhase(15, dotsFrames, ansiMagenta, "Elaborating"),
    SpinnerPhase(25, dots2Frames, ansiBlue, "Refining"),
    SpinnerPhase(40, dots3Frames, ansiCyan, "Polishing"),
];

/// The parenthesized tail of a label, kept through every phase verb.
/// "Thinking (turn 2/5)" keeps " (turn 2/5)".
string labelSuffix(const string label)
{
    const at = label.indexOf('(');
    return at < 0 ? "" : " " ~ label[at .. $].strip();
}

/// An elapsed time as its reader counts it: seconds while they last,
/// minutes and seconds past a minute, hours past an hour.
private string elapsedText(const double seconds)
{
    const whole = cast(int) seconds;
    if (whole >= 3600)
        return format("%dh %dm %ds", whole / 3600, whole % 3600 / 60, whole % 60);
    if (whole >= 60)
        return format("%dm %ds", whole / 60, whole % 60);
    return format("%ds", whole);
}

/// The whole display line `seconds` into a request: the phase glyph,
/// the verb with its tail, and how long the wait has run.
string spinnerText(const double seconds, const string label, const bool color)
{
    size_t idx = 0;
    foreach (const i, const phase; phases)
        if (seconds >= phase.atSeconds)
            idx = i;
    const phase = phases[idx];
    const frame = cast(size_t)(seconds * spinnerSpeed * 1000 / spinnerFrameMillis)
        % phase.frames.length;
    const glyph = color ? phase.colorCode ~ phase.frames[frame] ~ ansiReset : phase.frames[frame];
    return format("%s  %s%s  %s", glyph, phase.verb, labelSuffix(label),
        elapsedText(seconds));
}

/++
The phase-cycling spinner shown on stderr while a request waits.

`start` animates only when the console writes to stderr: a terminal,
or --color forcing it into a pipe. Everywhere else it is a silent
no-op, so a piped run never gets a redraw line. `stop` is safe on
a spinner that never started: a turn that threw mid-request clears
whatever is on screen and takes nothing else down with it.
++/
final class Spinner
{
    private shared bool stopped;
    private Thread worker;
    private MonoTime epoch;
    private string label;
    private bool color;
    /// Guards `label`: a progress board on another thread retitles the
    /// spinner while the redraw thread reads it.
    private Mutex labelLock;

    /// The lock comes up with the spinner; a field initializer would be
    /// constant-folded into the pthread call.
    this()
    {
        labelLock = new Mutex;
    }

    /// Begin animating `label` on stderr.
    void start(const string label)
    {
        if (!consoleWrites(stderr))
            return;
        setLabel(label);
        this.color = colorFor(stderr);
        epoch = MonoTime.currTime();
        atomicStore(stopped, false);
        draw();
        worker = new Thread(&loop);
        worker.start();
    }

    /// Retitle a running spinner; a caller on any thread may do this.
    void setLabel(const string label)
    {
        synchronized (labelLock)
            this.label = label;
    }

    /// End the animation and erase its line.
    void stop()
    {
        if (worker is null)
            return;
        atomicStore(stopped, true);
        worker.join();
        worker = null;
        stderr.write(lineClear);
    }

    private void loop()
    {
        while (!atomicLoad(stopped))
        {
            draw();
            Thread.sleep(msecs(1000 / spinnerRefreshHz));
        }
    }

    private void draw()
    {
        const seconds = (MonoTime.currTime() - epoch).total!"msecs" / 1000.0;
        string text;
        synchronized (labelLock)
            text = spinnerText(seconds, label, color);
        stderr.write(lineClear ~ text);
    }
}

version (unittest)
{
    @("the phase verbs walk a request's clock")
    unittest
    {
        assert(spinnerText(0, "Thinking", false).indexOf("Thinking") >= 0);
        assert(spinnerText(2.9, "Thinking", false).indexOf("Thinking") >= 0);
        assert(spinnerText(3, "Thinking", false).indexOf("Reasoning") >= 0);
        assert(spinnerText(8, "Thinking", false).indexOf("Composing") >= 0);
        assert(spinnerText(15, "Thinking", false).indexOf("Elaborating") >= 0);
        assert(spinnerText(25, "Thinking", false).indexOf("Refining") >= 0);
        assert(spinnerText(40, "Thinking", false).indexOf("Polishing") >= 0);
    }

    @("the glyph cycles at the speed factor")
    unittest
    {
        // One frame every 80ms / 1.5 = 53ms: 0.5s lands on the tenth frame.
        assert(spinnerText(0, "Thinking", false).startsWith("⠋"));
        assert(spinnerText(0.5, "Thinking", false).startsWith("⠏"));
        assert(spinnerText(0.11, "Thinking", false).startsWith("⠹"));
    }

    @("a parenthesized tail survives every phase")
    unittest
    {
        const line = spinnerText(8, "Thinking (turn 2/5)", false);
        assert(line.indexOf("Composing (turn 2/5) >= 0"));
        assert(!line.indexOf("Thinking") >= 0);
        assert(labelSuffix("Thinking") == "");
    }

    @("the clock counts seconds, then minutes, then hours")
    unittest
    {
        assert(spinnerText(0, "X", false).endsWith("0s"));
        assert(spinnerText(4.6, "X", false).endsWith("4s"));
        assert(spinnerText(90, "X", false).endsWith("1m 30s"));
        assert(spinnerText(3700, "X", false).endsWith("1h 1m 40s"));
    }
}
