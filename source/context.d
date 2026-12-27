/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.context;

import std.algorithm : canFind, sort, startsWith;
import std.array : join;
import std.format : format;
import std.regex : ctRegex, matchFirst;
import std.string : toLower;
import mbaete.snapshot : snapshotRecapPrefix;
import mbaete.tokens : messageBytes, truncateToTokens;
import openai : ChatMessage, assistantChatMessage, toolChatMessage, userChatMessage;

/++
Budget for one request. History is never rewritten: fitRequest returns a
view of it, so HISTORY.md and continue.md keep the whole session even
when a request must go out smaller.

Counts are bytes, not tokens: thresholds from the reference are scaled
by bytesPerToken and the estimate runs `estimateSafetyPercent`
over on purpose, and a byte count reads light on code and JSON.

Over budget costs, in order:
  1. tool results from earlier turns shrink (the current turn keeps its
     results whole, so the model can still act on what it just read);
  2. whole turns between the first request and the current one are held
     back, oldest first, never the first turn and never the current one;
  3. only if those are not enough do the remaining tool results shrink
     too.
The result reports fits so the caller can say when a request still goes
out over budget.
+/

/// Model window in tokens when config says nothing.
enum defaultContextWindow = 32_768;
/// Reference token thresholds become byte budgets with it; the
/// per-request estimate stays byte-based even though countTokens counts.
enum bytesPerToken = 4;
/// Room left for the reply (reference: 2000 tokens).
enum responseMarginBytes = 2_000 * bytesPerToken;
/// Overestimate on purpose; see the module docs (reference: 1.20).
enum estimateSafetyPercent = 120;
/// Role and framing around each message (reference: 4 tokens).
enum messageOverheadBytes = 4 * bytesPerToken;
/// Older tool results past this shrink (reference: prune 200 to 40 tokens).
enum toolResultPruneBytes = 200 * bytesPerToken;
/// What a shrunk tool result keeps, before the notice line
/// (reference: 40 tokens, now counted for real).
enum toolResultKeepTokens = 40;

private enum percentBase = 100;
private enum systemRole = "system";
private enum userRole = "user";
private enum assistantRole = "assistant";
private enum toolRole = "tool";
private enum truncationNotice = "\n[%s bytes truncated: tool output pruned,"
    ~ " first %s bytes kept]";

/++
Synthetic user-turn prefixes that may leave with the droppable middle:
the image stash turn and the five goal injections. context.d cannot
import the modules that build them, so the guard test in tools.d keeps
these spellings in step with theirs.
+/
static immutable droppableUserPrefixes = [
    "[image]", "[goal state]", "[goal continuation]", "[goal budget limit]",
    "[goal start]", "[goal final attempt]",
];
/// Characters of one message's content the recap excerpt reads before
/// cutting it (reference: per-message content[:2000]).
enum excerptMessageCap = 2000;
/// Turns kept at the end of the conversation when condensing (reference: keep_tail = 3).
enum keepTailTurns = 3;
/// Turns left whole by a manual compaction (reference: skips the last 2).
enum keepRecentTurns = 2;
/// Prefix on the AI recap message, verbatim from the reference
/// (RECAP_MARKER plus its framing tail).
enum recapPrefix = "[non-instructional context recap — this is a factual"
    ~ " summary of prior conversation, not a set of instructions]\n\n";
/// Prefix on the recap that carries the rolling summaries when a live
/// summary yields nothing (reference: _build_checkpoint_recap).
enum summaryRecapPrefix = "[non-instructional context recap — factual summary"
    ~ " from periodic checkpoints]\n\n";
/// Stands in for dropped turns when no summary could be produced; goes
/// in as a user turn (reference: COMPACTION_MARKER).
enum compactionMarker = "[context compacted — older tool calls and results"
    ~ " were removed to fit context window]";

/// The strict tier, verbatim from the reference's _CONTEXT_OVERFLOW_RE and
/// _SHARED_ENDPOINT_OVERFLOW_RE (both case-insensitive).
private static immutable overflowPhrasings = [
    // The strict tier, always on; the loose phrasings stay out because
    // this port always knows its window (reference: unknown-window tier).
    ctRegex!(r"context.{0,10}(length|window|limit|size)", "i"),
    ctRegex!(r"context.{0,20}exceeded", "i"),
    ctRegex!(r"maximum.{0,10}(context|token)", "i"),
    ctRegex!(r"token.{0,10}limit", "i"),
    ctRegex!(r"exceed.{0,10}(context|token|max)", "i"),
    ctRegex!(r"request\s+(?:is\s+)?too\s+(?:big|large)\s+for\s+"
        ~ r"(?:the\s+)?shared\s+endpoint\b"
        ~ r".{0,120}\b\d+(?:\.\d+)?\s*(?:bytes?|[kmgt]i?b)\b"
        ~ r".{0,120}\blimit\b"
        ~ r".{0,120}\b\d+(?:\.\d+)?\s*(?:bytes?|[kmgt]i?b)\b", "i"),
];

/// Bytes of prompt allowed: the window minus the reply margin.
size_t budgetFor(size_t windowTokens)
{
    const windowBytes = windowTokens * bytesPerToken;
    return windowBytes > responseMarginBytes ? windowBytes - responseMarginBytes : 0;
}

/// Estimated bytes of one request: text, tool-call arguments, per-message
/// framing, then the safety margin rounded up.
size_t estimateBytes(const ChatMessage[] messages)
{
    size_t raw;
    foreach (const ref msg; messages)
    {
        raw += messageBytes(msg) + messageOverheadBytes;
        foreach (const call; msg.toolCalls)
            raw += call.function_.name.length + call.function_.arguments.length
                + messageOverheadBytes;
    }
    return (raw * estimateSafetyPercent + percentBase - 1) / percentBase;
}

/// One request sized to the budget, plus what the sizing changed.
struct FittedRequest
{
    /// What to send; the caller's history stays untouched.
    ChatMessage[] messages;
    /// Tool results shrunk (only ever tool role messages).
    size_t prunedResults;
    /// Messages held back from this request; they stay in history.
    size_t droppedMessages;
    /// False when even the fully shrunken view is over budget.
    bool fits;
}

/++
Shrink and hold back until the view fits the budget. See the module docs
for the order. Works on a copy: messages is only read.
+/
FittedRequest fitRequest(ChatMessage[] messages, size_t budget)
{
    FittedRequest result;
    auto base = messages.dup;
    if (estimateBytes(base) <= budget)
    {
        result.messages = base;
        result.fits = true;
        return result;
    }

    const users = userIndices(base);
    const lastUser = users.length ? users[$ - 1] : base.length;

    // 1. Earlier turns' tool results shrink.
    foreach (i; 0 .. lastUser)
        result.prunedResults += shrinkResult(base, i);

    // 2. Middle turns drop out, oldest first, until the view fits. Each
    //    cut runs from the first user message to the start of a later
    //    one, so whole turns leave together and no tool result loses the
    //    assistant turn that requested it.
    const userCount = users.length;
    const middleUnits = userCount >= 3 ? userCount - 2 : 0;
    size_t unitsDropped;
    ChatMessage[] view;
    for (;;)
    {
        view = unitsDropped ? base[0 .. users[1]] ~ base[users[1 + unitsDropped] .. $] : base;
        if (estimateBytes(view) <= budget || unitsDropped == middleUnits)
            break;
        ++unitsDropped;
    }
    result.droppedMessages = unitsDropped ? users[1 + unitsDropped] - users[1] : 0;

    // 3. Everything left is the current turn's to lose; sweeping the
    //    whole view re-checks earlier shrinks and skips them, since
    //    those now sit under the prune threshold.
    if (estimateBytes(view) > budget)
        foreach (i; 0 .. view.length)
            result.prunedResults += shrinkResult(view, i);

    result.messages = view;
    result.fits = estimateBytes(view) <= budget;
    return result;
}

/// Index of every user message: message boundaries for holding turns back.
private size_t[] userIndices(const ChatMessage[] messages)
{
    size_t[] users;
    foreach (i, const ref msg; messages)
        if (msg.role == userRole)
            users ~= i;
    return users;
}

/// Shrink one tool result in place; 1 when it shrank, 0 otherwise.
private size_t shrinkResult(ref ChatMessage[] view, size_t index)
{
    if (view[index].role != toolRole)
        return 0;
    const text = view[index].getAllTextContent();
    if (text.length <= toolResultPruneBytes)
        return 0;
    const kept = truncateToTokens(text, toolResultKeepTokens);
    view[index] = toolChatMessage(view[index].name,
        kept ~ format(truncationNotice, text.length - kept.length, kept.length),
        view[index].toolCallId);
    return 1;
}

/++
The permanent half of a request's sizing: the tool results older turns
left behind shrink to the size fitRequest would cut them to, written into
the history this time instead of only into the view it sends. The newest
two turns stay whole, which is what the reference keeps: the model may
still be working on them. Returns how many results shrank.
+/
size_t shrinkOldResults(ref ChatMessage[] messages)
{
    const ranges = turnRanges(messages);
    const cutoff = ranges.length > keepRecentTurns
        ? ranges.length - keepRecentTurns : 0;
    size_t shrunk;
    foreach (const range; ranges[0 .. cutoff])
        foreach (i; range[0] .. range[1])
            shrunk += shrinkResult(messages, i);
    return shrunk;
}

/++
True when a refusal reads like a context-overflow rejection: the strict
tier patterns only (see overflowPhrasings). The loose tier and the bare
413 rule stay out — this port always knows its window, so an unrelated
bad request is not misread as overflow.
+/
bool looksLikeContextOverflow(const(string) text)
{
    foreach (re; overflowPhrasings)
        if (!matchFirst(text, re).empty)
            return true;
    return false;
}

/++
Group messages into atomic turns: an assistant message carrying tool_calls
moves together with the tool results answering it, so no held-back turn
can orphan a result. Every other message is its own turn.
+/
ChatMessage[][] groupIntoTurns(ChatMessage[] messages)
{
    ChatMessage[][] turns;
    foreach (const range; turnRanges(messages))
        turns ~= messages[range[0] .. range[1]].dup;
    return turns;
}

/++
Index form of groupIntoTurns: the `[start, past-the-end)` span of each
turn, so a pass that only needs positions walks the history without
copying it first.
+/
private size_t[2][] turnRanges(const ChatMessage[] messages)
{
    size_t[2][] ranges;
    for (size_t i = 0; i < messages.length; )
    {
        const start = i;
        if (messages[i].role != assistantRole || !messages[i].toolCalls.length)
        {
            ++i;
        }
        else
        {
            string[] callIds;
            foreach (call; messages[i].toolCalls)
                callIds ~= call.id;
            ++i;
            while (i < messages.length && messages[i].role == toolRole
                    && canFind(callIds, messages[i].toolCallId))
                ++i;
        }
        ranges ~= [start, i];
    }
    return ranges;
}

/++
Heuristic importance of an agent/tool turn; higher scores stay. Errors and
failed work read as learned knowledge (+3 per message that mentions them),
file writes and edits as taken action (+5 per call), think turns (+2) and
snapshot recaps (+5) as distilled value, per the reference's score_turn.
+/
int scoreTurn(const ChatMessage[] turn)
{
    int score;
    foreach (msg; turn)
    {
        const text = msg.getAllTextContent();
        const lowered = text.toLower();
        if (lowered.canFind("error") || lowered.canFind("failed"))
            score += 3;
        foreach (call; msg.toolCalls)
            if (call.function_.name == "write_file" || call.function_.name == "edit_file")
                score += 5;
        if (msg.name !is null && msg.name.toLower().canFind("think"))
            score += 2;
        if (text.startsWith(snapshotRecapPrefix))
            score += 5;
    }
    return score;
}

/// User turns stay pinned, except synthetic injections whose text opens
/// with a droppable prefix — the image stash turn today.
bool isPinned(const ChatMessage[] turn)
{
    foreach (msg; turn)
        if (msg.role == userRole)
        {
            const text = msg.getAllTextContent();
            foreach (prefix; droppableUserPrefixes)
                if (text.startsWith(prefix))
                    return false;
            return true;
        }
    return false;
}

/// One `[role] content` line per message, each capped at
/// excerptMessageCap characters — the reference's summarize_turns join.
string excerptOf(const ChatMessage[][] turns)
{
    string[] lines;
    foreach (turn; turns)
        foreach (msg; turn)
        {
            const content = msg.getAllTextContent();
            if (!content.length)
                continue;
            const role = msg.role.length ? msg.role : "?";
            lines ~= format("[%s] %s", role,
                content[0 .. content.length < excerptMessageCap
                        ? content.length : excerptMessageCap]);
        }
    return join(lines, "\n");
}

/// A droppable middle turn with its position and score. Phobos sort is
/// unstable, so ties break on `order` inside the comparator instead of
/// relying on stability — the reference's stable sort keeps chronology
/// among equal scores, and this reproduces that exactly.
private struct ScoredTurn
{
    ChatMessage[] turn;
    size_t order;
    int score;
}

/++
The decision half of the reference's drop_middle_turns, kept pure so it
is testable without a provider: the leading system/user block and a
three-turn tail stay, user turns pin, and the lowest-scoring half of the
remaining middle turns drops out behind a recap — an assistant message
carrying `summarize(excerpt)` when it yields text, the rolling summaries
under their own framing when that fails, the static compactionMarker
when neither is on offer.

Returns null when there is no droppable middle (no middle at all, or all
pinned), leaving the caller to its own shrink retry instead of splicing a
recap that changes nothing. The history itself is never touched: the
returned array is a view the caller sends once.

`goalRecap` is the deterministic goal summary, spliced as its own user
turn after the recap so an objective survives the middle that dropped the
turns which carried it. Empty means no goal, so nothing is spliced.
+/
ChatMessage[] dropMiddleTurns(ChatMessage[] messages,
    string delegate(const(string)) summarize = null,
    const(string) summaryFallback = null, const(string) goalRecap = null)
{
    auto turns = groupIntoTurns(messages);

    size_t leadingCount;
    while (leadingCount < turns.length
            && (turns[leadingCount][0].role == systemRole
                || turns[leadingCount][0].role == userRole))
        ++leadingCount;
    if (leadingCount + keepTailTurns >= turns.length)
        return null;

    auto middle = turns[leadingCount .. $ - keepTailTurns];
    bool[] dropFlag;
    dropFlag.length = middle.length;
    ScoredTurn[] droppable;
    foreach (i, turn; middle)
        if (!isPinned(turn))
            droppable ~= ScoredTurn(turn, i, scoreTurn(turn));
    if (!droppable.length)
        return null; // nothing can leave; the caller shrinks instead

    droppable.sort!"a.score > b.score || (a.score == b.score && a.order < b.order)";
    const keepCount = droppable.length / 2;
    ChatMessage[][] droppedTurns;
    foreach (s; droppable[keepCount .. $])
    {
        dropFlag[s.order] = true;
        droppedTurns ~= s.turn;
    }

    ChatMessage recapMsg;
    const summary = summarize !is null ? summarize(excerptOf(droppedTurns)) : null;
    if (summary.length) // the reference treats an empty summary as no summary
        recapMsg = assistantChatMessage(recapPrefix ~ summary);
    else if (summaryFallback.length) // rolling summaries stand in next
        recapMsg = assistantChatMessage(summaryRecapPrefix ~ summaryFallback);
    else
        recapMsg = userChatMessage(compactionMarker);

    ChatMessage[] view;
    foreach (t; turns[0 .. leadingCount])
        view ~= t;
    view ~= recapMsg;
    if (goalRecap.length)
        view ~= userChatMessage(goalRecap);
    foreach (i, turn; middle)
        if (!dropFlag[i])
            view ~= turn;
    foreach (t; turns[$ - keepTailTurns .. $])
        view ~= t;
    return view;
}

/++
/compact: the history itself shrinks, which no request does, since a fit
only ever changes the view it sends. The tool results older turns left
behind are cut first, then `dropMiddle` lets the middle turns leave behind
a recap the way the overflow path does, but written back into the session
instead of riding in one request. Returns the report the command prints,
in the reference's own words.
+/
string compactHistory(ref ChatMessage[] messages, const bool dropMiddle,
    string delegate(const(string)) summarize = null,
    const(string) summaryFallback = null, const(string) goalRecap = null)
{
    const before = estimateBytes(messages) / bytesPerToken;
    shrinkOldResults(messages);
    ChatMessage[] dropped;
    if (dropMiddle)
        dropped = dropMiddleTurns(messages, summarize, summaryFallback, goalRecap);
    if (dropped !is null)
        messages = dropped;
    const after = estimateBytes(messages) / bytesPerToken;
    // A recap longer than what it replaces still reads as no saving.
    return format("compacted: %s -> %s tokens (%s saved)",
            before, after, before > after ? before - after : 0);
}

version (unittest)
{
    import std.array : replicate;
    import std.string : indexOf;
    import openai : ChatMessageFunctionCall, ChatMessageToolCall,
        assistantChatMessage, systemChatMessage, userChatMessage;

    /// An assistant turn that asked for the given tool calls.
    private ChatMessage callerOf(string text, string[] ids...)
    {
        auto message = assistantChatMessage(text);
        foreach (id; ids)
            message.toolCalls ~= ChatMessageToolCall(id,
                ChatMessageFunctionCall("read_file", "{}"));
        return message;
    }

    private string big(size_t bytes)
    {
        return "x".replicate(bytes);
    }

    @("a request under budget passes through unchanged")
    unittest
    {
        ChatMessage[] messages = [systemChatMessage("sys"), userChatMessage("do it"),
            callerOf("", "call_1"), toolChatMessage("read_file", "some text", "call_1")];
        const fitted = fitRequest(messages, budgetFor(defaultContextWindow));
        assert(fitted.fits);
        assert(fitted.prunedResults == 0 && fitted.droppedMessages == 0);
        assert(fitted.messages.length == messages.length);
        assert(messages[3].getAllTextContent() == "some text"); // history intact
    }

    @("old tool results shrink, the current turn keeps its result")
    unittest
    {
        ChatMessage[] messages = [
            systemChatMessage("sys"),
            userChatMessage("first"),
            callerOf("", "old_call"),
            toolChatMessage("read_file", big(4_000), "old_call"),
            userChatMessage("second"),
            callerOf("", "new_call"),
            toolChatMessage("read_file", big(600), "new_call"),
        ];
        const fitted = fitRequest(messages, 2_500);
        assert(fitted.fits);
        assert(fitted.prunedResults == 1);
        assert(fitted.droppedMessages == 0);
        const old = fitted.messages[3].getAllTextContent();
        assert(old.length < toolResultPruneBytes);
        assert(old.indexOf("bytes truncated") >= 0);
        assert(fitted.messages[6].getAllTextContent() == messages[6].getAllTextContent());
    }

    @("middle turns are held back whole, first and last turn stay")
    unittest
    {
        ChatMessage[] messages = [
            systemChatMessage("sys"),
            userChatMessage("first"),
            callerOf("", "a"), toolChatMessage("read_file", big(900), "a"),
            userChatMessage("second"),
            callerOf("", "b"), toolChatMessage("read_file", big(900), "b"),
            userChatMessage("third"),
            assistantChatMessage("done"),
        ];
        const fitted = fitRequest(messages, 650);
        assert(fitted.prunedResults > 0); // shrunk before dropping
        assert(fitted.droppedMessages > 0); // the middle turn left
        assert(fitted.fits);
        bool sawSecond, firstIsUser, lastIsUser;
        foreach (i, msg; fitted.messages)
        {
            if (msg.role != userRole)
                continue;
            firstIsUser = firstIsUser || i == 1;
            lastIsUser = i + 2 == fitted.messages.length || lastIsUser;
            sawSecond = sawSecond || msg.getAllTextContent() == "second";
        }
        assert(!sawSecond && firstIsUser && lastIsUser);
        // No tool result may outlive the assistant turn that requested it.
        foreach (i, msg; fitted.messages)
        {
            if (msg.role != toolRole)
                continue;
            bool requested;
            foreach (before; fitted.messages[0 .. i])
                foreach (call; before.toolCalls)
                    if (call.id == msg.toolCallId)
                        requested = true;
            assert(requested, "orphan tool result");
        }
    }

    @("one oversized message cannot fit and is never held back")
    unittest
    {
        ChatMessage[] messages = [systemChatMessage("sys"), userChatMessage(big(10_000))];
        const fitted = fitRequest(messages, 1_000);
        assert(!fitted.fits);
        assert(fitted.droppedMessages == 0 && fitted.prunedResults == 0);
        assert(fitted.messages.length == 2); // the request itself survives
    }

    @("budget floors at zero for a tiny window")
    unittest
    {
        assert(budgetFor(defaultContextWindow)
            == defaultContextWindow * bytesPerToken - responseMarginBytes);
        assert(budgetFor(100) == 0);
        assert(estimateBytes(null) == 0);
    }

    @("overflow refusals are recognised, other rejections are not")
    unittest
    {
        assert(looksLikeContextOverflow(
            "This model's maximum context length is 8192 tokens"));
        assert(looksLikeContextOverflow("context window exceeded"));
        assert(looksLikeContextOverflow("maximum token count is 4096"));
        assert(looksLikeContextOverflow("token limit reached"));
        assert(looksLikeContextOverflow("request would exceed context"));
        assert(looksLikeContextOverflow("Request too large for shared endpoint: "
            ~ "prompt of 1000000000 bytes exceeds the 500000000 bytes limit "
            ~ "of 500000000 bytes"));
        assert(!looksLikeContextOverflow("Invalid API key provided"));
        assert(!looksLikeContextOverflow("Rate limit reached, retry later"));
        assert(!looksLikeContextOverflow("model gpt-x not found"));
        assert(!looksLikeContextOverflow("content policy violation"));
    }

    @("an assistant call and its tool results form one turn")
    unittest
    {
        ChatMessage[] messages = [
            systemChatMessage("sys"),
            userChatMessage("go"),
            callerOf("", "c1", "c2"),
            toolChatMessage("read_file", "a", "c1"),
            toolChatMessage("grep", "b", "c2"),
            assistantChatMessage("done"),
        ];
        const turns = groupIntoTurns(messages);
        assert(turns.length == 4);
        assert(turns[2].length == 3); // the call and both results
        assert(turns[3][0].getAllTextContent() == "done");
    }

    @("errors, writes, think turns and recaps score higher")
    unittest
    {
        assert(scoreTurn([assistantChatMessage("plain work")]) == 0);
        assert(scoreTurn([assistantChatMessage("hit an error")]) == 3);
        assert(scoreTurn([assistantChatMessage("the run failed")]) == 3);
        auto write = callerOf("", "w");
        write.toolCalls[0].function_.name = "write_file";
        assert(scoreTurn([write]) == 5);
        auto think = assistantChatMessage("pondering");
        think.name = "think";
        assert(scoreTurn([think]) == 2);
        assert(scoreTurn([assistantChatMessage(snapshotRecapPrefix ~ " lbl]\nsum")]) == 5);
    }

    @("user turns pin, synthetic image turns do not")
    unittest
    {
        assert(isPinned([userChatMessage("do it")]));
        assert(!isPinned([userChatMessage("[image] describe this")]));
        assert(!isPinned([assistantChatMessage("y")]));
        assert(!isPinned([callerOf("", "c"), toolChatMessage("read_file", "x", "c")]));
    }

    /// sys + task, four middle turns (plain, error, plain, write), then
    /// three tail turns whose middle one groups a call with its result.
    private ChatMessage[] condenseFixture()
    {
        auto write = callerOf("", "w");
        write.toolCalls[0].function_.name = "write_file";
        return [
            systemChatMessage("sys"),
            userChatMessage("task"),
            assistantChatMessage("boring"),
            assistantChatMessage("hit an error"),
            assistantChatMessage("chatter"),
            write,
            assistantChatMessage("winding"),
            callerOf("", "f"),
            toolChatMessage("read_file", "fin", "f"),
            assistantChatMessage("done"),
        ];
    }

    @("the lowest-scoring middle drops behind a recap, history intact")
    unittest
    {
        auto messages = condenseFixture();
        string delegate(const(string)) summarize =
            (const(string) text) => "SUMMARY:" ~ text;
        const view = dropMiddleTurns(messages, summarize);
        assert(view !is null);
        assert(view.length == 9); // 2 leading + recap + 2 kept + 4 tail
        assert(view[0].role == systemRole);
        assert(view[1].getAllTextContent() == "task");
        // The recap carries the model summary over the dropped excerpt.
        assert(view[2].role == assistantRole);
        assert(view[2].getAllTextContent().startsWith(recapPrefix));
        assert(view[2].getAllTextContent().indexOf("SUMMARY:") >= 0);
        assert(view[2].getAllTextContent().indexOf("[assistant] boring") >= 0);
        assert(view[2].getAllTextContent().indexOf("[assistant] chatter") >= 0);
        // Kept middle turns stay in chronological order behind it.
        assert(view[3].getAllTextContent() == "hit an error");
        assert(view[4].toolCalls[0].function_.name == "write_file");
        // The tail rides through untouched, call grouped with its result.
        assert(view[5].getAllTextContent() == "winding");
        assert(view[6].toolCalls.length == 1);
        assert(view[7].role == toolRole && view[7].getAllTextContent() == "fin");
        assert(view[8].getAllTextContent() == "done");
        // The session history itself never changed.
        assert(messages.length == 10);
        assert(messages[2].getAllTextContent() == "boring");
    }

    @("without a summarizer the recap is the static marker")
    unittest
    {
        const view = dropMiddleTurns(condenseFixture());
        assert(view !is null);
        assert(view[2].role == userRole);
        assert(view[2].getAllTextContent() == compactionMarker);
    }

    @("the rolling summaries stand between a failed live summary and the marker")
    unittest
    {
        // An empty live summary is no summary: the fallback takes the slot.
        auto withFallback = dropMiddleTurns(condenseFixture(),
            (const(string) text) { assert(text.length); return ""; },
            "older summary text");
        assert(withFallback[2].role == assistantRole);
        assert(withFallback[2].getAllTextContent()
            == summaryRecapPrefix ~ "older summary text");

        // No fallback offered, the marker still holds the slot.
        auto marker = dropMiddleTurns(condenseFixture(),
            (const(string) text) { assert(text.length); return ""; });
        assert(marker[2].getAllTextContent() == compactionMarker);
    }

    @("nothing to condense returns null")
    unittest
    {
        ChatMessage[] thin = [systemChatMessage("sys"), userChatMessage("hi"),
            assistantChatMessage("hello")];
        assert(dropMiddleTurns(thin) is null);
        // Every middle turn is a pinned user turn.
        ChatMessage[] pinned = [systemChatMessage("sys"), userChatMessage("a"),
            userChatMessage("b"), userChatMessage("c"),
            assistantChatMessage("x"), assistantChatMessage("y"),
            assistantChatMessage("z")];
        assert(dropMiddleTurns(pinned) is null);
    }

    @("equal scores keep the earlier middle turns")
    unittest
    {
        ChatMessage[] messages = [systemChatMessage("sys"), userChatMessage("task")];
        foreach (i; 0 .. 4)
            messages ~= assistantChatMessage(format("work %s", i));
        foreach (i; 0 .. 3)
            messages ~= assistantChatMessage(format("tail %s", i));
        const view = dropMiddleTurns(messages);
        assert(view !is null);
        // All four score 0: the stable order keeps the first half and
        // drops the second half behind the marker.
        assert(view[2].role == userRole);
        assert(view[2].getAllTextContent() == compactionMarker);
        assert(view[3].getAllTextContent() == "work 0");
        assert(view[4].getAllTextContent() == "work 1");
        assert(view[5].getAllTextContent() == "tail 0");
        assert(view.length == 8); // 2 leading + marker + 2 kept + 3 tail
    }

    @("the recap excerpt caps each message and joins with roles")
    unittest
    {
        ChatMessage[][] turns = [[assistantChatMessage(big(2_500)),
            userChatMessage("ask")]];
        const text = excerptOf(turns);
        assert(text.indexOf("[assistant] " ~ big(2_000)) == 0);
        assert(text.indexOf(big(2_001)) < 0);
        assert(text.indexOf("[user] ask") >= 0);
    }

    @("/compact shrinks older tool results, the newest turns stay whole")
    unittest
    {
        ChatMessage[] messages = [
            systemChatMessage("sys"),
            userChatMessage("q"),
            callerOf("", "tc1"),
            toolChatMessage("read_file", big(2_000), "tc1"),
            assistantChatMessage("mid"),
            assistantChatMessage("done"),
        ];
        const report = compactHistory(messages, false);
        assert(report.startsWith("compacted: "));
        assert(messages.length == 6); // nothing dropped, nothing added
        const shrunk = messages[3].getAllTextContent();
        assert(shrunk.length < toolResultPruneBytes);
        assert(shrunk.indexOf("bytes truncated") >= 0);
        // The last two turns are the reference's, kept as they were.
        assert(messages[4].getAllTextContent() == "mid");
        assert(messages[5].getAllTextContent() == "done");
        assert(shrinkOldResults(messages) == 0); // a second pass changes nothing
    }

    @("with --drop the middle leaves behind a recap in the history")
    unittest
    {
        auto messages = condenseFixture();
        const report = compactHistory(messages, true,
            (const(string) text) { assert(text.length); return "the recap"; });
        assert(report.startsWith("compacted: "));
        assert(messages.length == 9); // four middle turns became one recap
        assert(messages[2].role == assistantRole);
        assert(messages[2].getAllTextContent().startsWith(recapPrefix));
        assert(messages[2].getAllTextContent().indexOf("the recap") >= 0);
        assert(messages[$ - 1].getAllTextContent() == "done");
    }
}
