/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.sanitize;

/++
Leaked reasoning-marker cleanup for assistant content. Local backends can
stream hidden-reasoning markers into the visible answer. The light pass
always runs and strips only an unambiguous leaked head at the very start;
the full pass (--sanitize-thinking, or sanitize_thinking in config) also
drops whole think blocks, standalone tag lines and tokenizer special
tokens. The patterns prefer stripping standalone markers over preserving
literal tag discussions: leaked reasoning is far more common in practice
than prose about tags.
+/

import std.regex : regex, replace, replaceFirst;
import std.string : indexOf, strip, toLower;

/// Bytes scanned for a leaked head: four bytes per code point keeps a
/// 64-code-point window from hiding a marker behind multibyte text.
private enum headScanBytes = 256;
private enum thinkProbe = "think>";
private enum channelProbe = "<|channel>";
private enum thinkOpenTag = "<think>";
private enum thinkCloseTag = "</think>";

private enum specialTokenPattern = `<\|[^|]+\|>`;
private enum channelHeadPattern =
    `^\s*<\|channel>\s*(?:analysis|commentary|final|reasoning|thought)\s*<channel\|>\s*`;
private enum thinkBlockPattern = `^\s*<think>.*?</think>\s*`;
private enum thinkLinePattern = `^.*?\n\s*</think>\s*\n*`;
private enum thinkTagLinePattern = `^\s*</?think>\s*$\n?`;
private enum thinkHeadPattern = `^\s*</?think>\s*\n+`;

/++
Full pass (--sanitize-thinking): special tokens anywhere, a leaked chat
channel head, think blocks and the run of text before a stray closing
tag, and standalone tag lines; the result is trimmed.
+/
string sanitizeThinking(const(string) text)
{
    if (!text.length)
        return text;

    auto cleaned = replace(text, regex(specialTokenPattern), "");
    cleaned = replaceFirst(cleaned, regex(channelHeadPattern, "i"), "");
    while (true)
    {
        auto updated = replaceFirst(cleaned, regex(thinkBlockPattern, "is"), "");
        if (indexOf(updated.toLower, thinkCloseTag) >= 0)
            updated = replaceFirst(updated, regex(thinkLinePattern, "is"), "");
        if (updated == cleaned)
            break;
        cleaned = updated;
    }
    return strip(replace(cleaned, regex(thinkTagLinePattern, "im"), ""));
}

/++
Light pass, always on: a stray or channel marker at the very
start of content. No real answer begins that way, so nothing else is
touched; special tokens and mid-text tags survive.
+/
string stripLeakedHeads(const(string) text)
{
    return stripChannelHead(stripThinkHead(text));
}

private string stripThinkHead(const(string) text)
{
    if (!headHas(text, thinkProbe))
        return text;
    return replaceFirst(text, regex(thinkHeadPattern, "i"), "");
}

private string stripChannelHead(const(string) text)
{
    if (!headHas(text, channelProbe))
        return text;
    return replaceFirst(text, regex(channelHeadPattern, "i"), "");
}

private bool headHas(const(string) text, const(string) probe)
{
    auto window = text.length < headScanBytes ? text : text[0 .. headScanBytes];
    return indexOf(window.toLower, probe) >= 0;
}

/++
Drop control characters that would rewrite a terminal: C0 except newline
and tab, plus DEL. Server- and provider-shaped text passes through here
before an error line is printed; multibyte text is untouched.
+/
string stripControls(const(string) text)
{
    string clean;
    foreach (char c; text)
    {
        const control = (c < 0x20 && c != '\n' && c != '\t') || c == 0x7F;
        if (!control)
            clean ~= c;
    }
    return clean;
}

/++
Drop ANSI escape sequences whole: colors, cursor moves, charset selects.
stripControls alone would leave the "[31m" tail of a color code behind, so
terminal-shaped text (command output) passes through here first.
+/
string stripEscapes(const(string) text)
{
    string clean;
    size_t i = 0;
    while (i < text.length)
    {
        if (text[i] != 0x1B)
        {
            clean ~= text[i];
            ++i;
            continue;
        }
        if (i + 1 >= text.length)
            break;
        const next = text[i + 1];
        if (next == '[')
        {
            // CSI: parameters and intermediates up to the final byte.
            i += 2;
            while (i < text.length && text[i] < 0x40)
                ++i;
            if (i < text.length)
                ++i;
        }
        else if (next == ']')
        {
            // OSC: anything up to BEL or the string terminator ESC \.
            i += 2;
            while (i < text.length)
            {
                if (text[i] == 0x07)
                {
                    ++i;
                    break;
                }
                if (text[i] == 0x1B && i + 1 < text.length && text[i + 1] == '\\')
                {
                    i += 2;
                    break;
                }
                ++i;
            }
        }
        else if (next >= 0x20 && next <= 0x2F)
        {
            // An intermediate form, e.g. the charset select ESC ( B.
            i += 2;
            while (i < text.length && text[i] < 0x30)
                ++i;
            if (i < text.length)
                ++i;
        }
        else
        {
            // Two-byte escape: drop both.
            i += 2;
        }
    }
    return clean;
}

version (unittest)
{
    @("full sanitizer drops markers, keeps prose")
    unittest
    {
        assert(sanitizeThinking("") == "");
        assert(sanitizeThinking("plain answer") == "plain answer");
        assert(sanitizeThinking("before\n\nmore <|eot_id|>") == "before\n\nmore");
        assert(sanitizeThinking("use <think> here") == "use <think> here");
        assert(sanitizeThinking("<|channel>final<channel|>the answer") == "the answer");
    }

    @("full sanitizer strips blocks and stray tag lines")
    unittest
    {
        assert(sanitizeThinking("<think> x </think>") == "");
        assert(sanitizeThinking("<think></think>") == "");
        // prose after a dropped block survives
        assert(sanitizeThinking("<think> x </think> tail") == "tail");
        assert(sanitizeThinking("keep\n\n<think> x </think>")
            == "keep\n\n<think> x </think>");
        // a stray closing tag drops the lead-in before it: documented tradeoff
        assert(sanitizeThinking("keep\n</think>\n\nend") == "end");
        assert(sanitizeThinking("answer\n</think>\n") == "");
        assert(sanitizeThinking("\n\n</think>\n\nok") == "ok");
        assert(sanitizeThinking("<think>\n<think> y </think>\n\nend") == "end");
    }

    @("full sanitizer drops special tokens, light pass keeps them")
    unittest
    {
        assert(sanitizeThinking("keep <|eot_id|> and tags") == "keep  and tags");
        assert(stripLeakedHeads("keep <|eot_id|> and tags") == "keep <|eot_id|> and tags");
    }

    @("stripControls drops terminal escapes but keeps text")
    unittest
    {
        assert(stripControls("plain\nline\tok") == "plain\nline\tok");
        assert(stripControls("\x1b]0;title\x07red\x1b[0m") == "]0;titlered[0m");
        assert(stripControls("h\xC3\xA9llo") == "h\xC3\xA9llo");
        assert(stripControls("") == "");
    }

    @("stripEscapes removes whole sequences, not just the ESC byte")
    unittest
    {
        assert(stripEscapes("\x1b[31mred\x1b[0m") == "red");
        assert(stripEscapes("a\x1b]0;title\x07b") == "ab");
        assert(stripEscapes("esc\x1b(B end") == "esc end");
        assert(stripEscapes("plain") == "plain");
        assert(stripEscapes("") == "");
        // the tail stripControls leaves behind is gone before it runs
        assert(stripControls(stripEscapes("\x1b]0;title\x07red\x1b[0m")) == "red");
    }

    @("light pass strips only a leaked head")
    unittest
    {
        assert(stripLeakedHeads("") == "");
        assert(stripLeakedHeads("</think>") == "</think>"); // head needs a newline after it
        assert(stripLeakedHeads("</think>\nreal answer") == "real answer");
        assert(stripLeakedHeads("\n\n</think>\n\nok") == "ok");
        assert(stripLeakedHeads("<|channel>final<channel|>the answer") == "the answer");
        assert(stripLeakedHeads("<|channel>analysis<channel|>\n\nok") == "ok");
    }
}
