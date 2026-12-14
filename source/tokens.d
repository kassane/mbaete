/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.tokens;

import std.algorithm.iteration : splitter;
import std.array : Appender, appender;
import std.base64 : Base64;
import std.conv : to;
import std.string : indexOf;
import std.uni : isWhite, unicode;

import mir.algebraic : optionalMatch;
import openai : ChatMessage, ChatUserMessageContentItem,
    ChatUserMessageFileContent, ChatUserMessageImageContent,
    ChatUserMessageTextContent;

/++
cl100k_base counted for real: the reference's pre-tokenizer pattern
walked by hand (contractions, prefixed letter runs, digit runs of up to
three, punctuation with its trailing newlines, whitespace), then
byte-pair merges in rank order through a min-heap. The ranks compile in
from data/, so counts are exact: the reference's fallback warning never
fires and instruction admission may bind on these once its budget ports.
+/
enum bool encoderIsFallback = false;

/// Tokens in text under cl100k_base; exact, not a byte estimate.
size_t countTokens(scope const(char)[] text)
{
    return encode(text).length;
}

/++
Cut to at most maxTokens, decoded like the reference: a cut that lands
inside a character yields U+FFFD there. A short text comes back whole.
+/
string truncateToTokens(scope const(char)[] text, size_t maxTokens)
{
    const ids = encode(text);
    if (ids.length <= maxTokens)
        return text.idup;
    ubyte[] cut;
    foreach (id; ids[0 .. maxTokens])
        cut ~= vocab.byRank[id].dup;
    return decodeReplace(cut);
}

/++
Bytes one message contributes to a request: its text plus any image or
file payload. The library's text helper cannot read array-form content
from a const message and returns nothing for it, which would make a
stashed image invisible to the budget.
+/
size_t messageBytes(const ChatMessage message)
{
    size_t bytes;
    message.content.optionalMatch!(
        (const string text) { bytes += text.length; },
        (const(ChatUserMessageContentItem[]) items)
        {
            foreach (const item; items)
                item.optionalMatch!(
                    (const ChatUserMessageTextContent text)
                    {
                        bytes += text.text.length;
                    },
                    (const ChatUserMessageImageContent image)
                    {
                        bytes += image.imageUrl.url.length;
                    },
                    (const ChatUserMessageFileContent file)
                    {
                        bytes += file.file.fileData.length;
                    },
                );
        },
    );
    return bytes;
}

/// Cut to at most maxBytes on a character boundary, dropping an
/// incomplete tail sequence (the byte budget's clip, not a token cut).
string truncateBytes(scope const(char)[] text, size_t maxBytes)
{
    if (text.length <= maxBytes)
        return text.idup;
    auto cut = text[0 .. maxBytes];
    size_t end = cut.length;
    size_t s = end - 1;
    while (s > 0 && (cut[s] & 0xC0) == 0x80)
        --s; // walk back to sequence start
    if (sequenceLength(cut[s]) > end - s)
        end = s; // incomplete tail sequence
    return cut[0 .. end].idup;
}

/// Expected byte length of the sequence starting at b, 0 if not a lead byte.
private size_t sequenceLength(ubyte b)
{
    if (b < 0x80)
        return 1;
    if ((b & 0xE0) == 0xC0)
        return 2;
    if ((b & 0xF0) == 0xE0)
        return 3;
    if ((b & 0xF8) == 0xF0)
        return 4;
    return 0;
}

// ------------------------------------------------------------------
// Vocab, compiled in from data/cl100k_base.tiktoken ("<b64> <rank>").
// ------------------------------------------------------------------

private immutable string vocabSource = import("cl100k_base.tiktoken");

private struct Vocabulary
{
    size_t[const(ubyte)[]] ranks; /// token bytes -> rank
    const(ubyte)[][] byRank; /// rank -> token bytes
}

private Vocabulary vocab;
private bool tablesReady;
private alias PropertySet = typeof(unicode("L"));
private PropertySet letterSet;
private PropertySet numberSet;

/// Build the rank tables and the property sets once, on first use.
private void ensureTables()
{
    if (tablesReady)
        return;
    foreach (const line; vocabSource.splitter('\n'))
    {
        if (line.length == 0)
            continue;
        const space = line.indexOf(' ');
        auto key = Base64.decode(line[0 .. space]).idup; // AA keys are immutable
        const rank = line[space + 1 .. $].to!size_t;
        if (vocab.byRank.length <= rank)
            vocab.byRank.length = rank + 1;
        vocab.byRank[rank] = key;
        vocab.ranks[key] = rank;
    }
    letterSet = unicode("L");
    numberSet = unicode("N");
    tablesReady = true;
}

/// Rank of one token's bytes, size_t.max when no merge covers them.
private size_t rankOf(scope const(ubyte)[] token)
{
    const found = token in vocab.ranks;
    return found is null ? size_t.max : *found;
}

// ------------------------------------------------------------------
// Pre-tokenizer: the reference pattern, one ordered branch at a time.
//   '(?i:[sdmt]|ll|ve|re) | [^\r\n\p{L}\p{N}]?+\p{L}++ | \p{N}{1,3}+
//   | ?[^\s\p{L}\p{N}]++[\r\n]*+ | \s++$ | \s*[\r\n] | \s+(?!\S) | \s
// The \s* of \s*[\r\n] backtracks, so that branch claims a run up to
// and including its last newline; the alternatives are decided per
// position in the order below.
// ------------------------------------------------------------------

private bool isLetter(dchar c)
{
    if (c < 0x80)
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    return letterSet[c];
}

private bool isNumber(dchar c)
{
    if (c < 0x80)
        return c >= '0' && c <= '9';
    return numberSet[c];
}

/// [^\s\p{L}\p{N}]: whatever punctuation and symbols are left.
private bool isPunct(dchar c)
{
    return !isWhite(c) && !isLetter(c) && !isNumber(c);
}

/// Length of the contraction tail (s|d|m|t|ll|ve|re, case-insensitive)
/// starting at index, 0 when none starts there.
private size_t contractionTail(scope const(char)[] text, size_t at)
{
    if (at >= text.length)
        return 0;
    const first = text[at];
    if (first == 's' || first == 'd' || first == 'm' || first == 't'
        || first == 'S' || first == 'D' || first == 'M' || first == 'T')
        return 1;
    if (at + 1 >= text.length)
        return 0;
    const a = text[at] | 0x20;
    const b = text[at + 1] | 0x20;
    if (a == 'l' && b == 'l')
        return 2;
    if (a == 'v' && b == 'e')
        return 2;
    if (a == 'r' && b == 'e')
        return 2;
    return 0;
}

/++
Decode one character at index and advance past it. An invalid byte
yields U+FFFD and advances one, so scanning always makes progress.
+/
private dchar decodeAt(scope const(char)[] text, ref size_t index)
{
    const ubyte b = text[index];
    if (b < 0x80)
    {
        ++index;
        return cast(dchar) b;
    }
    size_t length;
    dchar min;
    if ((b & 0xE0) == 0xC0)
    {
        length = 2;
        min = 0x80;
    }
    else if ((b & 0xF0) == 0xE0)
    {
        length = 3;
        min = 0x800;
    }
    else if ((b & 0xF8) == 0xF0)
    {
        length = 4;
        min = 0x10000;
    }
    else
    {
        ++index;
        return '\uFFFD';
    }
    if (index + length > text.length)
    {
        ++index;
        return '\uFFFD';
    }
    dchar value = b & (0x7F >> length);
    foreach (k; 1 .. length)
    {
        const ubyte next = text[index + k];
        if ((next & 0xC0) != 0x80)
        {
            ++index;
            return '\uFFFD';
        }
        value = (value << 6) | (next & 0x3F);
    }
    if (value < min || value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF))
    {
        ++index;
        return '\uFFFD';
    }
    index += length;
    return value;
}

/// Byte past the longest run starting at index that accepts holds.
private size_t runEnd(alias accepts)(scope const(char)[] text, size_t index)
{
    while (index < text.length)
    {
        const before = index;
        if (!accepts(decodeAt(text, index)))
        {
            index = before;
            break;
        }
    }
    return index;
}

/// Punctuation run followed by its trailing \r\n characters.
private size_t punctEnd(scope const(char)[] text, size_t index)
{
    index = runEnd!isPunct(text, index);
    return runEnd!(c => c == '\r' || c == '\n')(text, index);
}

/// Pre-tokenize and byte-pair encode text into vocabulary ranks.
private size_t[] encode(scope const(char)[] text)
{
    auto ids = appender!(size_t[])();
    if (text.length == 0)
        return ids.data;
    ensureTables();
    size_t begin;
    while (begin < text.length)
    {
        size_t i = begin;
        if (text[i] == '\'')
        {
            const tail = contractionTail(text, i + 1);
            if (tail != 0)
            {
                i += 1 + tail;
                bpePiece(text[begin .. i], ids);
                begin = i;
                continue;
            }
        }
        const c = decodeAt(text, i); // i now sits past the first character
        if (isLetter(c))
        {
            i = runEnd!isLetter(text, i);
            bpePiece(text[begin .. i], ids);
            begin = i;
            continue;
        }
        if (c != '\r' && c != '\n' && !isNumber(c))
        {
            // The pattern's possessive prefix takes this character; a
            // letter run has to follow it or the branch fails whole.
            size_t k = i;
            if (k < text.length && isLetter(decodeAt(text, k)))
            {
                i = runEnd!isLetter(text, k);
                bpePiece(text[begin .. i], ids);
                begin = i;
                continue;
            }
        }
        if (isNumber(c))
        {
            // \p{N}{1,3}: at most three digits, no prefix.
            i = begin;
            int taken;
            while (taken < 3 && i < text.length)
            {
                auto step = i;
                if (!isNumber(decodeAt(text, step)))
                    break;
                i = step;
                ++taken;
            }
            bpePiece(text[begin .. i], ids);
            begin = i;
            continue;
        }
        if (c == ' ')
        {
            size_t k = i;
            if (k < text.length && isPunct(decodeAt(text, k)))
            {
                i = punctEnd(text, k);
                bpePiece(text[begin .. i], ids);
                begin = i;
                continue;
            }
        }
        else if (isPunct(c))
        {
            i = punctEnd(text, i);
            bpePiece(text[begin .. i], ids);
            begin = i;
            continue;
        }
        // Whitespace, once A-D have all failed: the run to the end
        // (\s++$), through its last newline (\s*[\r\n], the \s*
        // backtracks), everything but its last character (\s+(?!\S)),
        // or that last character on its own (\s).
        i = runEnd!isWhite(text, begin);
        if (i == text.length)
        {
            bpePiece(text[begin .. i], ids);
            begin = i;
            continue;
        }
        size_t through = begin; // end of the \s*[\r\n] match
        bool sawNewline;
        size_t k = begin;
        while (k < i)
        {
            auto step = k;
            const dchar ch = decodeAt(text, step);
            if (ch == '\r' || ch == '\n')
            {
                through = step;
                sawNewline = true;
            }
            k = step;
        }
        if (sawNewline)
            i = through;
        else
        {
            size_t last = i - 1;
            while (last > begin && (text[last] & 0xC0) == 0x80)
                --last;
            if (last > begin)
                i = last; // the run had several characters; drop the last
        }
        bpePiece(text[begin .. i], ids);
        begin = i;
    }
    return ids.data;
}

// ------------------------------------------------------------------
// Byte-pair encoding: merge the lowest-rank adjacent pair (leftmost of
// equals) until no pair is in the vocab.
// ------------------------------------------------------------------

private struct Pair
{
    size_t rank;
    size_t left;
    size_t right;
}

private bool before(const Pair a, const Pair b)
{
    return a.rank != b.rank ? a.rank < b.rank : a.left < b.left;
}

private void heapInsert(ref Pair[] heap, ref size_t heapLen, const Pair item)
{
    if (heapLen == heap.length)
        heap.length = heap.length * 2 + 64; // the pre-sized bound holds
    heap[heapLen] = item;
    size_t i = heapLen;
    ++heapLen;
    while (i)
    {
        const parent = (i - 1) / 2;
        if (before(heap[parent], item))
            break;
        heap[i] = heap[parent];
        i = parent;
    }
    heap[i] = item;
}

private Pair heapPop(ref Pair[] heap, ref size_t heapLen)
{
    const top = heap[0];
    --heapLen;
    if (heapLen == 0)
        return top;
    const last = heap[heapLen];
    heap[0] = last;
    size_t i = 0;
    for (;;)
    {
        const l = 2 * i + 1;
        if (l >= heapLen)
            break;
        const r = l + 1;
        const child = r < heapLen && before(heap[r], heap[l]) ? r : l;
        if (!before(last, heap[child]))
        {
            heap[i] = heap[child];
            i = child;
        }
        else
            break;
    }
    heap[i] = last;
    return top;
}

/++
Merge pairs inside one pre-token's bytes, appending the resulting ranks.
A heap keeps a pathological single-class run (a megabyte of one letter)
linearithmic; a popped entry whose pair no longer reads back the same
rank was overtaken by a merge, and a newer entry covers it.
+/
private void bpePiece(scope const(char)[] text, ref Appender!(size_t[]) ids)
{
    const bytes = cast(const(ubyte)[]) text;
    const n = bytes.length;
    if (n == 0)
        return;
    if (n == 1)
    {
        ids.put(rankOf(bytes));
        return;
    }
    auto start = new size_t[](n);
    auto end = new size_t[](n);
    auto prev = new size_t[](n);
    auto next = new size_t[](n);
    auto alive = new bool[](n);
    foreach (k; 0 .. n)
    {
        start[k] = k;
        end[k] = k + 1;
        prev[k] = k == 0 ? size_t.max : k - 1;
        next[k] = k == n - 1 ? size_t.max : k + 1;
        alive[k] = true;
    }
    // n-1 initial pairs plus at most two per merge, merges at most n-1:
    // pre-size the block and index into it. Appending to the popped slice
    // re-copies the whole heap on every push, which a megabyte run turns
    // into minutes.
    auto heap = new Pair[](3 * n);
    size_t heapLen;
    foreach (k; 0 .. n - 1)
    {
        const r = rankOf(bytes[k .. k + 2]);
        if (r != size_t.max)
            heapInsert(heap, heapLen, Pair(r, k, k + 1));
    }
    while (heapLen)
    {
        const top = heapPop(heap, heapLen);
        if (!alive[top.left] || !alive[top.right] || next[top.left] != top.right)
            continue;
        if (rankOf(bytes[start[top.left] .. end[top.right]]) != top.rank)
            continue; // a merge changed this pair; a newer entry covers it
        end[top.left] = end[top.right];
        alive[top.right] = false;
        const nx = next[top.right];
        next[top.left] = nx;
        if (nx != size_t.max)
        {
            prev[nx] = top.left;
            const r = rankOf(bytes[start[top.left] .. end[nx]]);
            if (r != size_t.max)
                heapInsert(heap, heapLen, Pair(r, top.left, nx));
        }
        if (prev[top.left] != size_t.max)
        {
            const r = rankOf(bytes[start[prev[top.left]] .. end[top.left]]);
            if (r != size_t.max)
                heapInsert(heap, heapLen, Pair(r, prev[top.left], top.left));
        }
    }
    size_t node = 0;
    while (node != size_t.max)
    {
        ids.put(rankOf(bytes[start[node] .. end[node]]));
        node = next[node];
    }
}

// ------------------------------------------------------------------
// Decode a token cut back to text, replacing what cannot be read.
// ------------------------------------------------------------------

/++
UTF-8 with U+FFFD in place of anything unreadable, the way the
reference decodes a truncated token sequence: a cut inside a character
replaces the whole partial run, and an invalid byte costs one
replacement before decoding resumes at the next byte.
+/
private string decodeReplace(const(ubyte)[] bytes)
{
    auto outText = appender!string();
    size_t i;
    while (i < bytes.length)
    {
        const ubyte b = bytes[i];
        if (b < 0x80)
        {
            outText.put(cast(char) b);
            ++i;
            continue;
        }
        size_t length;
        dchar min;
        ubyte secondLo = 0x80;
        ubyte secondHi = 0xBF;
        if (b >= 0xC2 && b <= 0xDF)
        {
            length = 2;
            min = 0x80;
        }
        else if (b == 0xE0)
        {
            length = 3;
            min = 0x800;
            secondLo = 0xA0; // no overlong forms
        }
        else if ((b >= 0xE1 && b <= 0xEC) || (b >= 0xEE && b <= 0xEF))
        {
            length = 3;
            min = 0x800;
        }
        else if (b == 0xED)
        {
            length = 3;
            min = 0x800;
            secondHi = 0x9F; // no surrogates
        }
        else if (b == 0xF0)
        {
            length = 4;
            min = 0x10000;
            secondLo = 0x90; // no overlong forms
        }
        else if (b >= 0xF1 && b <= 0xF3)
        {
            length = 4;
            min = 0x10000;
        }
        else if (b == 0xF4)
        {
            length = 4;
            min = 0x10000;
            secondHi = 0x8F; // no past U+10FFFF
        }
        else
        {
            outText.put('\uFFFD');
            ++i;
            continue;
        }
        // Walk the continuations: the sequence stops at the first byte
        // that cannot continue it, or ends with the input.
        size_t k = 1;
        for (;; ++k)
        {
            if (k == length) // every continuation seen; assemble it
            {
                dchar value = b & (0x7F >> length);
                foreach (j; 1 .. length)
                    value = (value << 6) | (bytes[i + j] & 0x3F);
                outText.put(value < min ? '\uFFFD' : value);
                i += length;
                break;
            }
            if (i + k >= bytes.length)
            {
                outText.put('\uFFFD'); // cut mid-character
                i = bytes.length;
                break;
            }
            const ubyte next = bytes[i + k];
            if ((next & 0xC0) != 0x80
                || (k == 1 && (next < secondLo || next > secondHi)))
            {
                outText.put('\uFFFD'); // retry from the bad byte
                i += k;
                break;
            }
        }
    }
    return outText.data;
}

version (unittest)
{
    @("countTokens matches the cl100k reference counts")
    unittest
    {
        assert(countTokens("") == 0);
        assert(countTokens("hello world") == 2);
        assert(countTokens("don't") == 2);
        assert(countTokens("it's a test, isn't it?") == 9);
        assert(countTokens("def foo(x):\n    return x + 1\n") == 11);
        assert(countTokens("你好，世界！") == 7);
        assert(countTokens("日本語のテキストです") == 9);
        assert(countTokens("Привет, мир!") == 7);
        assert(countTokens("مرحبا بالعالم") == 10);
        assert(countTokens("🎉🚀 emoji party 🎉") == 11);
        assert(countTokens("naïve café résumé") == 7);
        assert(countTokens("  leading and trailing  ") == 5);
        assert(countTokens("a  b   c") == 5);
        assert(countTokens("line1\nline2\r\nline3\n\nline4") == 11);
        assert(countTokens("tab\there") == 3);
        assert(countTokens("mixed \t whitespace \n") == 4);
        assert(countTokens("'quoted' \"double\" -- dash ... ellipsis") == 11);
        assert(countTokens("1234567890") == 4);
        assert(countTokens("3.14159") == 4);
        assert(countTokens("١٢٣") == 6);
        assert(countTokens("e = mc^2 && x < y | z >> 2") == 14);
        assert(countTokens("<|im_start|> system </tool_call>") == 11);
        assert(countTokens("snake_case camelCase kebab-case") == 7);
        assert(countTokens("https://example.com/path?q=1&x=2") == 12);
        assert(countTokens("SELECT * FROM users WHERE id = 42;") == 10);
        assert(countTokens("{\"json\": [1, 2, {\"nested\": true}]}") == 15);
        assert(countTokens("MiXeD CaSe WoRdS") == 10);
        assert(countTokens("repeat repeat repeat repeat repeat") == 5);
        assert(countTokens("The quick brown fox jumps over the lazy dog. The quick brown fox jumps over the lazy dog." ~
            " The quick brown fox jumps over the lazy dog. The quick brown fox jumps over the lazy dog. ") == 41);
        assert(countTokens("def train(model, data, lr=1e-3):\n    for batch in data:\n        loss = model(batch)\n  " ~
            "      loss.backward()\n        optimizer.step()\n        optimizer.zero_grad()\n") == 38);
        assert(countTokens("  if (x > 0 && y < 1) { return x / y; }  // division\n") == 24);
        assert(countTokens("(foo) bar -baz qux") == 7);
        assert(countTokens("\tfoo bar\tbaz") == 5);
        assert(countTokens("Don'T stop believin'") == 6);
        assert(countTokens(" 123 4567890") == 6);
        assert(countTokens(" \n x and a \n b") == 6);
        assert(countTokens("1234567890 3.14 0x1F") == 13);
        assert(countTokens("'tisn't can't we've") == 8);
        assert(countTokens("x[0] = arr[i+1];") == 10);
        assert(countTokens("!\n\ntext after blank line") == 5);
        assert(countTokens("x = [i ** 2 for i in range(10) if i % 2 == 0]") == 23);
        assert(countTokens("ключ=значение; пароль=секрет123") == 14);
        assert(countTokens("ünïcödé tëst — em-dash …ellipsis ‘quotes’") == 17);
        assert(countTokens("\u0000\u0001\u0002 control") == 4);
        assert(countTokens(" nbsp here") == 3);
        assert(countTokens("ideographic　space") == 3);
        assert(countTokens("line sep") == 2);
        assert(countTokens("<!DOCTYPE html>\n<html><head><title>Test</title></head>\n<body><p class=\"intro\">Hello, " ~
            "world!</p></body></html>") == 33);
        assert(countTokens("name,age,city\nAlice,30,Paris\nBob,25,Tokyo\n") == 19);
        assert(countTokens("2026-12-13 10:00:01 INFO  starting server pid=42\n2026-12-13 10:00:02 ERROR failed to bin" ~
            "d port 8080\n") == 41);
        assert(countTokens("自然语言处理是人工智能的一个重要分支。它使计算机能够理解和生成人类语言，包括文本和语音。近年来，基于深度学习的方法取得了显著进展。") == 70);
        assert(countTokens("| col | val |\n|-----|-----|\n| a   | 1   |\n| b   | 2   |\n") == 26);
        assert(countTokens("-diff --git a/x.c b/x.c\n+++ b/x.c\n@@ -1,3 +1,3 @@\n-old line\n+new line\n") == 33);
        assert(countTokens("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4ifQ.SflKxwRJSMeKKF2QT4fwp" ~
            "MeJf36POk6yJV_adQssw5c") == 75);
        assert(countTokens("def main():\n    #处理中文注释\n    print(\"héllo wörld\")\n    return 0\n") == 26);
        assert(countTokens("SELECT u.name, COUNT(*) FROM users u JOIN orders o ON u.id = o.uid\nWHERE o.total > 100 G" ~
            "ROUP BY u.name ORDER BY 2 DESC LIMIT 10;\n") == 38);
        assert(countTokens("const fs = require('fs');\nasync function load(p) {\n  const d = await fs.promises.readFi" ~
            "le(p, 'utf8');\n  return JSON.parse(d);\n}\n") == 35);
        assert(countTokens("# mbaete\n\nA YAGNI coding agent for open models, in D.\n\nThe name is Guarani with the a" ~
            "postrophe knocked off: `mba'ete`, the\ngenuine thing. `-te` is also the intensifier, the piece that turn" ~
            "s\n`mba'éte` into *a great thing*. One letter away stands `mbarete`,\nwhich means strong; not this one." ~
            "\n\n`mba'e` is a thing, everything that is not a person, and Guarani bolts\nit onto verbs: `mba'e-apo` i" ~
            "s to do things (work), `mba'e-rexa` is to\nsee things (one who foretells).\n\nSee the repo, do the work," ~
            " report what is true. Very much indeed.\n\n## What works\n\n- Two ways to run. An interactive session, o" ~
            "r a one-s") == 178);
        assert(countTokens("# mbaete\n\nD port of the vendored Python coding agent (clone under `vendor/`, never name" ~
            "d in\nsources, docs or comments). Core-loop parity first: agent loop, provider client, tools, edit, sess" ~
            "ion/context, config, REPL. Defer a2a/acp servers, audit, metaskills, sandbox runtimes, secret encryption" ~
            ".\n\n## Reference (read-only)\n- The reference implementation is a gitignored clone under `vendor/`: nev" ~
            "er edit it,\n  never run its Makefile or pytest as project commands.\n- Behavior is defined by the clone" ~
            "'s `docs.md/` (29 files), its `ChangeLog.md`, and\n  `agent.py` (15.7k LOC, the loop).\n- Runtime state " ~
            "l") == 155);
        assert(countTokens("/++ SPDX-License-Identifier: Apache-2.0 ++/\nmodule mbaete.app;\n\nimport std.algorithm :" ~
            " canFind, sort, startsWith;\nimport std.array : join, replicate, split;\nimport std.conv : ConvException" ~
            ", to;\nimport std.format : format;\nimport std.json : JSONType, JSONValue, parseJSON;\nimport std.proces" ~
            "s : environment;\nimport std.stdio;\n\nimport core.stdc.errno : EINTR, errno;\nimport core.sys.posix.fcn" ~
            "tl : F_GETFL, F_SETFL, O_NONBLOCK, fcntl;\nimport core.sys.posix.signal : SIGINT, sigaction, sigaction_t" ~
            ";\nimport core.sys.posix.termios : TCIFLUSH, tcflush;\nimport core.sys.posix.unistd : STDIN_FILENO, read" ~
            ";\nimpo") == 165);
        assert(countTokens("/++ SPDX-License-Identifier: Apache-2.0 ++/\nmodule mbaete.context;\n\nimport std.algorit" ~
            "hm : canFind, sort, startsWith;\nimport std.array : join;\nimport std.format : format;\nimport std.regex" ~
            " : ctRegex, matchFirst;\nimport std.string : toLower;\nimport mbaete.snapshot : snapshotRecapPrefix;\nim" ~
            "port mbaete.tokens : messageBytes, truncateToTokens;\nimport openai : ChatMessage, assistantChatMessage," ~
            " toolChatMessage, userChatMessage;\n\n/++\nBudget for one request. History is never rewritten: fitReques" ~
            "t returns a\nview of it, so HISTORY.md and continue.md keep the whole session even\nwhen a request must " ~
            "go out") == 142);
        assert(countTokens("\"\"\"Shared token counting and truncation using tiktoken.\"\"\"\n\nimport threading\n\ni" ~
            "mport tiktoken\n\n\nclass _FallbackEncoder:\n    \"\"\"Conservative byte counting when tokenizer data is" ~
            " unavailable offline.\"\"\"\n\n    def encode(self, text: str, **kwargs) -> list[int]:\n        return l" ~
            "ist(text.encode(\"utf-8\"))\n\n    def decode(self, tokens: list[int]) -> str:\n        return bytes(tok" ~
            "ens).decode(\"utf-8\", errors=\"ignore\")\n\n\n_encoder = None\n_is_fallback = False\n_warned = False\n_" ~
            "lock = threading.Lock()\n\n\ndef _get_encoder():\n    \"\"\"Return the shared encoder, building it on fi" ~
            "rst use.\n\n    Subagents count tokens") == 133);
    }

    @("truncateToTokens cuts on a token boundary, U+FFFD at a bad cut")
    unittest
    {
        assert(truncateToTokens("The quick brown fox jumps over the lazy dog. The quick brown fox jumps over the " ~
            "lazy dog. The quick brown fox jumps over the lazy dog. The quick brown fox jumps over the lazy dog. ", 7)
            == "The quick brown fox jumps over the");
        assert(truncateToTokens("def foo(x):\n    return x + 1\n", 5) == "def foo(x):\n   ");
        assert(truncateToTokens("你好，世界！日本語のテキスト", 3) == "你好，");
        assert(truncateToTokens("naïve café résumé — em-dash …ellipsis", 6) == "naïve café résum");
        assert(truncateToTokens("🎉🎉 party 🎉 tonight", 3) == "🎉");
        assert(truncateToTokens("tab\there and\nmixed\r\nnewlines", 4) == "tab\there and");
        assert(truncateToTokens("你好，世界！", 4) == "你好，�");
        assert(truncateToTokens("你好，世界！", 0) == "");
    }

    @("truncateBytes drops an incomplete tail rune")
    unittest
    {
        assert(truncateBytes("héllo", 2) == "h"); // cut lands mid-é
        assert(truncateBytes("héllo", 4) == "hél");
        assert(truncateBytes("héllo", 6) == "héllo");
        assert(truncateBytes("héllo", 3) == "hé");
        assert(truncateBytes("", 5) == "");
    }

    @("messageBytes counts the image payload, not just the text")
    unittest
    {
        import openai : userChatMessage, userChatMessageWithImages;
        import std.array : replicate;

        const url = "data:image/png;base64," ~ replicate("A", 4096);
        auto withImage = userChatMessageWithImages("look", [url]);
        assert(messageBytes(withImage) == "look".length + url.length);
        assert(messageBytes(userChatMessage("plain")) == "plain".length);

        // A const message must count too, or the budget never sees it.
        const frozen = withImage;
        assert(messageBytes(frozen) == "look".length + url.length);
    }
}
