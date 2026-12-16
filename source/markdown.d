/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.markdown;

import std.array : join, replicate;
import std.ascii : isWhite;
import std.regex : Regex, matchFirst, regex;
import std.string : indexOf;

import mbaete.codelex : highlightCode;
import mbaete.sanitize : stripControls;

/++
Source highlighting for the final answer: the reference runs model text
through a markdown lexer and an ANSI dark theme, so headings, fences,
quotes and markup carry color while the words stay plain. The rules,
their order and the style of every group are the reference's, the wrap
is its word breaker, and each run prints the way its renderer splits
the text -- one escape per token, plain runs bare -- so this module and
a piped oracle agree byte for byte at one width.
+/

/// Cells a tab stops at before the text reaches the lexer.
private enum tabWidth = 4;
/// Escape that closes a styled run.
private enum ansiReset = "\033[0m";

/// One rule of the reference's lexer: the pattern, what each group
/// carries (its SGR attributes, "" for plain, null for a group the
/// reference reads but never prints), the group it hands to its inline
/// state (0 for none), whether the pattern opens with `^` and so may
/// fire only where a line opens, and whether one group holds code the
/// reference lexes in the language the fence named. A rule with no
/// groups at all prints its whole match plain, which is what every
/// such rule in the reference does.
private struct Rule
{
    Regex!char pattern;
    string[] styles;
    int tail;
    bool line;
    bool fence;
}

/// The reference's root state: the block rules, inline state last.
private Rule[] rootRules;
/// The reference's inline state, which the root state includes.
private Rule[] inlineRules;

shared static this()
{
    rootRules = [
        // headings and their setext twins, then the lists and quotes
        // that open a line, then the two fenced blocks
        Rule(regex(`(^#[^#].+)(\n)`), ["1", ""], 0, true),
        Rule(regex(`(^#{2,6}[^#].+)(\n)`), ["1;95", ""], 0, true),
        Rule(regex(`^(.+)(\n)(=+)(\n)`), ["1", "", "1", ""], 0, true),
        Rule(regex(`^(.+)(\n)(-+)(\n)`), ["1;95", "", "1;95", ""], 0, true),
        Rule(regex(`^(\s*)([*-] )(\[[ xX]\])( .+\n)`), ["90", "94", "94", ""], 4, true),
        Rule(regex(`^(\s*)([*-])(\s)(.+\n)`), ["90", "94", "90", ""], 4, true),
        Rule(regex(`^(\s*)([0-9]+\.)( .+\n)`), ["90", "94", ""], 3, true),
        Rule(regex(`^(\s*>\s)(.+\n)`), ["94", ""], 0, true),
        Rule(regex("^(\\s*```\\n[\\w\\W]*?(?m)^\\s*```$\\n)"), ["33"], 0, true),
        // the language fence: the reference reads its groups itself,
        // skipping the wrapper around the space and the trailing note
        Rule(regex("^(\\s*```)([\\w\\-]+)(([^\\S\\n]+)(.*))?(\\n)([\\s\\S]*?)((?m)^\\s*```$\\n)"),
            ["33", "33", null, "90", "", "90", "33", "33"], 0, true, true),
    ];
    inlineRules = [
        Rule(regex(`^\\.`), [], 0, false),
        Rule(regex("^([^`]?)(`[^`\\n]+`)"), ["", "33"], 0, false),
        Rule(regex(`^([^\*]?)(\*\*\*[^* \n][^*\n]*\*\*\*)`), ["", ""], 0, false),
        Rule(regex(`^([^_]?)(___[^_ \n][^_\n]*___)`), ["", ""], 0, false),
        Rule(regex(`^([^\*]?)(\*\*[^* \n][^*\n]*\*\*)`), ["", ""], 0, false),
        Rule(regex(`^([^_]?)(__[^_ \n][^_\n]*__)`), ["", ""], 0, false),
        Rule(regex(`^([^\*]?)(\*[^* \n][^*\n]*\*)`), ["", ""], 0, false),
        Rule(regex(`^([^_]?)(_[^_ \n][^_\n]*_)`), ["", ""], 0, false),
        Rule(regex(`^([^~]?)(~~[^~ \n][^~\n]*~~)`), ["", "91"], 0, false),
        Rule(regex(`^[@#][\w/:-]+`), [], 0, false),
        Rule(regex(`^(!?\[)([^\]]+)(\])(\()([^)]+)(\))`), ["", "94", "", "", "96", ""], 0, false),
        Rule(regex(`^(\[)([^\]]+)(\])(\[)([^\]]*)(\])`), ["", "94", "", "", "", ""], 0, false),
        Rule(regex(`^(\s*\[)([^\]]*)(\]:\s*)(.+)`), ["", "", "", "96"], 0, true),
        Rule(regex(`^[^\\\s]+`), [], 0, false),
        Rule(regex(`^.`), [], 0, false),
    ];
}

/++
Model text as the reference prints it: lexed, styled per code point
and wrapped to `width`. Without color it comes back as it went in,
controls stripped and unwrapped, the way a piped answer is printed.
+/
string highlightMarkdown(const(string) text, const bool color, const size_t width)
{
    if (!color)
        return stripControls(text);
    // The folder steps by the width, so zero would never step.
    const wrapWidth = width ? width : 1;
    string source = prepare(text);
    string[] styles;
    bool[] begins;
    scan(styles, begins, source, true);
    return wrapAll(source, styles, begins, wrapWidth);
}

/// What the reference lexes: controls gone, a newline to close the
/// last line, tabs opened to their stop.
private string prepare(const(string) text)
{
    string clean = stripControls(text);
    if (clean.length == 0 || clean[$ - 1] != '\n')
        clean ~= "\n";
    return expandTabs(clean, tabWidth);
}

/// Tabs to the next stop, counted in code points the way the
/// reference expands them before lexing.
private string expandTabs(string text, const size_t stop)
{
    if (indexOf(text, '\t') < 0)
        return text;
    string opened;
    size_t at, column;
    while (at < text.length)
    {
        const next = runeEnd(text, at);
        if (text[at] == '\t')
        {
            const fill = stop - column % stop;
            opened ~= " ".replicate(fill);
            column += fill;
        }
        else
        {
            opened ~= text[at .. next];
            // A newline drops the column back to nothing, as the
            // reference's expansion does; it is stripped before this
            // runs, so only the line end can land here.
            column = text[at] == '\n' ? 0 : column + 1;
        }
        at = next;
    }
    return opened;
}

/++
Walk the reference's rules over `text` and record the style each code
point carries and whether it opens a token: two adjacent tokens of one
color still print as two escapes. `root` is false for a list tail,
which the reference re-lexes in its inline state against a fresh
string -- so the tail's first position opens a line there too.
+/
private void scan(ref string[] styles, ref bool[] begins, const(char)[] text, const bool root)
{
    size_t pos;
    while (pos < text.length)
    {
        // A pattern opening with ^ only fires where a line opens, and
        // the window cannot tell: the cursor says.
        const lineStart = pos == 0 || text[pos - 1] == '\n';
        const(char)[] window = text[pos .. $];
        if (!(root && take(styles, begins, window, rootRules, lineStart, pos))
                && !take(styles, begins, window, inlineRules, lineStart, pos))
        {
            // Only a newline misses every rule: `.` covers the rest.
            styles ~= "";
            begins ~= true;
            ++pos;
        }
    }
}

/// Try one state's rules at the window's head. On the first hit the
/// groups become runs, the cursor moves past the match, and true
/// comes back.
private bool take(ref string[] styles, ref bool[] begins, const(char)[] window,
    Rule[] rules, const bool lineStart, ref size_t pos)
{
    foreach (rule; rules)
    {
        if (rule.line && !lineStart)
            continue;
        auto m = matchFirst(window, rule.pattern);
        if (!m || m.pre.length)
            continue;
        if (!rule.styles.length)
        {
            // No groups: the whole match prints plain.
            bool first = true;
            foreach (_; 0 .. runeCount(m.hit))
            {
                styles ~= "";
                begins ~= first;
                first = false;
            }
        }
        else
        {
            foreach (i; 1 .. rule.styles.length + 1)
            {
                auto attrs = rule.styles[i - 1];
                if (attrs is null)
                    continue;
                auto group = m.captures[i];
                if (!group.length)
                    continue;
                // Group 7 is the code itself: a language the catalog
                // knows colors it token by token, any other keeps the
                // one run the fence gave it.
                if (rule.fence && i == 7
                        && highlightCode(group, m.captures[2], styles, begins))
                    continue;
                if (rule.tail == i)
                    scan(styles, begins, group, false);
                else
                {
                    bool first = true;
                    foreach (_; 0 .. runeCount(group))
                    {
                        styles ~= attrs;
                        begins ~= first;
                        first = false;
                    }
                }
            }
        }
        pos += m.hit.length;
        return true;
    }
    return false;
}

/++
The reference's word breaker: matches of `\s*\S+\s*`, each carrying
the whitespace on both sides. Returns the code point offsets the line
must be cut at so every piece fits `width`.
+/
private size_t[] divideLine(const(char)[] line, const size_t width)
{
    size_t[] cuts;
    ptrdiff_t used; // cells the line has taken so far
    size_t at, point; // byte and code point cursor
    while (at < line.length)
    {
        const start = at;
        size_t startPoint = point;
        while (at < line.length && isWhite(line[at]))
        {
            ++at;
            ++point;
        }
        if (at == line.length)
            break; // whitespace with no word behind it
        while (at < line.length && !isWhite(line[at]))
        {
            at = runeEnd(line, at);
            ++point;
        }
        const wordPoint = point;
        while (at < line.length && isWhite(line[at]))
        {
            ++at;
            ++point;
        }
        // The word with the space before it, then with the space after.
        const length = wordPoint - startPoint;
        const whole = point - startPoint;
        const remaining = cast(ptrdiff_t) width - used;
        if (remaining >= cast(ptrdiff_t) length)
            used += cast(ptrdiff_t) whole;
        else if (length > width)
        {
            // Nowhere does it fit: fold it, cut by cut.
            const pieces = chop(line[start .. at], width);
            foreach (i, piece; pieces)
            {
                if (startPoint)
                    cuts ~= startPoint;
                if (i + 1 == pieces.length)
                    used = cast(ptrdiff_t) runeCount(piece);
                else
                    startPoint += runeCount(piece);
            }
        }
        else if (used && startPoint)
        {
            cuts ~= startPoint;
            used = cast(ptrdiff_t) whole;
        }
    }
    return cuts;
}

/// The reference's folder: slices of `width` code points, the last
/// one as long as the remainder.
private const(char)[][] chop(const(char)[] text, const size_t width)
{
    const(char)[][] pieces;
    size_t at;
    while (at < text.length)
    {
        size_t next = at, taken;
        while (next < text.length && taken < width)
        {
            next = runeEnd(text, next);
            ++taken;
        }
        pieces ~= text[at .. next];
        at = next;
    }
    return pieces;
}

/// Every line of the source, wrapped and styled, joined the way the
/// reference writes them; the empty line a trailing newline leaves
/// behind is not one of them.
private string wrapAll(const(char)[] source, string[] styles, bool[] begins,
    const size_t width)
{
    string[] rows;
    size_t at, point;
    while (at < source.length)
    {
        const found = indexOf(source, '\n', at);
        const size_t nl = found < 0 ? source.length : cast(size_t) found;
        const length = runeCount(source[at .. nl]);
        rows ~= wrapLine(source[at .. nl], styles[point .. point + length],
            begins[point .. point + length], width);
        point += length;
        if (nl < source.length)
            ++point; // the newline itself carries a style nobody prints
        at = nl + 1;
    }
    return rows.join("\n");
}

/// One line cut to the window and written out.
private string[] wrapLine(const(char)[] text, string[] styles, bool[] begins,
    const size_t width)
{
    const total = styles.length;
    size_t[] bounds = [0];
    foreach (const cut; divideLine(text, width))
        if (cut > bounds[$ - 1] && cut < total)
            bounds ~= cut;
    bounds ~= total;
    string[] rows;
    for (size_t i; i + 1 < bounds.length; ++i)
    {
        const(char)[] piece = slicePoints(text, bounds[i], bounds[i + 1]);
        string[] part = styles[bounds[i] .. bounds[i + 1]];
        bool[] flags = begins[bounds[i] .. bounds[i + 1]];
        fit(piece, part, flags, width);
        rows ~= render(piece, part, flags);
    }
    return rows;
}

/++
Both of the reference's end crops leave the first `width` code points
of a line that grew past the window: trimming the trailing run only
removes what the crop would remove anyway, so one crop does both.
+/
private void fit(ref const(char)[] text, ref string[] styles, ref bool[] begins,
    const size_t width)
{
    if (styles.length <= width)
        return;
    size_t at = text.length;
    foreach (_; width .. styles.length)
        at = runeStart(text, at - 1);
    text = text[0 .. at];
    styles = styles[0 .. width];
    begins = begins[0 .. width];
}

/// One piece as the reference prints it: a styled run opens with its
/// attributes and closes again, plain text runs bare.
private string render(const(char)[] text, string[] styles, bool[] begins)
{
    string written;
    size_t at, point;
    while (point < styles.length)
    {
        const start = at;
        auto attrs = styles[point];
        if (attrs.length == 0)
        {
            do
            {
                at = runeEnd(text, at);
                ++point;
            }
            while (point < styles.length && styles[point].length == 0);
            written ~= text[start .. at];
        }
        else
        {
            do
            {
                at = runeEnd(text, at);
                ++point;
            }
            while (point < styles.length && styles[point] == attrs && !begins[point]);
            written ~= "\033[" ~ attrs ~ "m" ~ text[start .. at] ~ ansiReset;
        }
    }
    return written;
}

/// The text between two code point indices.
private const(char)[] slicePoints(const(char)[] text, const size_t from, const size_t to)
{
    return text[runeOffset(text, from) .. runeOffset(text, to)];
}

/// Code points in `text`: a lead byte and its continuations count
/// once, the way the line editor walks the same bytes.
private size_t runeCount(const(char)[] text)
{
    size_t at, taken;
    while (at < text.length)
    {
        at = runeEnd(text, at);
        ++taken;
    }
    return taken;
}

/// The byte offset of the code point at index `index`, or the length
/// when the text runs out first.
private size_t runeOffset(const(char)[] text, const size_t index)
{
    size_t at, taken;
    while (at < text.length && taken < index)
    {
        at = runeEnd(text, at);
        ++taken;
    }
    return at;
}

/// The first byte of the code point that byte `i` belongs to.
private size_t runeStart(const(char)[] text, size_t i)
{
    while (i > 0 && (text[i] & 0xC0) == 0x80)
        --i;
    return i;
}

/// The first byte after the code point that starts at `i`.
private size_t runeEnd(const(char)[] text, size_t i)
{
    ++i;
    while (i < text.length && (text[i] & 0xC0) == 0x80)
        ++i;
    return i;
}

version (unittest)
{
    import std.algorithm : canFind;

    @("headings carry the theme's weight and color")
    unittest
    {
        assert(highlightMarkdown("# head\n", true, 40) == "\033[1m# head\033[0m");
        assert(highlightMarkdown("## sub\n", true, 40) == "\033[1;95m## sub\033[0m");
        assert(highlightMarkdown("setext=\n----\n", true, 40)
            == "\033[1;95msetext=\033[0m\n\033[1;95m----\033[0m");
        assert(highlightMarkdown("title\n====\n", true, 40)
            == "\033[1mtitle\033[0m\n\033[1m====\033[0m");
    }

    @("a list colors its marks and leaves the words plain")
    unittest
    {
        assert(highlightMarkdown("- item\n", true, 40)
            == "\033[94m-\033[0m\033[90m \033[0mitem");
        assert(highlightMarkdown("1. num\n", true, 40) == "\033[94m1.\033[0m num");
        assert(highlightMarkdown("> quote\n", true, 40) == "\033[94m> \033[0mquote");
    }

    @("a task's marker is its own run beside the words")
    unittest
    {
        assert(highlightMarkdown("- [ ] task item here\n", true, 40)
            == "\033[94m- \033[0m\033[94m[ ]\033[0m task item here");
    }

    @("links color the label and the address, a strike the whole span")
    unittest
    {
        assert(highlightMarkdown("[a](u)\n", true, 40)
            == "[\033[94ma\033[0m](\033[96mu\033[0m)");
        assert(highlightMarkdown("~~gone~~\n", true, 40) == "\033[91m~~gone~~\033[0m");
    }

    @("a fenced block is one color on every line of it")
    unittest
    {
        assert(highlightMarkdown("```\nyellow\n```\n", true, 40)
            == "\033[33m```\033[0m\n\033[33myellow\033[0m\n\033[33m```\033[0m");
        assert(highlightMarkdown("```lang\ncode\n```\n", true, 40)
            == "\033[33m```\033[0m\033[33mlang\033[0m\n\033[33mcode\033[0m\n\033[33m```\033[0m");
    }

    @("the wrap folds a long word the way the reference does")
    unittest
    {
        // eleven code points at a window of four: three cuts, four rows
        assert(highlightMarkdown("abcdefghijkl\n", true, 4)
            == "abcd\nefgh\nijkl");
        assert(highlightMarkdown("one two three\n", true, 7) == "one two\nthree");
    }

    @("without color the text comes back plain and unwrapped")
    unittest
    {
        assert(highlightMarkdown("# head\n", false, 40) == "# head\n");
        assert(!highlightMarkdown("- item\n", false, 40).canFind("\033"));
    }

    @("tabs open to the reference's stop")
    unittest
    {
        assert(highlightMarkdown("a\tb\n", true, 40) == "a   b");
        // the column starts over at the line end, not where it left off
        assert(highlightMarkdown("abcdefg\n\tc\n", true, 40) == "abcdefg\n    c");
    }

    @("every code point of the source carries exactly one style")
    unittest
    {
        const source = prepare("a\n- [ ] task\n```c\nx = 1\n```\n# h\n\ttab\n");
        string[] styles;
        bool[] begins;
        scan(styles, begins, source, true);
        assert(styles.length == runeCount(source));
        assert(styles.length == begins.length);
    }
}
