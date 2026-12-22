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
/// Character cap on a stored checkpoint summary.
enum maxSummaryLength = 4000;
/// Completed restores kept for prompt injection.
enum maxHistory = 10;
/// Summary excerpt cap in rendered output.
enum maxSummaryDisplay = 1200;
/// Character budget for the rendered prompt injection (~1500 tokens).
enum injectionBudget = 6000;
/// Prefix a /restore recap carries; context.d scores such turns higher
/// because they are distilled knowledge (reference: SNAPSHOT_RECAP_PREFIX).
enum snapshotRecapPrefix = "[snapshot:";
/// What a /restore recap says when the summarize call had nothing to read
/// or came back empty.
private enum collapsedFallbackSummary = "(context collapsed by user)";

/// Sorted so the invalid-action error lists them alphabetically.
static immutable validActions = ["cancel", "restore", "save", "status"];

/// Calls of these tools never dirty a snapshot scope.
static immutable readOnlyTools = [
    "read_file", "read_multiple_files", "list_files", "grep", "fetch_url",
    "view_image", "think", "todo", "snapshot", "outline", "decide",
];

/// One completed restore, kept for prompt injection.
private struct HistoryEntry
{
    string label;
    string summary;
}

/// The first message a scope may collapse, or the error saying why not.
private struct ScopeStart
{
    long index = -1;
    string error;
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
    /// Whether an explicit checkpoint is in force.
    bool explicitActive;
    /// Label given to the explicit checkpoint.
    string explicitLabel;
    /// tool_call id marking where the explicit scope began.
    string explicitBeginToolCallId;
    /// Index-keyed checkpoint, the REPL's /save: where the scope began and
    /// which conversation generation it was taken against.
    private bool explicitBeginSaved;
    private size_t explicitBeginIndex;
    private size_t saveGeneration;
    /// Bumped whenever the history is rewritten under an index checkpoint,
    /// so the next restore refuses the stale index instead of collapsing
    /// the wrong range.
    private size_t generation;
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

    /// Forget every checkpoint and restore: a conversation that was
    /// cleared has nothing left to put back.
    void reset()
    {
        clearExplicit();
        generation = 0;
        lastRestoreToolCallId = null;
        dirtyTools = null;
        history = null;
        saves = restores = cancels = blocked = forceRestores = 0;
        tokensSaved = 0;
        cachedInjection = null;
        injectionDirty = true;
    }

    /++
    The history was rewritten outside a restore, so an index checkpoint
    taken against the old one no longer names a real range: the next
    restore refuses it instead of collapsing the wrong messages.
    +/
    void invalidateIndexCheckpoint()
    {
        ++generation;
    }

    private void clearExplicit()
    {
        explicitActive = false;
        explicitLabel = null;
        explicitBeginToolCallId = null;
        explicitBeginSaved = false;
        explicitBeginIndex = 0;
        saveGeneration = 0;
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
            const fv = lookupArg(args, "force");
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

    /++
    The REPL's /save: pin the scope to how long the history is right now
    rather than to a tool-call marker. Returns an error string, or null
    once the checkpoint is set.
    +/
    string saveAtIndex(const(string) label, const size_t index)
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
        explicitBeginSaved = true;
        explicitBeginIndex = index;
        saveGeneration = generation;
        resetDirty();
        ++saves;
        return null;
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

        auto start = resolveStart(box);
        if (start.error.length)
            return start.error;
        const long startIdx = start.index;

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

        return finishRestore(summary, box, startIdx, endIdx, force, toolCallId);
    }

    /++
    The REPL's /restore: the scope runs to the end of the history, so no
    trailing tool call has to be skipped, and the summary comes from the
    model rather than from a tool argument. The answer is the same JSON
    the tool path gives, or `error: ...`, or `nothing to collapse`.
    +/
    string restoreForRepl(ChatMessage[]* box, string delegate(const(string)) summarize)
    {
        if (box is null)
            return "error: restore requires access to the message list";
        auto start = resolveStart(box);
        if (start.error.length)
            return start.error;
        const long startIdx = start.index;

        auto m = *box;
        const long endIdx = cast(long) m.length;
        if (endIdx - startIdx <= 0)
            return "nothing to collapse";

        // The scope as the text the summarize call reads: one line per
        // message, and an empty content left out the way the reference
        // builds it.
        string[] lines;
        foreach (i; startIdx .. endIdx)
        {
            const content = m[i].getAllTextContent();
            if (content.length)
                lines ~= "[" ~ m[i].role ~ "] " ~ content;
        }
        string summary = lines.length ? summarize(lines.join("\n")) : null;
        if (!summary.length)
            summary = collapsedFallbackSummary;
        if (walkLength(summary) > maxSummaryLength)
            return format("error: summary exceeds %s character limit", maxSummaryLength);

        return finishRestore(summary, box, startIdx, endIdx, true, null);
    }

    /++
    What both restore paths share once the scope is known: size it, splice
    the recap in, keep the history entry and move the metrics.
    +/
    private string finishRestore(const(string) summary, ChatMessage[]* box,
        const long startIdx, const long endIdx, const bool force,
        const(string) toolCallId)
    {
        auto m = *box;
        const turnsCollapsed = endIdx - startIdx;
        size_t tokensBefore;
        foreach (i; startIdx .. endIdx)
            tokensBefore += countTokens(m[i].getAllTextContent());
        const tokensAfter = countTokens(summary);
        const savedNow = tokensBefore > tokensAfter ? tokensBefore - tokensAfter : 0;

        const label = explicitLabel.length ? explicitLabel : "investigation";
        ChatMessage recap;
        recap.role = "assistant";
        recap.content = ChatMessageContent(format(snapshotRecapPrefix ~ " %s]\n%s\n"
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
    Index of the first message the scope may collapse, or the error string
    saying why there is none. An explicit checkpoint keys off its
    tool_call_id marker and skips sibling results from the same batch, or
    off the message count /save pinned when the history has not moved
    since; otherwise the newest user message or restore boundary wins.
    +/
    private ScopeStart resolveStart(ChatMessage[]* box)
    {
        auto m = *box;
        if (explicitActive && explicitBeginSaved)
        {
            if (saveGeneration != generation || explicitBeginIndex > m.length)
                return ScopeStart(-1,
                    "error: checkpoint invalidated (context was modified). Use /unsave.");
            return ScopeStart(cast(long) explicitBeginIndex, null);
        }
        if (explicitActive && explicitBeginToolCallId.length)
        {
            foreach (i; 0 .. m.length)
            {
                if (m[i].toolCallId == explicitBeginToolCallId)
                {
                    while (i + 1 < m.length && m[i + 1].role == "tool")
                        ++i;
                    return ScopeStart(i + 1, null);
                }
            }
            return ScopeStart(-1,
                "error: explicit checkpoint marker was removed (likely by compaction). "
                ~ "Call `snapshot cancel` and try again.");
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
            return ScopeStart(-1,
                "error: no implicit checkpoint found (no user message in history)");
        return ScopeStart(boundary + 1, null);
    }

    /++
    Drop the active checkpoint. The JSON answer is the tool's; the REPL's
    /unsave reads `status` and `label` out of it the same way.
    +/
    string cancelCheckpoint()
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
        resp["explicit_label"] = explicitLabel.length ? JSONValue(explicitLabel) : JSONValue.init;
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

    /// Empties the set of tools that dirtied the current scope.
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
    import openai : ChatMessageFunctionCall, ChatMessageToolCall, assistantChatMessage,
        systemChatMessage, toolChatMessage, userChatMessage;

    // -preview=safer rejects &local at a non-scope parameter; the escape is
    // confined here exactly as boxAddressOf does in the loop.
    private ChatMessage[]* box(ref ChatMessage[] m) @trusted
    {
        return cast(ChatMessage[]*)&m;
    }

    /// One assistant turn issuing a single call, as the loop appends it.
    private ChatMessage callsOf(const(string) name, const(string) id)
    {
        auto m = assistantChatMessage("");
        m.toolCalls = [ChatMessageToolCall(id,
                ChatMessageFunctionCall(name, "{}"))];
        return m;
    }

    /// Every tool result still answers a call some assistant turn issued.
    private void assertNoOrphans(const(ChatMessage)[] msgs)
    {
        string[] defined;
        foreach (const m; msgs)
            foreach (tc; m.toolCalls)
                defined ~= tc.id;
        foreach (const m; msgs)
            if (m.role == "tool")
                assert(defined.canFind(m.toolCallId), "orphaned " ~ m.toolCallId);
    }

    @("save validation and the double-save refusal")
    unittest
    {
        auto snap = new SnapshotState;
        assert(snap.process(parseJSON(`{"action":"save"}`), null, "tc1")
                == "error: save requires a non-empty 'label' parameter");
        assert(snap.process(parseJSON(format(
                        `{"action":"save","label":"%s"}`, replicate("x", 101))),
                null, "tc1") == "error: label exceeds 100 character limit");
        auto ok = snap.process(parseJSON(`{"action":"save","label":"probe"}`),
            null, "tc1");
        assert(parseJSON(ok)["status"].str == "checkpoint_set");
        auto err = snap.process(parseJSON(`{"action":"save","label":"second"}`),
            null, "tc2");
        assert(err.startsWith("error: explicit checkpoint already active (label='probe')"));
        assert(snap.process(parseJSON(`{"action":"bogus"}`), null, "")
                == "error: invalid action 'bogus', expected one of: cancel, restore, save, status");
    }

    @("explicit restore collapses only from the save point")
    unittest
    {
        auto snap = new SnapshotState;
        ChatMessage[] msgs = [
            systemChatMessage("sys"), userChatMessage("first question"),
            callsOf("read_file", "tc_pre"),
            toolChatMessage("read_file", "pre-save content", "tc_pre"),
            callsOf("snapshot", "tc_save"),
        ];
        assert(snap.process(parseJSON(`{"action":"save","label":"auth"}`),
                box(msgs), "tc_save").length);
        msgs ~= toolChatMessage("snapshot", `{"status":"checkpoint_set"}`, "tc_save");
        msgs ~= callsOf("read_file", "tc_post");
        msgs ~= toolChatMessage("read_file", "post-save content", "tc_post");
        // The loop appends the turn that issued the restore before dispatching it.
        msgs ~= callsOf("snapshot", "tc_restore");

        auto resp = snap.process(
            parseJSON(`{"action":"restore","summary":"Auth uses JWT in jwt.py"}`),
            box(msgs), "tc_restore");
        assert(parseJSON(resp)["status"].str == "collapsed");
        // Everything written before the save marker survives the splice.
        assert(msgs[1].getAllTextContent() == "first question");
        bool keptPreSave;
        foreach (m; msgs)
            if (m.getAllTextContent().indexOf("pre-save content") >= 0)
                keptPreSave = true;
        assert(keptPreSave);
        // The restore's own turn is the tail, so its result lands after it.
        assert(msgs[$ - 1].role == "assistant"
            && msgs[$ - 1].toolCalls.length == 1
            && msgs[$ - 1].toolCalls[0].id == "tc_restore");
        assert(msgs[$ - 2].role == "assistant"
            && msgs[$ - 2].getAllTextContent().startsWith("[snapshot: auth]"));
        assert(msgs[$ - 2].toolCallId == ""); // strict providers reject it
        assertNoOrphans(msgs);
        assert(!snap.explicitActive);
    }

    @("dirty scope blocks restore unless forced")
    unittest
    {
        auto snap = new SnapshotState;
        ChatMessage[] msgs = [
            systemChatMessage("sys"), userChatMessage("q"),
            callsOf("write_file", "t0"), toolChatMessage("write_file", "r0", "t0"),
            callsOf("snapshot", "tc1"),
        ];
        snap.markDirty("write_file");
        assert(!readOnlyTools.canFind("write_file"));
        assert(readOnlyTools.canFind("read_file") && readOnlyTools.canFind("think"));
        auto blocked = snap.process(
            parseJSON(`{"action":"restore","summary":"s"}`), box(msgs), "tc1");
        assert(blocked.startsWith("error: scope is dirty (write_file)"));
        assert(blocked.indexOf("force=true") >= 0
            && blocked.indexOf("snapshot cancel") >= 0);
        auto st = parseJSON(snap.process(parseJSON(`{"action":"status"}`), null, ""));
        assert(st["stats"]["blocked"].integer == 1);
        assert(st["dirty"].boolean);

        auto forced = snap.process(parseJSON(
                `{"action":"restore","summary":"s","force":true}`), box(msgs), "tc1");
        assert(parseJSON(forced)["status"].str == "collapsed");
        st = parseJSON(snap.process(parseJSON(`{"action":"status"}`), null, ""));
        assert(st["stats"]["force_restores"].integer == 1);
        assert(!st["dirty"].boolean); // a restore clears the scope
    }

    @("implicit restore starts after the newest user message")
    unittest
    {
        auto snap = new SnapshotState;
        ChatMessage[] msgs = [
            systemChatMessage("sys"), userChatMessage("q1"),
            callsOf("read_file", "t1"), toolChatMessage("read_file", "r1", "t1"),
            callsOf("snapshot", "tc_r"),
        ];
        auto resp = snap.process(
            parseJSON(`{"action":"restore","summary":"done"}`), box(msgs), "tc_r");
        assert(parseJSON(resp)["status"].str == "collapsed");
        assert(parseJSON(resp)["turns_collapsed"].integer == 2);
        // Recap first, then the untouched turn that asked for the restore.
        assert(msgs.length == 4 && msgs[2].role == "assistant");
        assert(msgs[2].getAllTextContent().startsWith("[snapshot: investigation]"));
        assert(msgs[3].toolCalls[0].id == "tc_r");
        // The loop files the restore result, which becomes the next boundary.
        msgs ~= toolChatMessage("snapshot", resp, "tc_r");
        auto again = snap.process(
            parseJSON(`{"action":"restore","summary":"more"}`), box(msgs), "tc_r2");
        assert(parseJSON(again)["status"].str == "warning");
        assert(parseJSON(again)["message"].str.indexOf("empty") >= 0);
        assertNoOrphans(msgs);
    }

    @("implicit restore with no user message reports no checkpoint")
    unittest
    {
        auto snap = new SnapshotState;
        ChatMessage[] msgs = [systemChatMessage("sys")];
        assert(snap.process(parseJSON(`{"action":"restore","summary":"s"}`),
                box(msgs), "tc_r")
                == "error: no implicit checkpoint found (no user message in history)");
    }

    @("cancel reports and clears the checkpoint")
    unittest
    {
        auto snap = new SnapshotState;
        auto none = snap.process(parseJSON(`{"action":"cancel"}`), null, "");
        assert(parseJSON(none)["status"].str == "no_checkpoint");
        snap.process(parseJSON(`{"action":"save","label":"x"}`), null, "tc1");
        auto ok = snap.process(parseJSON(`{"action":"cancel"}`), null, "");
        assert(parseJSON(ok)["status"].str == "cleared");
        assert(!snap.explicitActive);
    }

    @("status reports the checkpoint, dirty tools and stats")
    unittest
    {
        auto snap = new SnapshotState;
        auto fresh = parseJSON(snap.process(parseJSON(`{"action":"status"}`), null, ""));
        assert(!fresh["explicit_active"].boolean && !fresh["dirty"].boolean);
        assert(fresh["history_count"].integer == 0);
        snap.process(parseJSON(`{"action":"save","label":"auth"}`), null, "tc1");
        snap.markDirty("edit_file");
        snap.markDirty("run_command");
        snap.markDirty("read_file"); // read-only never dirties
        auto st = parseJSON(snap.process(parseJSON(`{"action":"status"}`), null, ""));
        assert(st["explicit_active"].boolean && st["explicit_label"].str == "auth");
        assert(st["dirty"].boolean);
        assert(st["dirty_tools"].array.length == 2);
        assert(st["dirty_tools"].array[0].str == "edit_file");
        assert(st["stats"]["saves"].integer == 1);
    }

    @("prompt injection caches and honors the budget")
    unittest
    {
        auto snap = new SnapshotState;
        assert(snap.injectIntoPrompt() is null);
        ChatMessage[] msgs = [
            systemChatMessage("sys"), userChatMessage("q"),
            callsOf("read_file", "t"), toolChatMessage("read_file", "r", "t"),
        ];
        const fat = replicate("f", 3900); // display cap trims it to 1200 chars
        foreach (i; 0 .. 6)
        {
            msgs ~= userChatMessage(format("q%s", i));
            msgs ~= callsOf("read_file", format("t%s", i));
            msgs ~= toolChatMessage("read_file", "r", format("t%s", i));
            msgs ~= callsOf("snapshot", format("tc_r%s", i));
            const id = format("tc_r%s", i);
            const r = snap.process(parseJSON(format(
                    `{"action":"restore","summary":"%s"}`, fat)), box(msgs), id);
            assert(parseJSON(r)["status"].str == "collapsed", r);
            msgs ~= toolChatMessage("snapshot", r, id);
        }
        auto text = snap.injectIntoPrompt();
        assert(text !is null && text.startsWith(SnapshotState.historySentinel));
        assert(text == snap.injectIntoPrompt()); // cached
        // Budget 6000 chars, each line ~1220: only a few entries fit.
        // indexOf yields -1 once spent; a size_t would wrap that to a huge
        // index and spin forever.
        ptrdiff_t entryCount, at;
        while ((at = text.indexOf("- [", at)) >= 0)
        {
            ++entryCount;
            at += 3;
        }
        assert(entryCount > 0 && entryCount < 6);
    }
}
