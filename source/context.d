/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.context;

import std.format : format;
import mbaete.tokens : messageBytes, truncateToTokens;
import openai : ChatMessage, toolChatMessage;

/++
Budget for one request. History is never rewritten: fitRequest returns a
view of it, so HISTORY.md and continue.md keep the whole session even
when a request must go out smaller.

Counts are bytes, like tokens.d, so token thresholds from the reference
are scaled by bytesPerToken and the estimate runs `estimateSafetyPercent`
over on purpose: a byte count reads light on code and JSON.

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
/// Token budgets become byte budgets with it; countTokens() measures bytes.
enum bytesPerToken = 4;
/// Room left for the reply (reference: 2000 tokens).
enum responseMarginBytes = 2_000 * bytesPerToken;
/// Overestimate on purpose; see the module docs (reference: 1.20).
enum estimateSafetyPercent = 120;
/// Role and framing around each message (reference: 4 tokens).
enum messageOverheadBytes = 4 * bytesPerToken;
/// Older tool results past this shrink (reference: prune 200 to 40 tokens).
enum toolResultPruneBytes = 200 * bytesPerToken;
/// What a shrunk tool result keeps, before the notice line.
enum toolResultKeepBytes = 40 * bytesPerToken;

private enum percentBase = 100;
private enum userRole = "user";
private enum toolRole = "tool";
private enum truncationNotice = "\n[%s bytes truncated: tool output pruned,"
    ~ " first %s bytes kept]";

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
    const kept = truncateToTokens(text, toolResultKeepBytes);
    view[index] = toolChatMessage(view[index].name,
        kept ~ format(truncationNotice, text.length - kept.length, toolResultKeepBytes),
        view[index].toolCallId);
    return 1;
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
        const fitted = fitRequest(messages, 500);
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
}
