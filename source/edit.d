/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.edit;

import std.algorithm : sort, swap;
import std.array : appender, join, replace;
import std.format : format;
import std.string : indexOf, lastIndexOf, strip;
import std.utf : decode;

/++
Replacement engine behind the edit tool. Matching runs in three passes —
exact, per-line trimmed, then Unicode-normalized — and line numbers follow
splitlines rules so they agree with read_file and grep. All spans are byte
offsets into UTF-8 content.
+/

/// Byte span [start, end) of one match.
struct Span
{
    /// Inclusive start byte offset.
    size_t start;
    /// Exclusive end byte offset.
    size_t end;
}

/// One edit refusal; the tool layer renders it as an error result.
class EditError : Exception
{
    /// Wraps the refusal message shown to the model.
    this(string msg)
    {
        super(msg);
    }
}

private enum maxCandidateLines = 5;
private enum closestRatioThreshold = 0.55;
private enum closestDisplayCap = 200;
private enum closestMaxFileLines = 5000;
private enum snippetDisplayCap = 80;
private enum maxDpCells = 4_000_000;

/// Every character Python's splitlines breaks on, so line boundaries agree
/// with read_file and grep.
private bool isBreakChar(dchar c)
{
    return c == '\n' || c == '\r' || c == '\x0b' || c == '\x0c'
        || c == '\x1c' || c == '\x1d' || c == '\x1e'
        || c == '\u0085' || c == '\u2028' || c == '\u2029';
}

/// Decode the code point at i and advance i past it. An invalid byte
/// advances one byte and yields the replacement char.
private dchar decodeAt(scope const(char)[] s, ref size_t i)
{
    try
        return decode(s, i);
    catch (Exception)
    {
        ++i;
        return '�';
    }
}

/// Split like Python's str.splitlines: CRLF counts as one break and a final
/// break does not produce a trailing empty line.
string[] splitTextLines(scope const(char)[] text)
{
    auto app = appender!(string[]);
    size_t start = 0;
    size_t i = 0;
    while (i < text.length)
    {
        auto save = i;
        auto c = decodeAt(text, i);
        if (!isBreakChar(c))
            continue;
        app.put(text[start .. save].idup);
        if (c == '\r' && i < text.length && text[i] == '\n')
            ++i;
        start = i;
    }
    if (start < text.length)
        app.put(text[start .. $].idup);
    return app.data;
}

/// Split on '\n' only, like Python's str.split("\n"): a trailing newline
/// yields a final empty string.
string[] splitByNewline(scope const(char)[] text)
{
    auto app = appender!(string[]);
    size_t start = 0;
    while (true)
    {
        const rel = text[start .. $].indexOf('\n');
        if (rel < 0)
            break;
        auto idx = start + cast(size_t) rel;
        app.put(text[start .. idx].idup);
        start = idx + 1;
    }
    app.put(text[start .. $].idup);
    return app.data;
}

/// 1-based line number for a byte offset, splitlines numbering.
size_t lineAtOffset(scope const(char)[] content, size_t offset)
{
    size_t i = 0;
    size_t lines = 1;
    while (i < offset && i < content.length)
    {
        auto c = decodeAt(content, i);
        if (isBreakChar(c))
            ++lines;
    }
    return lines;
}

/// (first, last) 1-based line numbers covered by a byte span.
private size_t[2] spanLines(scope const(char)[] content, size_t start, size_t end)
{
    return [
        lineAtOffset(content, start),
        lineAtOffset(content, end > start ? end - 1 : start)
    ];
}

/// All non-overlapping exact matches of oldString, advancing a full
/// needle length past each hit.
private Span[] exactMatchSpans(scope const(char)[] content, scope const(char)[] oldString)
{
    auto app = appender!(Span[]);
    if (!oldString.length)
        return app.data;
    size_t pos = 0;
    while (pos <= content.length)
    {
        const rel = content[pos .. $].indexOf(oldString);
        if (rel < 0)
            break;
        auto idx = pos + cast(size_t) rel;
        app.put(Span(idx, idx + oldString.length));
        pos = idx + oldString.length;
    }
    return app.data;
}

/// Fold smart quotes, dashes, ellipsis and NBSP to their ASCII equivalents.
string normalizeUnicode(scope const(char)[] s)
{
    string r = s.idup;
    foreach (q; ["‘", "’", "‚", "‛"])
        r = replace(r, q, "'");
    foreach (q; ["“", "”", "„", "‟"])
        r = replace(r, q, "\"");
    foreach (q; ["‐", "‑", "‒", "–", "—", "―"])
        r = replace(r, q, "-");
    r = replace(r, "…", "...");
    r = replace(r, " ", " ");
    return r;
}

/// Starting byte spans of every line-trimmed (optionally Unicode-normalized)
/// match of oldString, mirroring Python's fuzzy pass.
private Span[] fuzzyMatchSpans(scope const(char)[] content, scope const(char)[] oldString, bool normalize)
{
    auto contentLines = splitByNewline(content);
    auto oldLines = splitByNewline(oldString);
    if (oldString.length && oldString[$ - 1] == '\n')
        oldLines = oldLines[0 .. $ - 1];
    string[] preppedOld;
    foreach (l; oldLines)
    {
        auto stripped = l.strip;
        preppedOld ~= normalize ? normalizeUnicode(stripped) : stripped.idup;
    }
    if (!preppedOld.length || contentLines.length < preppedOld.length)
        return null;

    auto app = appender!(Span[]);
    foreach (i; 0 .. contentLines.length - preppedOld.length + 1)
    {
        bool all = true;
        foreach (j; 0 .. preppedOld.length)
        {
            auto stripped = contentLines[i + j].strip;
            const p = normalize ? normalizeUnicode(stripped) : stripped.idup;
            if (p != preppedOld[j])
            {
                all = false;
                break;
            }
        }
        if (!all)
            continue;
        size_t start = 0;
        foreach (k; 0 .. i)
            start += contentLines[k].length + 1;
        size_t end = start;
        foreach (k; 0 .. preppedOld.length)
            end += contentLines[i + k].length + 1;
        if (oldString.length && oldString[$ - 1] != '\n' && end > 0 && end <= content.length + 1)
            end -= 1;
        if (end > content.length)
            end = content.length;
        app.put(Span(start, end));
    }
    return app.data;
}

/// Consume the '\n' after a match when old lacks a trailing newline and the
/// replacement adds one, so adding line endings does not leave a blank line.
private size_t absorbTrailingNewline(scope const(char)[] content, size_t end,
    scope const(char)[] oldString, scope const(char)[] newString)
{
    if (oldString.length && oldString[$ - 1] != '\n'
        && newString.length && newString[$ - 1] == '\n'
        && end < content.length && content[end] == '\n')
        return end + 1;
    return end;
}

/// Replace sorted non-overlapping spans left to right.
private string applySpans(scope const(char)[] content, scope const(Span)[] spans,
    scope const(char)[] newString, scope const(char)[] oldString)
{
    auto app = appender!string;
    size_t i = 0;
    foreach (sp; spans)
    {
        app.put(content[i .. sp.start]);
        app.put(newString);
        i = absorbTrailingNewline(content, sp.end, oldString, newString);
    }
    app.put(content[i .. $]);
    return app.data;
}

/// Every exact match replace_all rewrites; scanning resumes past any
/// newline the previous span absorbed.
private Span[] replaceAllExactSpans(scope const(char)[] content,
    scope const(char)[] oldString, scope const(char)[] newString)
{
    auto app = appender!(Span[]);
    if (!oldString.length)
        return app.data;
    size_t i = 0;
    while (i <= content.length)
    {
        const rel = content[i .. $].indexOf(oldString);
        if (rel < 0)
            break;
        auto idx = i + cast(size_t) rel;
        auto end = idx + oldString.length;
        app.put(Span(idx, end));
        i = absorbTrailingNewline(content, end, oldString, newString);
    }
    return app.data;
}

/// Drop spans nested inside an already-kept span: one logical match can
/// nest across passes, distinct matches never do.
private Span[] nonOverlapping(scope const(Span)[] spans)
{
    Span[] kept;
    size_t lastEnd = size_t.max;
    foreach (sp; spans)
    {
        if (kept.length == 0 || sp.start >= lastEnd)
        {
            kept ~= sp;
            lastEnd = sp.end;
        }
    }
    return kept;
}

/// Apply fuzzy matches right to left: re-scanning after each replacement
/// would loop forever when new_string itself fuzzy-matches old_string.
private string replaceAllFuzzy(string result, scope const(Span)[] spans,
    scope const(char)[] newString, scope const(char)[] oldString)
{
    foreach_reverse (sp; spans)
    {
        auto end = absorbTrailingNewline(result, sp.end, oldString, newString);
        result = (result[0 .. sp.start] ~ newString ~ result[end .. $]).idup;
    }
    return result;
}

// ---------------------------------------------------------------------------
// Line-number filtering and error rendering
// ---------------------------------------------------------------------------

/// 1-based line where a span stops at a display cutoff, or -1.
/// A final line segment exactly as long as the visible prefix was almost
/// certainly copied from truncated read_file/grep output; replacing it would
/// silently keep the unseen rest of the line.
private long clippedLineAt(scope const(char)[] content, scope const(Span) span, size_t cap)
{
    const lineStart = charBack(content, span.end, cap);
    if (lineStart < 0 || lineStart < cast(long) span.start)
        return -1;
    auto startIdx = cast(size_t) lineStart;
    if (span.end >= content.length || isBreakAt(content, span.end))
        return -1;
    if (startIdx > 0 && !isBreakAt(content, startIdx - 1))
        return -1;
    if (hasBreakBetween(content, startIdx, span.end))
        return -1;
    return cast(long) lineAtOffset(content, startIdx);
}

/// Byte index of the start of the char n code points before end, or -1
/// when the text has fewer than n code points to move back over.
private long charBack(scope const(char)[] s, size_t end, size_t n)
{
    size_t i = end;
    size_t count = 0;
    while (i > 0 && count < n)
    {
        --i;
        while (i > 0 && (s[i] & 0xC0) == 0x80)
            --i;
        ++count;
    }
    if (count < n)
        return -1;
    return cast(long) i;
}

/// Is a line-break character at byte index idx? Walks back to the char
/// start so an index inside a multi-byte break still decodes correctly.
private bool isBreakAt(scope const(char)[] s, size_t idx)
{
    if (idx >= s.length)
        return false;
    size_t i = idx;
    while (i > 0 && (s[i] & 0xC0) == 0x80)
        --i;
    if ((s[i] & 0x80) == 0)
        return isBreakChar(s[i]);
    auto j = i;
    try
        return isBreakChar(decode(s, j));
    catch (Exception)
        return false;
}

private bool hasBreakBetween(scope const(char)[] s, size_t a, size_t b)
{
    size_t i = a;
    while (i < b && i < s.length)
        if (isBreakChar(decodeAt(s, i)))
            return true;
    return false;
}

private void filterByLine(scope const(Span)[] spans, scope const(char)[] content,
    size_t lineNumber, ref Span[] matching, ref size_t[] candidateLines)
{
    foreach (sp; spans)
    {
        auto lines = spanLines(content, sp.start, sp.end);
        candidateLines ~= lines[0];
        if (lines[0] <= lineNumber && lineNumber <= lines[1])
            matching ~= sp;
    }
}

/// The lone distinct span when a stale line_number missed every strict
/// match but old_string still resolves to one location.
private bool staleLineFallback(scope const(Span)[] spans, out Span result)
{
    Span[] kept;
    foreach (sp; spans)
    {
        bool nested = false;
        foreach (k; kept)
            if ((sp.start >= k.start && sp.end <= k.end)
                || (k.start >= sp.start && k.end <= sp.end))
            {
                nested = true;
                break;
            }
        if (!nested)
            kept ~= sp;
    }
    if (kept.length == 1)
    {
        result = kept[0];
        return true;
    }
    return false;
}

private string formatCandidateLines(scope const(size_t)[] lines)
{
    auto sorted = lines.dup;
    sorted.sort();
    size_t[] deduped;
    foreach (n; sorted)
        if (!deduped.length || deduped[$ - 1] != n)
            deduped ~= n;
    string[] unique;
    foreach (n; deduped)
        unique ~= format("%s", n);
    if (unique.length > maxCandidateLines)
        return join(unique[0 .. maxCandidateLines] ~ "...", ", ");
    return join(unique, ", ");
}

private string truncateDisplay(scope const(char)[] s, size_t cap = closestDisplayCap)
{
    if (s.length <= cap)
        return s.idup;
    auto n = cap;
    while (n > 0 && (s[n] & 0xC0) == 0x80)
        --n; // never cut a UTF-8 sequence in half
    return s[0 .. n].idup ~ "…";
}

/// repr-style quoting so snippets read like the file text a model copied.
private string pyRepr(scope const(char)[] s)
{
    const hasSq = s.indexOf('\'') >= 0;
    const hasDq = s.indexOf('"') >= 0;
    char q = hasSq && !hasDq ? '"' : '\'';
    string r;
    r ~= q;
    foreach (ch; s)
    {
        if (ch == '\\')
            r ~= "\\\\";
        else if (ch == q)
        {
            r ~= '\\';
            r ~= q;
        }
        else
            r ~= ch;
    }
    r ~= q;
    return r;
}

private string lineSnippetAt(scope const(char)[] content, size_t offset, size_t cap = snippetDisplayCap)
{
    const pre = content[0 .. offset].lastIndexOf('\n');
    auto start = pre < 0 ? 0 : cast(size_t) pre + 1;
    const post = content[offset .. $].indexOf('\n');
    auto end = post < 0 ? content.length : offset + cast(size_t) post;
    return truncateDisplay(content[start .. end], cap);
}

// ---------------------------------------------------------------------------
// Nearest-match hint for the "old_string not found" error
// ---------------------------------------------------------------------------

/// Upper-bound-pruned Levenshtein similarity for one candidate line/window,
/// or -1 when the prune rejects it (never a match). The metric is
/// levenshtein-based rather than block-based: same purpose (rank the closest
/// text for the hint), far cheaper than a full matching-blocks port.
private double similarityOf(T)(scope const(T)[] a, scope const(T)[] b, double threshold)
{
    if (!a.length || !b.length)
        return a.length == b.length ? 1.0 : -1.0;
    const small = a.length < b.length ? a.length : b.length;
    auto large = a.length < b.length ? b.length : a.length;
    size_t[T] counts;
    foreach (x; a)
        counts[x] += 1;
    size_t common;
    foreach (x; b)
        if (counts.get(x, 0) > 0)
        {
            counts[x] -= 1;
            ++common;
        }
    // dist >= max + min - 2*common, so similarity <= (2*common - min) / max.
    auto bound = (2.0 * cast(double) common - cast(double) small) / cast(double) large;
    if (bound < threshold)
        return -1.0;
    if (cast(size_t) a.length * b.length > maxDpCells)
        return bound;
    auto dist = levenshtein(a, b);
    return 1.0 - cast(double) dist / cast(double) large;
}

private size_t levenshtein(T)(scope const(T)[] a, scope const(T)[] b)
{
    auto prev = new size_t[b.length + 1];
    auto cur = new size_t[b.length + 1];
    foreach (j; 0 .. b.length + 1)
        prev[j] = j;
    foreach (i; 1 .. a.length + 1)
    {
        cur[0] = i;
        foreach (j; 1 .. b.length + 1)
        {
            const cost = a[i - 1] == b[j - 1] ? 0 : 1;
            const del = prev[j] + 1;
            const ins = cur[j - 1] + 1;
            const sub = prev[j - 1] + cost;
            const best = del < ins ? del : ins;
            cur[j] = best < sub ? best : sub;
        }
        swap(prev, cur);
    }
    return prev[b.length];
}

/// The line (single-line needle) or window (multi-line needle) in content
/// most similar to oldString. Single-line needles compare stripped lines
/// char by char; multi-line needles compare stripped lines as units.
private bool closestMatch(scope const(char)[] oldString, scope const(char)[] content,
    out size_t startLine, out string[] window, out double ratio)
{
    auto oldLines = splitByNewline(oldString);
    string[] strippedOld;
    bool anyNonBlank;
    foreach (l; oldLines)
    {
        auto s = l.strip;
        strippedOld ~= s.idup;
        if (s.length)
            anyNonBlank = true;
    }
    if (!anyNonBlank)
        return false;
    auto contentLines = splitByNewline(content);
    if (contentLines.length > closestMaxFileLines)
        return false;
    auto windowSize = oldLines.length;
    if (contentLines.length < windowSize)
        return false;

    double best = -1;
    if (windowSize == 1)
    {
        foreach (i, line; contentLines)
        {
            auto stripped = line.strip;
            if (!stripped.length)
                continue;
            const sim = similarityOf(strippedOld[0], stripped, closestRatioThreshold);
            if (sim >= closestRatioThreshold && sim > best)
            {
                best = sim;
                startLine = i + 1;
                window = [line.idup];
            }
        }
    }
    else
    {
        string[] strippedContent;
        foreach (l; contentLines)
            strippedContent ~= l.strip.idup;
        foreach (i; 0 .. contentLines.length - windowSize + 1)
        {
            const sim = similarityOf(strippedOld, strippedContent[i .. i + windowSize],
                closestRatioThreshold);
            if (sim >= closestRatioThreshold && sim > best)
            {
                best = sim;
                startLine = i + 1;
                window = contentLines[i .. i + windowSize].dup;
            }
        }
    }
    if (best < closestRatioThreshold)
        return false;
    ratio = best;
    return true;
}

private string formatClosestMatchBlock(scope const(char)[] oldString, scope const(char)[] content)
{
    size_t startLine;
    string[] window;
    auto ratio = 0.0;
    if (!closestMatch(oldString, content, startLine, window, ratio))
        return "";
    auto oldLines = splitByNewline(oldString);
    if (oldLines.length == 1 && window.length == 1)
        return format(
            "\nclosest line in file (line %s, similarity %.2f):\n  your old_string: %s\n  actual in file:  %s",
            startLine, ratio, pyRepr(truncateDisplay(oldString)),
            pyRepr(truncateDisplay(window[0])));
    auto endLine = startLine + window.length - 1;
    string[] body;
    body ~= format("closest window in file (lines %s-%s, similarity %.2f):",
        startLine, endLine, ratio);
    body ~= "  your old_string:";
    foreach (l; oldLines)
        body ~= "    " ~ truncateDisplay(l);
    body ~= "  actual in file:";
    foreach (l; window)
        body ~= "    " ~ truncateDisplay(l);
    return "\n" ~ join(body, "\n");
}

// ---------------------------------------------------------------------------
// Pass selection
// ---------------------------------------------------------------------------

private struct Selection
{
    string passName;
    Span[] spans;
}

/// Pick the pass and the spans the edit replaces. Errors carry the
/// model-facing nudges: stale line fallback, candidate lines, near-match hint.
private Selection selectSpans(scope const(char)[] content, scope const(char)[] oldString,
    scope const(char)[] newString, bool replaceAll, bool hasLine, size_t lineNumber)
{
    bool anyCandidatesFound;
    size_t[] allCandidateLines;
    Span[] fallbackSpans;

    foreach (passIdx; 0 .. 3)
    {
        immutable passName = passIdx == 0 ? "exact" : passIdx == 1 ? "fuzzy" : "unicode";
        Span[] spans;
        if (passIdx == 0)
            spans = exactMatchSpans(content, oldString);
        else
            spans = fuzzyMatchSpans(content, oldString, passIdx == 2);
        if (!spans.length)
            continue;

        anyCandidatesFound = true;

        if (replaceAll)
        {
            if (passIdx == 0)
                return Selection(passName, replaceAllExactSpans(content, oldString, newString));
            return Selection(passName, nonOverlapping(spans));
        }

        if (hasLine)
        {
            Span[] matching;
            filterByLine(spans, content, lineNumber, matching, allCandidateLines);
            if (matching.length == 1)
                return Selection(passName, matching);
            if (matching.length > 1)
                throw new EditError(format(
                        "multiple matches on line %s; add more context to old_string",
                        lineNumber));
            fallbackSpans ~= spans;
            continue;
        }

        if (spans.length == 1)
            return Selection(passName, spans);

        string[] entries;
        foreach (sp; spans)
        {
            auto lineNo = lineAtOffset(content, sp.start);
            allCandidateLines ~= lineNo;
            if (entries.length < maxCandidateLines)
                entries ~= format("  line %s: %s", lineNo, pyRepr(lineSnippetAt(content, sp.start)));
        }
        auto extra = spans.length - entries.length;
        auto snippetBlock = "\nmatches at:\n" ~ join(entries, "\n");
        if (extra > 0)
            snippetBlock ~= format("\n  ... and %s more", extra);
        throw new EditError(format(
                "multiple matches (%s found); add line_number from read_file to "
                    ~ "target one match, or set replace_all=true.%s",
                spans.length, snippetBlock));
    }

    Span staleTarget;
    if (staleLineFallback(fallbackSpans, staleTarget))
        return Selection("stale_line", [staleTarget]);

    if (hasLine && anyCandidatesFound)
        throw new EditError(format(
                "no match at line %s; matches found at lines %s. Pass one of those "
                    ~ "line numbers, or reread the section.",
                lineNumber, formatCandidateLines(allCandidateLines)));

    enum base = "old_string not found. The file's whitespace, casing, or punctuation "
        ~ "may differ from what you sent.";
    auto closest = formatClosestMatchBlock(oldString, content);
    if (closest.length)
        throw new EditError(base ~ " A near-match is shown below. If it is the intended "
                ~ "target, retry with the actual text from the file. Otherwise reread "
                ~ "the relevant section." ~ closest);
    throw new EditError(
        base ~ " No close match was found in the file; reread it with "
            ~ "read_file to verify the exact text.");
}

/++
Replace oldString with newString in content and return the new text.
lineNumber is a 1-based read_file line (0 = none); displayLineCap is the
line length at which read_file/grep cut long lines (0 = none). Refusals are
thrown as EditError so the tool layer can prefix its own context.
+/
string replaceContent(scope const(char)[] content, scope const(char)[] oldString,
    scope const(char)[] newString, bool replaceAll = false,
    long lineNumber = 0, long displayLineCap = 0)
{
    if (oldString == newString)
        throw new EditError(
            "old_string and new_string are identical, so the edit would be a no-op");
    if (!oldString.length)
        throw new EditError("old_string must not be empty");
    if (lineNumber <= 0)
        lineNumber = 0;
    if (replaceAll)
        lineNumber = 0;

    auto sel = selectSpans(content, oldString, newString, replaceAll,
        lineNumber > 0, lineNumber > 0 ? cast(size_t) lineNumber : 0);

    if (displayLineCap > 0)
        foreach (sp; sel.spans)
        {
            auto line = clippedLineAt(content, sp, cast(size_t) displayLineCap);
            if (line > 0)
                throw new EditError(format(
                        "old_string ends exactly at the %s-character cutoff that read_file "
                        ~ "and grep apply to line %s, so the hidden rest of that line would "
                        ~ "remain after new_string. End old_string before the cutoff, or "
                        ~ "include the complete line, which read_file and grep cannot display.",
                        displayLineCap, line));
        }

    if (replaceAll && sel.passName != "exact")
        return replaceAllFuzzy(content.idup, sel.spans, newString, oldString);
    return applySpans(content, sel.spans, newString, oldString);
}

version (unittest)
{
    @("splitTextLines breaks like splitlines")
    unittest
    {
        assert(splitTextLines("a\r\nb") == ["a", "b"]);
        assert(splitTextLines("a\n") == ["a"]);
        assert(splitTextLines("") == string[].init || splitTextLines("").length == 0);
        assert(splitTextLines("\n") == [""]);
        assert(splitTextLines("a\rb\x0bc") == ["a", "b", "c"]);
    }

    @("exact pass replaces and absorbs a new trailing newline")
    unittest
    {
        assert(replaceContent("hello world", "world", "there") == "hello there");
        assert(replaceContent("a\nb", "a", "x\n") == "x\nb");
        assert(replaceContent("a\nb", "a", "x") == "x\nb");
    }

    @("fuzzy pass matches line-trimmed text")
    unittest
    {
        assert(replaceContent("alpha\n  old \n  line\nomega", "old\nline", "x")
                == "alpha\nx\nomega");
        // exact fails (tab vs spaces), line-trimmed match succeeds
        assert(replaceContent("a\n\ttabbed\nb\n", "    tabbed", "spaced", true)
                == "a\nspaced\nb\n");
    }

    @("unicode pass folds smart quotes and dashes")
    unittest
    {
        assert(replaceContent("say “hi” now", "say \"hi\" now", "wave") == "wave");
        assert(replaceContent("a — b", "a - b", "z") == "z");
        assert(normalizeUnicode("… ") == "... ");
    }

    @("multiple matches error lists candidate lines")
    unittest
    {
        try
        {
            replaceContent("x\nx\n", "x", "y");
            assert(false, "expected EditError");
        }
        catch (EditError e)
        {
            assert(e.msg.indexOf("multiple matches (2 found)") >= 0);
            assert(e.msg.indexOf("line 1: 'x'") >= 0);
            assert(e.msg.indexOf("line 2: 'x'") >= 0);
        }
    }

    @("line_number picks the match touching that line")
    unittest
    {
        assert(replaceContent("a\nb\na\n", "a", "z", false, 3) == "a\nb\nz\n");
        try
        {
            replaceContent("a\nb\na\n", "a", "z", false, 2);
            assert(false, "expected EditError");
        }
        catch (EditError e)
            assert(e.msg.indexOf("no match at line 2; matches found at lines 1, 3") >= 0);
    }

    @("stale line number falls back to the unique match")
    unittest
    {
        assert(replaceContent("keep\nchanged line\nkeep\n", "changed line", "done", false, 99)
                == "keep\ndone\nkeep\n");
    }

    @("not found carries the near-match hint")
    unittest
    {
        try
        {
            replaceContent("hello wrold\n", "hello world", "x");
            assert(false, "expected EditError");
        }
        catch (EditError e)
        {
            assert(e.msg.indexOf("old_string not found") >= 0);
            assert(e.msg.indexOf("closest line in file (line 1, similarity 0.82)") >= 0);
        }
    }

    @("refuses an edit copied from a truncated line")
    unittest
    {
        string longLine;
        foreach (i; 0 .. 2500)
            longLine ~= 'a';
        auto content = longLine ~ "\nrest\n";
        try
        {
            replaceContent(content, longLine[0 .. 2000], "cut", false, 0, 2000);
            assert(false, "expected EditError");
        }
        catch (EditError e)
            assert(e.msg.indexOf("2000-character cutoff") >= 0);
        // one character short of the cutoff is allowed
        assert(replaceContent(content, longLine[0 .. 1999], "cut", false, 0, 2000)
                == "cut" ~ longLine[1999 .. $] ~ "\nrest\n");
    }

    @("identical or empty old_string are refused")
    unittest
    {
        try
        {
            replaceContent("a", "a", "a");
            assert(false, "expected EditError");
        }
        catch (EditError e)
            assert(e.msg.indexOf("identical") >= 0);
        try
        {
            replaceContent("a", "", "b");
            assert(false, "expected EditError");
        }
        catch (EditError e)
            assert(e.msg.indexOf("must not be empty") >= 0);
    }

    @("replace_all covers every exact and fuzzy match")
    unittest
    {
        assert(replaceContent("a a a", "a", "b", true) == "b b b");
        assert(replaceContent("x\nx\n", "x", "y", true) == "y\ny\n");
    }
}
