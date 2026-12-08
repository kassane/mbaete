/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.snapshot;

/++
Snapshot tool state for proactive context collapse: `save` marks a
checkpoint at the current tool-call boundary, and `restore` replaces
everything since it with a compact summary message, freeing budget while
keeping the important facts visible. Completed restores accumulate in
history, which the loop injects into the system prompt every turn, so
summaries survive even when older turns are pruned from the request.
+/
import openai : ChatMessage, ChatMessageContent;
import std.algorithm : canFind, sort;
import std.range.primitives : walkLength;
import std.array : join, replicate;
import std.format : format;
import std.json : JSONType, JSONValue, toJSON;
import mbaete.tokens : countTokens;

/// Character caps and the injection sentinel, per the tool's docs.
enum maxLabelLength = 100;
enum maxSummaryLength = 4000;
enum maxHistory = 10;
enum maxSummaryDisplay = 1200;
/// Character budget for the rendered prompt injection (~1500 tokens).
enum injectionBudget = 6000;

/// Sorted so the invalid-action error lists them alphabetically.
enum validActions = ["cancel", "restore", "save", "status"];

/// Calls of these tools never dirty a snapshot scope.
enum readOnlyTools = [
    "read_file", "read_multiple_files", "list_files", "grep", "fetch_url",
    "view_image", "think", "todo", "snapshot", "outline", "decide",
];

/// One completed restore, kept for prompt injection.
private struct HistoryEntry
{
    string label;
    string summary;
}

/// Argument lookup mirroring the other tools: null when absent or not an object.
private const(JSONValue)* lookupArg(const(JSONValue) args, const(string) key)
{
    if (args.type != JSONType.object)
        return null;
    auto map = args.object;
    return key in map;
}

/// String value for `key`, or null when absent or not a string.
private string strValue(const(JSONValue) args, const(string) key)
{
    auto v = lookupArg(args, key);
    return v !is null && v.type == JSONType.string ? v.str : null;
}

/// Prefix of `text` holding at most `limit` whole characters.
private string cutChars(const(string) text, size_t limit)
{
    if (walkLength(text) <= limit)
        return text;
    size_t bytes, taken;
    while (taken < limit && bytes < text.length)
    {
        const c = cast(uint) text[bytes];
        const w = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
        bytes += w;
        ++taken;
    }
    return text[0 .. bytes];
}

/++
Session state behind the snapshot tool. Explicit checkpoints key off a
tool_call_id marker in the message history; implicit restores collapse
everything after the newest user message or restore boundary, whichever
is newer. Restoring through a dirty scope (any non-read-only tool ran
since the last boundary) is refused unless forced.
+/
class SnapshotState
{
    // Explicit checkpoint state, set by save and cleared by restore/cancel.
    bool explicitActive;
    string explicitLabel;
    string explicitBeginToolCallId;
    /// Id of the tool result that carried the newest restore, so the next
    /// implicit scope starts after it rather than re-collapsing it.
    string lastRestoreToolCallId;
    // Tools that ran inside the current scope; reset at every boundary.
    private bool[string] dirtyTools;
    private HistoryEntry[] history;
    // Metrics, mirrored in the status response.
    private long saves, restores, cancels, blocked, forceRestores, tokensSaved;
    private string cachedInjection;
    private bool injectionDirty = true;

    /// True once a non-read-only tool has run inside the current scope.
    @property bool dirty() const
    {
        return dirtyTools.length > 0;
    }

    private void clearExplicit()
    {
        explicitActive = false;
        explicitLabel = null;
        explicitBeginToolCallId = null;
    }

    /// Handle one call: JSON response, or `error: ...` the model can act on.
    string process(const(JSONValue) args, ChatMessage[]* box,
        const(string) toolCallId)
    {
        string action;
        string display = "''";
        auto va = lookupArg(args, "action");
        if (va !is null)
        {
            if (va.type == JSONType.string)
            {
                action = va.str;
                display = "'" ~ action ~ "'";
            }
            else if (va.type == JSONType.null_)
                display = "None";
            else
                display = (*va).toJSON();
        }
        if (!validActions.canFind(action))
            return format("error: invalid action %s, expected one of: %s",
                display, join(validActions, ", "));

        if (action == "save")
            return saveCheckpoint(strValue(args, "label"), toolCallId);
        if (action == "restore")
        {
            if (box is null)
                return "error: restore requires access to the message list";
            auto fv = lookupArg(args, "force");
            const force = fv !is null && fv.type == JSONType.true_;
            return restoreScope(strValue(args, "summary"), box, force, toolCallId);
        }
        if (action == "cancel")
            return cancelCheckpoint();
        return statusJson();
    }

    private string saveCheckpoint(const(string) label, const(string) toolCallId)
    {
        if (!label.length)
            return "error: save requires a non-empty 'label' parameter";
        if (walkLength(label) > maxLabelLength)
            return format("error: label exceeds %s character limit", maxLabelLength);
        if (explicitActive)
            return format("error: explicit checkpoint already active (label='%s'). Call cancel first.",
                explicitLabel);

        explicitActive = true;
        explicitLabel = label;
        explicitBeginToolCallId = toolCallId;
        resetDirty();
        ++saves;
        JSONValue resp;
        resp["action"] = "save";
        resp["label"] = label;
        resp["status"] = "checkpoint_set";
        return resp.toJSON();
    }

    private string restoreScope(const(string) summary, ChatMessage[]* box,
        bool force, const(string) toolCallId)
    {
        if (!summary.length)
            return "error: restore requires a non-empty 'summary' parameter";
        if (walkLength(summary) > maxSummaryLength)
            return format("error: summary exceeds %s character limit", maxSummaryLength);

        if (dirty && !force)
        {
            ++blocked;
            auto names = dirtyTools.keys;
            names.sort();
            return format("error: scope is dirty (%s). "
                    ~ "Call `snapshot restore force=true` to override, "
                    ~ "or `snapshot cancel` to keep context.", join(names, ", "));
        }

        long startIdx;
        if (auto err = resolveStart(box, startIdx))
            return err;

        // The current turn's assistant message (which issued this restore)
        // and any earlier tool results in the same batch are excluded:
        // collapsing them would orphan tool_call_ids. Scan backwards for
        // the last assistant message with tool_calls.
        auto m = *box;
        long endIdx = cast(long) m.length;
        for (long i = endIdx - 1; i >= startIdx; --i)
            if (m[i].role == "assistant" && m[i].toolCalls.length)
            {
                endIdx = i;
                break;
            }

        if (endIdx - startIdx <= 0)
        {
            JSONValue resp;
            resp["action"] = "restore";
            resp["status"] = "warning";
            resp["message"] = "empty scope — nothing to collapse";
            return resp.toJSON();
        }

        const turnsCollapsed = endIdx - startIdx;
        size_t tokensBefore;
        foreach (i; startIdx .. endIdx)
            tokensBefore += countTokens(m[i].getAllTextContent());
        const tokensAfter = countTokens(summary);
        const savedNow = tokensBefore > tokensAfter ? tokensBefore - tokensAfter : 0;

        const label = explicitLabel.length ? explicitLabel : "investigation";
        ChatMessage recap;
        recap.role = "assistant";
        recap.content = ChatMessageContent(format("[snapshot: %s]\n%s\n"
                ~ "(collapsed %s turns, saved ~%s tokens)",
                label, summary, turnsCollapsed, savedNow));
        // No tool_call_id on the recap: an assistant message without
        // tool_calls carrying one is rejected by strict providers. The
        // restore's own tool-result message keeps the id for scope
        // resolution instead.

        *box = m[0 .. startIdx] ~ [recap] ~ m[endIdx .. $];

        history ~= HistoryEntry(label, cutChars(summary, maxSummaryDisplay));
        if (history.length > maxHistory)
            history = history[$ - maxHistory .. $];

        ++restores;
        tokensSaved += savedNow;
        if (force && dirty)
            ++forceRestores;
        clearExplicit();
        lastRestoreToolCallId = toolCallId;
        resetDirty();
        injectionDirty = true;

        JSONValue resp;
        resp["action"] = "restore";
        resp["status"] = "collapsed";
        resp["turns_collapsed"] = turnsCollapsed;
        resp["tokens_saved"] = savedNow;
        return resp.toJSON();
    }

    /++
    Index of the first message the scope may collapse, written to `start`
    on success; an error string (empty when fine) otherwise. An explicit
    checkpoint keys off its tool_call_id marker and skips sibling results
    from the same batch; otherwise the newest user message or restore
    boundary wins.
    +/
    private string resolveStart(ChatMessage[]* box, ref long start)
    {
        auto m = *box;
        if (explicitActive && explicitBeginToolCallId.length)
        {
            foreach (i; 0 .. m.length)
            {
                if (m[i].toolCallId == explicitBeginToolCallId)
                {
                    while (i + 1 < m.length && m[i + 1].role == "tool")
                        ++i;
                    start = i + 1;
                    return null;
                }
            }
            return "error: explicit checkpoint marker was removed (likely by compaction). "
                ~ "Call `snapshot cancel` and try again.";
        }

        long lastUserIdx = -1, lastRestoreIdx = -1;
        foreach_reverse (i; 0 .. m.length)
        {
            if (lastUserIdx < 0 && m[i].role == "user")
                lastUserIdx = i;
            if (lastRestoreIdx < 0 && lastRestoreToolCallId.length
                && m[i].toolCallId == lastRestoreToolCallId)
                lastRestoreIdx = i;
            if (lastUserIdx >= 0
                && (lastRestoreIdx >= 0 || !lastRestoreToolCallId.length))
                break;
        }
        long boundary = -1;
        if (lastUserIdx >= 0)
            boundary = lastUserIdx;
        if (lastRestoreIdx > boundary)
            boundary = lastRestoreIdx;
        if (boundary < 0)
            return "error: no implicit checkpoint found (no user message in history)";
        start = boundary + 1;
        return null;
    }

    private string cancelCheckpoint()
    {
        if (!explicitActive)
        {
            JSONValue resp;
            resp["action"] = "cancel";
            resp["status"] = "no_checkpoint";
            resp["message"] = "no explicit checkpoint to cancel";
            return resp.toJSON();
        }
        const label = explicitLabel;
        clearExplicit();
        ++cancels;
        JSONValue resp;
        resp["action"] = "cancel";
        resp["status"] = "cleared";
        resp["label"] = label;
        return resp.toJSON();
    }

    private string statusJson()
    {
        JSONValue resp;
        resp["action"] = "status";
        resp["explicit_active"] = explicitActive;
        JSONValue nullLabel;
        resp["explicit_label"] = explicitLabel.length ? JSONValue(explicitLabel) : nullLabel;
        resp["dirty"] = dirty;
        auto names = dirtyTools.keys;
        names.sort();
        JSONValue[] items;
        foreach (n; names)
            items ~= JSONValue(n);
        JSONValue arr;
        arr.array = items;
        resp["dirty_tools"] = arr;
        resp["history_count"] = cast(long) history.length;
        JSONValue stats;
        stats["saves"] = saves;
        stats["restores"] = restores;
        stats["cancels"] = cancels;
        stats["blocked"] = blocked;
        stats["force_restores"] = forceRestores;
        stats["tokens_saved"] = tokensSaved;
        resp["stats"] = stats;
        return resp.toJSON();
    }

    /// Record that a non-read-only tool ran inside the current scope.
    void markDirty(const(string) toolName)
    {
        if (!readOnlyTools.canFind(toolName))
            dirtyTools[toolName] = true;
    }

    void resetDirty()
    {
        dirtyTools.clear();
    }

    /++
    Render history for system-prompt injection, cached until the next
    restore. Null when there is nothing to show or no entry fits the
    budget.
    +/
    string injectIntoPrompt()
    {
        if (!history.length)
            return null;
        if (!injectionDirty && cachedInjection !is null)
            return cachedInjection;

        string[] lines = [
            historySentinel
            ~ "\n[Snapshot history — prior investigation summaries]"
        ];
        size_t totalChars;
        foreach (entry; history)
        {
            const line = format("\n- [%s] %s", entry.label,
                cutChars(entry.summary, maxSummaryDisplay));
            const chars = walkLength(line);
            if (totalChars + chars > injectionBudget)
                break;
            lines ~= line;
            totalChars += chars;
        }
        cachedInjection = lines.length > 1 ? join(lines) : null;
        injectionDirty = false;
        return cachedInjection;
    }

    /// Marks injected history so the loop can strip a prior injection.
    enum historySentinel = "<!-- mbaete:snapshot-history-39a7c -->";
}

version (unittest)
{
    import std.algorithm : startsWith;
    import std.json : parseJSON;
    import std.string : indexOf;
    import openai : assistantChatMessage, systemChatMessage, userChatMessage;

    // -preview=safer rejects &local at a non-scope parameter; the escape is
    // confined here exactly as boxAddressOf does in the loop.
    private ChatMessage[]* box(ref ChatMessage[] m) @trusted
    {
        return cast(ChatMessage[]*)&m;
    }

    private ChatMessage toolMsg(const(string) id, const(string) text = "result")
    {
        ChatMessage m;
        m.role = "tool";
        m.toolCallId = id;
        m.content = ChatMessageContent(text);
        return m;
    }

    @("save validation and the double-save refusal")
    void testSaveValidation()
    {
        auto snap = new SnapshotState;
        assert(snap.process(parseJSON("{\"action\":\"save\"}"), null, "tc1")
                == "error: save requires a non-empty 'label' parameter");
        assert(snap.process(
                parseJSON(format("{\"action\":\"save\",\"label\":\"%s\"}", replicate("x", 101))),
                null, "tc1")
                == "error: label exceeds 100 character limit");
        auto ok = snap.process(parseJSON("{\"action\":\"save\",\"label\":\"probe\"}"),
            null, "tc1");
        assert(parseJSON(ok)["status"].str == "checkpoint_set");
        auto err = snap.process(parseJSON("{\"action\":\"save\",\"label\":\"second\"}"),
            null, "tc2");
        assert(err.startsWith("error: explicit checkpoint already active (label='probe')"));
        assert(snap.process(parseJSON("{\"action\":\"bogus\"}"), null, "")
                == "error: invalid action 'bogus', expected one of: cancel, restore, save, status");
    }

    @("explicit restore splices the scope into a recap")
    void testExplicitRestoreSplice()
    {
        auto snap = new SnapshotState;
        ChatMessage[] msgs = [systemChatMessage("sys")];
        assert(snap.process(parseJSON("{\"action\":\"save\",\"label\":\"probe\"}"),
                box(msgs), "tc-save").length);
        msgs ~= toolMsg("tc-save", "checkpoint set");
        msgs ~= userChatMessage("work");
        msgs ~= toolMsg("tc-x", "some result text");
        auto resp = snap.process(
            parseJSON("{\"action\":\"restore\",\"summary\":\"key facts\"}"), box(msgs), "tc-r");
        assert(parseJSON(resp)["status"].str == "collapsed");
        assert(parseJSON(resp)["turns_collapsed"].integer == 2);
        assert(msgs.length == 3 && msgs[2].role == "assistant");
        assert(msgs[2].getAllTextContent().startsWith("[snapshot: probe]"));
        // The recap must carry no tool_call_id: an assistant message with
        // tool_call_id but no tool_calls is rejected by strict providers.
        assert(msgs[2].toolCallId == "");
        // The marker is gone now, so a second explicit-free restore falls
        // to the implicit boundary instead of failing.
        assert(!snap.explicitActive);
    }

    @("dirty scope blocks restore unless forced")
    void testDirtyProtection()
    {
        auto snap = new SnapshotState;
        ChatMessage[] msgs = [systemChatMessage("sys"), userChatMessage("q")];
        msgs ~= toolMsg("t0", "r0");
        snap.markDirty("write_file");
        assert(!readOnlyTools.canFind("write_file"));
        assert(readOnlyTools.canFind("read_file") && readOnlyTools.canFind("think"));
        auto blocked = snap.process(
            parseJSON("{\"action\":\"restore\",\"summary\":\"s\"}"), box(msgs), "tc1");
        assert(blocked.startsWith("error: scope is dirty (write_file)"));
        assert(blocked.indexOf("force=true") >= 0
                && blocked.indexOf("snapshot cancel") >= 0);
        auto forced = snap.process(
            parseJSON("{\"action\":\"restore\",\"summary\":\"s\",\"force\":true}"),
            box(msgs), "tc1");
        assert(parseJSON(forced)["status"].str == "collapsed");
    }

    @("implicit restore starts after the newest user message")
    void testImplicitRestore()
    {
        auto snap = new SnapshotState;
        ChatMessage[] msgs = [
            systemChatMessage("sys"),
            userChatMessage("q1"),
            toolMsg("t1", "r1"),
        ];
        auto resp = snap.process(
            parseJSON("{\"action\":\"restore\",\"summary\":\"done\"}"), box(msgs), "tc-r");
        assert(parseJSON(resp)["status"].str == "collapsed");
        assert(parseJSON(resp)["turns_collapsed"].integer == 1);
        // A second restore with no newer user message hits the empty scope.
        auto again = snap.process(
            parseJSON("{\"action\":\"restore\",\"summary\":\"more\"}"), box(msgs), "");
        assert(parseJSON(again)["status"].str == "warning");
    }

    @("cancel reports and clears the checkpoint")
    void testCancel()
    {
        auto snap = new SnapshotState;
        auto none = snap.process(parseJSON("{\"action\":\"cancel\"}"), null, "");
        assert(parseJSON(none)["status"].str == "no_checkpoint");
        snap.process(parseJSON("{\"action\":\"save\",\"label\":\"x\"}"), null, "tc1");
        auto ok = snap.process(parseJSON("{\"action\":\"cancel\"}"), null, "");
        assert(parseJSON(ok)["status"].str == "cleared");
        assert(!snap.explicitActive);
    }

    @("prompt injection caches and honors the budget")
    void testInjection()
    {
        auto snap = new SnapshotState;
        assert(snap.injectIntoPrompt() is null);
        ChatMessage[] msgs = [
            systemChatMessage("sys"), userChatMessage("q"), toolMsg("t", "r")
        ];
        auto fat = replicate("f", 3900); // display cap trims it to 1200 chars
        foreach (i; 0 .. 6)
        {
            msgs ~= userChatMessage(format("q%s", i));
            msgs ~= toolMsg(format("t%s", i), "r");
            snap.process(parseJSON(format(
                    "{\"action\":\"restore\",\"summary\":\"%s\"}", fat)), box(msgs), "");
        }
        auto text = snap.injectIntoPrompt();
        assert(text !is null && text.startsWith(SnapshotState.historySentinel));
        assert(text == snap.injectIntoPrompt()); // cached
        // Budget 6000 chars, each line ~1220: only a few entries fit.
        size_t entryCount, at;
        while ((at = text.indexOf("- [", at)) >= 0)
        {
            ++entryCount;
            at += 3;
        }
        assert(entryCount < 6);
    }
}
