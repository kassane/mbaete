/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.loops;

/++
Background loops: the registry of recurring prompts the REPL fires
between commands, the interval grammar `/loop` parses, and the table
`/loops` prints. The registry is touched only from the main thread, so
it carries no lock.
+/

import std.algorithm : canFind;
import std.array : join, replicate;
import std.ascii : isWhite;
import std.format : format;
import std.string : split, strip, toLower;

import core.time : MonoTime;

/// The cadence `/loop` falls back on when the input names none.
enum uint loopDefaultSeconds = 600;
/// The shortest interval `/loop` accepts.
enum uint loopMinSeconds = 5;
/// The longest interval `/loop` accepts.
enum uint loopMaxSeconds = 24 * 60 * 60;
/// How many loops may be registered at once.
enum uint maxActiveLoops = 4;
/// Consecutive failures before a registered loop warns.
enum uint warnFailures = 3;
/// Consecutive failures before a registered loop cancels itself.
enum uint cancelFailures = 6;
/// The window two Ctrl-C presses share to end a one-shot loop.
enum uint doubleTapWindowMs = 2000;
/// The floor the idle prompt's read deadline is rounded up to (ms).
enum long minFireDelayMs = 250;
/// The cadence under which a registration warns it will fire often.
enum uint loopFastIntervalSeconds = 60;
/// Seconds in an hour, for that warning's per-hour figure.
enum uint loopHourSeconds = 3600;
/// How much of a prompt the listings show.
enum size_t loopPreviewChars = 60;
/// How much of a failure reason a loop line carries.
enum size_t loopErrorChars = 120;
/// What a `/loop` body that is a command comes back with.
enum loopSlashBodyError = `error: /loop body must be a plain prompt, not a slash or "!" command. Run those manually.`;

/// Fold a run of ASCII digits, saturating where the count would not fit.
private long saturatingDigits(const(string) text)
{
    long value;
    foreach (const c; text)
    {
        if (value > (long.max - 9) / 10)
            return long.max;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// True when the text is at least one ASCII digit and nothing else.
private bool isDigits(const(string) text)
{
    if (!text.length)
        return false;
    foreach (const c; text)
        if (c < '0' || c > '9')
            return false;
    return true;
}

/++
The compact form: optional `Nh`, `Nm`, `Ns` in that order, at least one
group present. `lowestRank` receives the rank of the last group
(h=2, m=1, s=0), the family the order check works against. Digits that
never meet their unit leave the match incomplete, which is a failure.
+/
/// What one `NhNmNs` match found: the seconds, the last family rank,
/// and whether it matched at all.
private struct CompactMatch
{
    bool matched; /// the text was a complete compact duration
    long seconds; /// seconds it stood for
    uint lowest; /// rank of its last family (h=2, m=1, s=0)
}

private CompactMatch parseCompact(const(string) text)
{
    size_t i;
    bool anyGroup;

    /// The value and seen-flag one `NhNmNs` group leaves behind.
    struct Group
    {
        long value; /// seconds the group contributed
        bool seen; /// whether the group was present at all
    }

    Group group(const char unit)
    {
        const start = i;
        while (i < text.length && text[i] >= '0' && text[i] <= '9')
            i++;
        if (i == start)
            return Group(0, false); // the group is simply absent
        if (i < text.length && text[i] == unit)
        {
            i++;
            anyGroup = true;
            return Group(saturatingDigits(text[start .. i - 1]), true);
        }
        i = start; // leave the digits to a later group
        return Group(0, false);
    }

    const hours = group('h');
    const minutes = group('m');
    const secs = group('s');
    if (i != text.length)
        return CompactMatch(false, 0, 0);
    if (!anyGroup)
        return CompactMatch(false, 0, 0);
    return CompactMatch(true, hours.value * 3600 + minutes.value * 60 + secs.value,
        secs.seen ? 0 : minutes.seen ? 1 : 2);
}

/// The seconds a duration word stands for; `uint.max` when it is none.
private uint unitSeconds(const(string) token)
{
    switch (token)
    {
    case "s", "sec", "secs", "second", "seconds":
        return 1;
    case "m", "min", "mins", "minute", "minutes":
        return 60;
    case "h", "hr", "hrs", "hour", "hours":
        return 3600;
    default:
        return uint.max;
    }
}

/// The family rank a duration word belongs to (s=0, m=1, h=2).
private uint unitRank(const(string) token)
{
    const secs = unitSeconds(token);
    return secs == 3600 ? 2 : secs == 60 ? 1 : 0;
}

/// Whether a token names a clock unit the `half` phrase accepts.
private bool isHourOrMinute(const(string) token)
{
    const secs = unitSeconds(token);
    return secs == 3600 || secs == 60;
}

/++
Consume a leading interval prefix from `tokens`, already lowercased.
True with `seconds` and `consumed` on a valid prefix; false with `error`
empty when the input never looked like an interval; false with `error`
set when it committed to one but is malformed.
+/
/// What one interval prefix left behind: the seconds it stood for and
/// how many tokens it ate.
private struct IntervalMatch
{
    long seconds; /// seconds between iterations
    size_t consumed; /// tokens the prefix took
}

private bool consumeInterval(const(string)[] tokens, out IntervalMatch match,
    out string error)
{
    size_t i;
    bool hasEvery;
    if (tokens.length && tokens[i] == "every")
    {
        hasEvery = true;
        i = 1;
        if (i >= tokens.length)
        {
            error = "/loop: 'every' must be followed by a duration";
            return false;
        }
    }

    if (i < tokens.length && tokens[i] == "half")
    {
        size_t j = i + 1;
        if (j < tokens.length && (tokens[j] == "a" || tokens[j] == "an"))
            j++;
        if (j >= tokens.length || !isHourOrMinute(tokens[j]))
        {
            if (hasEvery)
            {
                error = "/loop: 'half' must be followed by 'hour' or 'minute'";
                return false;
            }
            return false;
        }
        match = IntervalMatch((unitSeconds(tokens[j]) == 3600 ? 3600L : 60L) / 2,
            j + 1);
        return true;
    }

    if (hasEvery && i < tokens.length && unitSeconds(tokens[i]) != uint.max)
    {
        match = IntervalMatch(unitSeconds(tokens[i]), i + 1);
        return true;
    }

    long total;
    long lastRank = -1; // no family seen yet
    size_t components;
    bool expecting;
    while (i < tokens.length)
    {
        if (components > 0 && tokens[i] == "and")
        {
            if (i + 1 >= tokens.length)
            {
                error = "/loop: trailing 'and' with no further duration";
                return false;
            }
            i++;
            expecting = true;
        }
        const tok = tokens[i];
        const found = parseCompact(tok);
        if (found.matched)
        {
            if (lastRank >= 0 && found.lowest >= lastRank)
            {
                error = format("/loop: duration component %s repeats or reorders units", tok);
                return false;
            }
            total += found.seconds;
            lastRank = found.lowest;
            i++;
            components++;
            expecting = false;
            continue;
        }

        long count;
        if (tok == "a" || tok == "an")
            count = 1;
        else if (isDigits(tok))
            count = saturatingDigits(tok);
        else
        {
            if (expecting)
            {
                error = format("/loop: expected a duration after 'and', got '%s'", tok);
                return false;
            }
            break;
        }

        if (i + 1 >= tokens.length || unitSeconds(tokens[i + 1]) == uint.max)
        {
            if (expecting)
            {
                error = "/loop: expected a duration after 'and'";
                return false;
            }
            break;
        }
        const rank = unitRank(tokens[i + 1]);
        if (lastRank >= 0 && rank >= lastRank)
        {
            error = format("/loop: duration component %s %s repeats or reorders units",
                tok, tokens[i + 1]);
            return false;
        }
        total += count * unitSeconds(tokens[i + 1]);
        lastRank = rank;
        i += 2;
        components++;
        expecting = false;
    }

    if (!components)
        return false; // never looked like an interval
    match = IntervalMatch(total, i);
    return true;
}

/// The substring after the first `consumed` tokens, whitespace runs
/// inside the prompt portion kept as they were typed.
private string sliceRemainder(const string stripped, const string[] tokens,
    const size_t consumed)
{
    size_t pos;
    foreach (idx, token; tokens)
    {
        while (pos < stripped.length && isWhite(stripped[pos]))
            pos++;
        if (idx == consumed)
            return stripped[pos .. $];
        pos += token.length;
    }
    return null;
}

/// One `/loop` argument set: the cadence and the prompt to run.
struct LoopPlan
{
    uint seconds; /// seconds between iterations
    string prompt; /// the prompt, its inner whitespace preserved
}

/++
Parse `/loop`'s argument into a plan. Input that never looked like an
interval flows through as a prompt on the default cadence; input that
began as an interval but is malformed comes back in `error`.
+/
bool parseLoopArgs(const string cmdArg, out LoopPlan plan, out string error)
{
    const stripped = cmdArg.strip;
    if (!stripped.length)
    {
        error = "/loop requires a prompt";
        return false;
    }

    const tokens = stripped.split();
    string[] lowered;
    lowered.reserve(tokens.length);
    foreach (const token; tokens)
        lowered ~= token.toLower();

    IntervalMatch match;
    if (!consumeInterval(lowered, match, error))
    {
        if (error.length)
            return false;
        plan = LoopPlan(loopDefaultSeconds, stripped);
        return true;
    }

    const seconds = match.seconds;
    const intervalText = tokens[0 .. match.consumed].join(" ");
    if (match.consumed == tokens.length)
    {
        error = format("/loop got an interval (%s) but no prompt to run", intervalText);
        return false;
    }
    if (seconds < loopMinSeconds)
    {
        error = format("/loop interval %s is below the %ss floor",
            intervalText, loopMinSeconds);
        return false;
    }
    if (seconds > loopMaxSeconds)
    {
        error = format("/loop interval %s exceeds the %sh ceiling",
            intervalText, loopMaxSeconds / 3600);
        return false;
    }
    plan = LoopPlan(cast(uint) seconds, sliceRemainder(stripped, tokens, match.consumed));
    return true;
}

/++
Render seconds as the compact `1h2m3s` shape; a zero duration is `0s`,
so something always stands.
+/
string formatLoopDuration(const uint seconds)
{
    string[] parts;
    const hours = seconds / 3600;
    const rest = seconds % 3600;
    const minutes = rest / 60;
    const secs = rest % 60;
    if (hours)
        parts ~= format("%sh", hours);
    if (minutes)
        parts ~= format("%sm", minutes);
    if (secs || !parts.length)
        parts ~= format("%ss", secs);
    return parts.join;
}

/// Cut text to `limit` bytes with `...` in its place, never splitting
/// a rune on the way. A limit too short for the ellipsis cuts plain.
string clipTo(const string text, const size_t limit)
{
    if (text.length <= limit)
        return text;
    const withDots = limit > 3;
    size_t cut = withDots ? limit - 3 : limit;
    while (cut > 0 && (text[cut] & 0xC0) == 0x80)
        cut--;
    return text[0 .. cut] ~ (withDots ? "..." : "");
}

/// The prompt as the listings show it: whole when it fits, clipped short.
string loopPromptPreview(const string prompt)
{
    return clipTo(prompt, loopPreviewChars);
}

/// A failure reason as one line, clipped to the loop error width.
string loopErrorText(const string reason)
{
    return clipTo(reason.split.join(" "), loopErrorChars);
}

/// The tag every loop line starts with.
string loopTag(const size_t id)
{
    return format("[loop %s]", id);
}

/// One registered background loop.
struct LoopRegistration
{
    size_t id; /// 1-based, never reused
    uint intervalSeconds; /// seconds between iterations
    string prompt; /// the prompt as it was given
    MonoTime lastFire; /// when the last iteration ended (or registration)
    uint consecutiveFailures; /// iterations in a row that failed
    string lastError; /// the reason the last failure gave

    /// Milliseconds until this loop fires again; zero when it is due.
    long msUntilDue(const MonoTime now) const
    {
        const left = cast(long) intervalSeconds * 1000 - (now - lastFire).total!"msecs";
        return left > 0 ? left : 0;
    }
}

/++
The loops registered for this session, in registration order. Fires
happen between commands on the main thread, so it needs no lock.
+/
struct LoopRegistry
{
    private LoopRegistration[] items;
    private size_t nextId = 1;

    /// How many loops are registered.
    @property size_t length() const
    {
        return items.length;
    }

    /// Whether the table has reached its cap.
    bool isFull() const
    {
        return items.length >= maxActiveLoops;
    }

    /// Register a loop; false when the table is full.
    bool register(const uint seconds, const string prompt,
        out LoopRegistration reg)
    {
        if (isFull())
            return false;
        LoopRegistration made;
        made.id = nextId++;
        made.intervalSeconds = seconds;
        made.prompt = prompt;
        made.lastFire = MonoTime.currTime;
        items ~= made;
        reg = made;
        return true;
    }

    /// The registered loops whose interval has elapsed, in id order.
    LoopRegistration[] due() const
    {
        const now = MonoTime.currTime;
        LoopRegistration[] ready;
        foreach (const reg; items)
            if (reg.msUntilDue(now) == 0)
                ready ~= reg;
        return ready;
    }

    /// Whether a loop with this id is still registered.
    bool exists(const size_t id) const
    {
        foreach (const reg; items)
            if (reg.id == id)
                return true;
        return false;
    }

    /// Stamp the time an iteration ended; false when the loop is gone.
    bool markFired(const size_t id)
    {
        foreach (ref reg; items)
            if (reg.id == id)
            {
                reg.lastFire = MonoTime.currTime;
                return true;
            }
        return false;
    }

    /++
    Apply the failure policy: warn on the third consecutive failure,
    cancel on the sixth. `warning` carries the line to show, if any;
    the return says whether the loop was removed.
    +/
    bool applyFailure(const size_t id, const string reason, out string warning)
    {
        foreach (idx, ref reg; items)
            if (reg.id == id)
            {
                reg.consecutiveFailures++;
                reg.lastError = reason;
                if (reg.consecutiveFailures == warnFailures)
                    warning = format("%s %s consecutive failures, will auto-cancel at %s",
                        loopTag(id), warnFailures, cancelFailures);
                if (reg.consecutiveFailures >= cancelFailures)
                {
                    warning = format(
                        "%s auto-cancelled after %s consecutive failures (last error: %s)",
                        loopTag(id), cancelFailures,
                        reg.lastError.length ? reg.lastError : "unknown");
                    items = items[0 .. idx] ~ items[idx + 1 .. $];
                    return true;
                }
                return false;
            }
        return false;
    }

    /// A successful iteration clears the failure streak.
    void applySuccess(const size_t id)
    {
        foreach (ref reg; items)
            if (reg.id == id)
            {
                reg.consecutiveFailures = 0;
                reg.lastError = null;
                return;
            }
    }

    /// Cancel one loop by id; false when there is none.
    bool remove(const size_t id)
    {
        foreach (idx, reg; items)
            if (reg.id == id)
            {
                items = items[0 .. idx] ~ items[idx + 1 .. $];
                return true;
            }
        return false;
    }

    /// Cancel every loop; returns how many went.
    size_t clear()
    {
        const gone = items.length;
        items = null;
        return gone;
    }

    /++
    How long the idle prompt's read may block before a loop is due, in
    milliseconds: -1 with no loops, floored at the poll minimum so a
    due loop still waits one beat. Intervals cap at a day, so the
    delay always fits the poll's int timeout.
    +/
    int nextFireDelayMs() const
    {
        if (!items.length)
            return -1;
        const now = MonoTime.currTime;
        long best = long.max;
        foreach (const reg; items)
        {
            const left = reg.msUntilDue(now);
            if (left < best)
                best = left;
        }
        return cast(int)(best < minFireDelayMs ? minFireDelayMs : best);
    }

    /// The `/loops` listing: one line per loop, or the empty note.
    string tableText() const
    {
        if (!items.length)
            return "no active loops";
        const now = MonoTime.currTime;
        string[] lines = ["active loops:"];
        foreach (const reg; items)
        {
            auto line = format("  %s: every %s, next >= %s, prompt='%s'",
                reg.id, formatLoopDuration(reg.intervalSeconds),
                formatLoopDuration(cast(uint)(reg.msUntilDue(now) / 1000)),
                loopPromptPreview(reg.prompt));
            if (reg.consecutiveFailures)
                line ~= format("  (failures: %s)", reg.consecutiveFailures);
            lines ~= line;
        }
        return lines.join("\n");
    }
}

@("loop interval grammar")
unittest
{
    LoopPlan plan;
    string error;

    assert(parseLoopArgs("5m do things", plan, error));
    assert(plan.seconds == 300 && plan.prompt == "do things");
    assert(parseLoopArgs("1h30m do things", plan, error));
    assert(plan.seconds == 5400 && plan.prompt == "do things");
    assert(parseLoopArgs("every hour do things", plan, error));
    assert(plan.seconds == 3600 && plan.prompt == "do things");
    assert(parseLoopArgs("half an hour do things", plan, error));
    assert(plan.seconds == 1800 && plan.prompt == "do things");
    assert(parseLoopArgs("a minute do things", plan, error));
    assert(plan.seconds == 60 && plan.prompt == "do things");
    assert(parseLoopArgs("5 minutes and 30 seconds do things", plan, error));
    assert(plan.seconds == 330 && plan.prompt == "do things");
    assert(parseLoopArgs("every  10m   spaced   prompt", plan, error));
    assert(plan.seconds == 600 && plan.prompt == "spaced   prompt");

    // Never looked like an interval: the whole input is the prompt.
    assert(parseLoopArgs("check the 5m queue please", plan, error));
    assert(plan.seconds == loopDefaultSeconds);
    assert(plan.prompt == "check the 5m queue please");

    // Committed to an interval, then malformed.
    assert(!parseLoopArgs("", plan, error) && error == "/loop requires a prompt");
    assert(!parseLoopArgs("every", plan, error)
        && error == "/loop: 'every' must be followed by a duration");
    assert(!parseLoopArgs("5 minutes and", plan, error)
        && error == "/loop: trailing 'and' with no further duration");
    assert(!parseLoopArgs("30 seconds 5 minutes prompt", plan, error)
        && error.canFind("reorders units"));
    assert(!parseLoopArgs("5m", plan, error)
        && error.canFind("no prompt to run"));
    assert(!parseLoopArgs("2s prompt", plan, error) && error.canFind("floor"));
    assert(!parseLoopArgs("25h prompt", plan, error) && error.canFind("ceiling"));
}

@("loop duration formatting")
unittest
{
    assert(formatLoopDuration(0) == "0s");
    assert(formatLoopDuration(5) == "5s");
    assert(formatLoopDuration(65) == "1m5s");
    assert(formatLoopDuration(5400) == "1h30m");
    assert(formatLoopDuration(86_400) == "24h");
    assert(loopPromptPreview("short") == "short");
    const longPrompt = "x".replicate(loopPreviewChars + 10);
    assert(loopPromptPreview(longPrompt).length == loopPreviewChars);
}

@("clipTo cuts on a rune boundary")
unittest
{
    assert(clipTo("short", 10) == "short");
    assert(clipTo("abcdef", 5) == "ab...");
    assert(clipTo("abcdef", 2) == "ab"); // no room for the ellipsis
    assert(clipTo("abcdef", 0) == ""); // and none for anything else
    assert(clipTo("abéc", 3) == "ab"); // the continuation byte stays whole
}

@("loop registry policy")
unittest
{
    LoopRegistry registry;
    LoopRegistration made;
    assert(registry.length == 0 && registry.nextFireDelayMs() == -1);
    assert(registry.tableText() == "no active loops");

    foreach (i; 0 .. maxActiveLoops)
    {
        assert(registry.register(60, format("p%s", i), made));
        assert(made.id == i + 1);
    }
    assert(registry.isFull());
    assert(!registry.register(60, "full", made));
    assert(registry.length == maxActiveLoops);
    assert(registry.exists(2) && !registry.exists(99));

    const delay = registry.nextFireDelayMs();
    assert(delay >= minFireDelayMs && delay <= 60 * 1000);

    string warning;
    foreach (i; 0 .. warnFailures - 1)
        assert(!registry.applyFailure(1, "boom", warning));
    assert(!registry.applyFailure(1, "boom", warning)); // the third
    assert(warning == format(
            "[loop 1] %s consecutive failures, will auto-cancel at %s",
            warnFailures, cancelFailures));
    warning = null;
    foreach (i; warnFailures .. cancelFailures - 1)
        assert(!registry.applyFailure(1, "boom", warning)); // fourth, fifth
    assert(registry.applyFailure(1, "boom", warning)); // the sixth cancels
    assert(warning == format(
            "[loop 1] auto-cancelled after %s consecutive failures (last error: boom)",
            cancelFailures));
    assert(!registry.exists(1) && registry.length == maxActiveLoops - 1);

    assert(registry.markFired(2));
    assert(!registry.markFired(1));
    registry.applySuccess(2);
    assert(registry.remove(2));
    assert(!registry.remove(2));
    assert(registry.clear() == maxActiveLoops - 2);
    assert(registry.length == 0 && registry.nextFireDelayMs() == -1);
}
