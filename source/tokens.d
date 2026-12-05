/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.tokens;

/++
No tiktoken port, counts are UTF-8 bytes and advisory only the offline
fallback encoder. Never weigh them against a token budget.
+/
enum bool encoderIsFallback = true;

size_t countTokens(scope const(char)[] text)
{
    return text.length;
}

/// Truncate to at most maxTokens bytes, dropping an incomplete UTF-8
/// sequence at the cut (incomplete tail sequence is dropped).
string truncateToTokens(scope const(char)[] text, size_t maxTokens)
{
    if (text.length <= maxTokens)
        return text.idup;
    auto cut = text[0 .. maxTokens];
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

version (unittest)
{
    @("countTokens counts utf-8 bytes")
    unittest
    {
        assert(countTokens("héllo") == 6);
        assert(countTokens("") == 0);
    }

    @("truncateToTokens drops incomplete tail rune")
    unittest
    {
        assert(truncateToTokens("héllo", 2) == "h"); // cut lands mid-é
        assert(truncateToTokens("héllo", 4) == "hél");
        assert(truncateToTokens("héllo", 6) == "héllo");
        assert(truncateToTokens("héllo", 3) == "hé");
        assert(truncateToTokens("", 5) == "");
    }
}
