/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.thinking;

import std.algorithm : canFind, sort, uniq;
import std.array : array;
import std.conv : to;
import std.format : format;
import std.json : JSONType, JSONValue, toJSON;
import std.string : indexOf, startsWith, strip;
import std.typecons : Nullable;
import std.utf : count;
import mbaete.session : cutValid;

/++
The think tool: numbered scratchpad steps with revisions and branches,
held outside the message history so request pruning never drops them.
Mode is inferred from the fields that arrive, incompatible fields are
stripped before validation, and a repeated validation error falls back
to one minimal thought so a model stuck in a loop gets unstuck.
+/

/// Stored thought cap in bytes; the reference counts code points, but
/// the text is stored and never echoed, so the byte bound is the point.
enum maxThoughtLength = 10_000;
/// Recorded steps before the tool refuses further calls.
enum maxHistory = 200;
/// Distinct branch labels one session may open.
enum maxBranches = 20;
/// Longest branch label, in code points like the reference.
enum maxBranchIdLength = 50;
/// total_thoughts on the first call when none arrives.
enum defaultTotalThoughts = 3;

/// What a step does; `fresh` maps to the reference's "new".
enum ThoughtMode
{
    fresh,
    revision,
    branch,
}

/// One recorded step; 0/empty mark fields the step did not carry.
struct ThoughtEntry
{
    /// The step text.
    string thought;
    /// 1-based step index.
    long thoughtNumber;
    /// Claimed step total, 0 when unset.
    long totalThoughts;
    /// Whether the model plans another step.
    bool nextThoughtNeeded;
    /// Set when this step revises an earlier one.
    bool isRevision;
    /// Step this revision replaces.
    long revisesThought;
    /// Step this branch forks from.
    long branchFromThought;
    /// Branch label.
    string branchId;
}

/// Parsed think arguments; absent options stay unset.
private struct ThoughtArgs
{
    string thought;
    ThoughtMode mode;
    Nullable!long thoughtNumber;
    Nullable!long totalThoughts;
    Nullable!bool nextThoughtNeeded;
    Nullable!long revisesThought;
    Nullable!long branchFromThought;
    Nullable!string branchId;
}

/// Session state behind the think tool.
class ThinkingState
{
    /// Recorded steps, oldest first.
    ThoughtEntry[] history;
    /// Branch labels in insertion order; the steps live in history.
    string[] branchIds;
    /// Previous raw error, for the one-shot minimal retry.
    string lastError;

    /// Validate and record a step: a JSON summary, or `error: ...`.
    string process(const(JSONValue) args)
    {
        if (history.length >= maxHistory)
            return format("error: thinking history full (%s steps max)", maxHistory);

        ThoughtArgs a;
        // Type errors return here: the reference raises them out of
        // process, so they never reach the correction loop below.
        if (auto err = parseThought(args, a))
            return err;

        auto mode = a.mode;
        if (mode != ThoughtMode.fresh && history.length == 0)
            mode = ThoughtMode.fresh; // nothing to revise or branch from

        auto result = validateAndRecord(a, mode);
        if (!result.startsWith("error:"))
        {
            lastError = null;
            return result;
        }
        if (lastError == result)
        {
            lastError = null;
            ThoughtArgs minimal;
            minimal.thought = a.thought;
            return validateAndRecord(minimal, ThoughtMode.fresh);
        }
        lastError = result;
        return addCorrection(result);
    }

    /// Fields read the way the reference reads them; absent or null
    /// options stay unset, present ones must carry the right type.
    private string parseThought(const(JSONValue) args, ref ThoughtArgs a)
    {
        const vt = argOf(args, "thought");
        if (vt !is null)
        {
            if (vt.type != JSONType.string)
                return "error: thought must be a string";
            a.thought = vt.str;
        }
        if (auto err = optLong(args, "thought_number", a.thoughtNumber))
            return err;
        if (auto err = optLong(args, "total_thoughts", a.totalThoughts))
            return err;
        if (auto err = optBool(args, "next_thought_needed", a.nextThoughtNeeded))
            return err;
        a.mode = inferMode(args);
        if (auto err = optLong(args, "revises_thought", a.revisesThought))
            return err;
        if (auto err = optLong(args, "branch_from_thought", a.branchFromThought))
            return err;
        const vb = argOf(args, "branch_id");
        if (vb !is null && vb.type != JSONType.null_)
        {
            if (vb.type != JSONType.string)
                return "error: branch_id must be a string";
            a.branchId = vb.str;
        }
        return null;
    }

    /// Core validation and recording; JSON on success, error string on failure.
    private string validateAndRecord(const(ThoughtArgs) a, const ThoughtMode mode)
    {
        const thought = cutValid(a.thought, maxThoughtLength);

        const thoughtNumber = a.thoughtNumber.isNull
            ? history.length + 1 : a.thoughtNumber.get;
        long totalThoughts;
        if (!a.totalThoughts.isNull)
            totalThoughts = a.totalThoughts.get;
        else if (history.length)
            totalThoughts = history[$ - 1].totalThoughts;
        else
            totalThoughts = defaultTotalThoughts;
        const nextThoughtNeeded = a.nextThoughtNeeded.isNull
            ? true : a.nextThoughtNeeded.get;
        const isRevision = mode == ThoughtMode.revision;

        // Only fields the mode kept can reach the checks below; the
        // others were stripped with the mode.
        const hasRevises = isRevision && !a.revisesThought.isNull;
        const revisesThought = hasRevises ? a.revisesThought.get : 0;
        const hasBranchFrom = mode == ThoughtMode.branch
            && !a.branchFromThought.isNull;
        const branchFromThought = hasBranchFrom ? a.branchFromThought.get : 0;
        const hasBranchId = mode == ThoughtMode.branch && !a.branchId.isNull;
        string branchId = hasBranchId ? a.branchId.get : "";

        long[] recorded;
        foreach (entry; history)
            recorded ~= entry.thoughtNumber;

        if (isRevision && !hasRevises)
            return "error: revision mode requires revises_thought";
        if (hasRevises && !recorded.canFind(revisesThought))
            return format("error: revises_thought=%s not found in history",
                revisesThought);
        if (hasBranchFrom && !hasBranchId)
            return "error: branch mode requires branch_id";
        if (hasBranchId && !hasBranchFrom)
            return "error: branch mode requires branch_from_thought";
        if (hasBranchId)
        {
            branchId = branchId.strip;
            if (!branchId.length)
                return "error: branch_id must not be blank";
            if (branchId.count > maxBranchIdLength)
                return format("error: branch_id exceeds %s character limit",
                    maxBranchIdLength);
        }
        if (hasBranchFrom)
        {
            if (!recorded.canFind(branchFromThought))
                return format(
                    "error: branch_from_thought=%s not found in history",
                    branchFromThought);
            if (!branchIds.canFind(branchId) && branchIds.length >= maxBranches)
                return format("error: too many branches (%s max)", maxBranches);
        }

        if (thoughtNumber > totalThoughts)
            totalThoughts = thoughtNumber;

        history ~= ThoughtEntry(thought, thoughtNumber, totalThoughts,
            nextThoughtNeeded, isRevision, revisesThought,
            branchFromThought, branchId);
        if (hasBranchId && !branchIds.canFind(branchId))
            branchIds ~= branchId;

        JSONValue response;
        response["thought_number"] = thoughtNumber;
        response["total_thoughts"] = totalThoughts;
        response["next_thought_needed"] = nextThoughtNeeded;
        JSONValue[] labels;
        foreach (id; branchIds)
            labels ~= JSONValue(id);
        JSONValue branches;
        branches.array = labels;
        response["branches"] = branches;
        response["history_length"] = cast(long) history.length;
        return response.toJSON();
    }

    /// Append the corrective hint the reference adds to a validation error.
    private string addCorrection(const(string) error) const
    {
        long[] valid;
        foreach (entry; history)
            valid ~= entry.thoughtNumber;
        valid = valid.sort.uniq.array;
        const shown = format("%s", valid);
        if (error.indexOf("revises_thought") >= 0 && error.indexOf("not found") >= 0)
        {
            if (valid.length)
                return format(
                    "%s; valid thought numbers: %s. "
                        ~ "Omit revises_thought for a normal thought, "
                        ~ "or use revises_thought=%s",
                    error, shown, valid[$ - 1]);
            return error
                ~ "; no thoughts recorded yet. Omit revises_thought for a normal thought";
        }
        if (error.indexOf("revision mode requires revises_thought") >= 0)
        {
            if (valid.length)
                return format(
                    "%s; valid thought numbers: %s. "
                        ~ "Use mode=\"revision\" with revises_thought=%s, "
                        ~ "or omit mode for a normal thought",
                    error, shown, valid[$ - 1]);
            return error ~ "; no thoughts recorded yet. Omit mode for a normal thought";
        }
        if (error.indexOf("branch_from_thought") >= 0 && error.indexOf("not found") >= 0)
        {
            if (valid.length)
                return format("%s; valid thought numbers: %s. "
                    ~ "Use branch_from_thought=%s", error, shown, valid[$ - 1]);
            return error ~ "; no thoughts recorded yet";
        }
        if (error.indexOf("branch mode requires") >= 0)
            return error
                ~ ". Both branch_from_thought and branch_id must be set together";
        return error;
    }
}

/// The mode the fields ask for, before the empty-history downgrade.
private ThoughtMode inferMode(const(JSONValue) args)
{
    const vm = argOf(args, "mode");
    if (vm !is null && vm.type != JSONType.null_)
    {
        if (vm.type == JSONType.string)
        {
            if (vm.str == "revision")
                return ThoughtMode.revision;
            if (vm.str == "branch")
                return ThoughtMode.branch;
        }
        // Unknown or non-string: stray fields must not drive validation.
        return ThoughtMode.fresh;
    }
    const vis = argOf(args, "is_revision");
    if (vis !is null && vis.type == JSONType.true_)
        return ThoughtMode.revision;
    if (vis !is null && vis.type == JSONType.false_)
        return ThoughtMode.fresh;
    if (argOf(args, "branch_from_thought") !is null
        || argOf(args, "branch_id") !is null)
        return ThoughtMode.branch;
    if (argOf(args, "revises_thought") !is null)
        return ThoughtMode.revision;
    return ThoughtMode.fresh;
}

/// Pointer to a key's value, or null when the key is absent.
private const(JSONValue)* argOf(const(JSONValue) args, const(string) key)
{
    if (args.type != JSONType.object)
        return null;
    auto map = args.object;
    return key in map;
}

/// Optional integer; absent or null stays unset, anything else coerces
/// with the same rules the file tools use.
private string optLong(const(JSONValue) args, const(string) key,
    ref Nullable!long dst)
{
    auto v = argOf(args, key);
    if (v is null || v.type == JSONType.null_)
        return null;
    auto n = 0L;
    if (auto err = coerceInt(*v, key, n))
        return err;
    dst = n;
    return null;
}

/// Optional boolean; absent or null stays unset, anything else must be one.
private string optBool(const(JSONValue) args, const(string) key,
    ref Nullable!bool dst)
{
    const v = argOf(args, key);
    if (v is null || v.type == JSONType.null_)
        return null;
    if (v.type != JSONType.true_ && v.type != JSONType.false_)
        return format("error: %s must be a boolean", key);
    dst = v.type == JSONType.true_;
    return null;
}

/// Integer coercion mirroring tools.d: integers pass, integral floats
/// truncate, numeric strings parse, booleans get their own complaint.
private string coerceInt(const(JSONValue) v, const(string) name, ref long value)
{
    switch (v.type)
    {
    case JSONType.integer:
        value = v.integer;
        return null;
    case JSONType.uinteger:
        value = v.uinteger > long.max ? long.max : cast(long) v.uinteger;
        return null;
    case JSONType.float_:
        if (v.floating != v.floating || v.floating > long.max
            || v.floating < long.min || v.floating != cast(long) v.floating)
            return format("error: %s must be an integer", name);
        value = cast(long) v.floating;
        return null;
    case JSONType.string:
        try
        {
            value = to!long(v.str);
            return null;
        }
        catch (Exception)
            return format("error: %s must be an integer", name);
    case JSONType.true_:
    case JSONType.false_:
        return format("error: %s must be an integer, not a boolean", name);
    default:
        return format("error: %s must be an integer", name);
    }
}

version (unittest)
{
    import std.algorithm : canFind;
    import std.json : parseJSON;
    import std.string : startsWith;

    @("think numbers steps and carries the totals")
    unittest
    {
        auto state = new ThinkingState;
        auto first = parseJSON(state.process(parseJSON(`{"thought":"plan"}`)));
        assert(first["thought_number"].integer == 1);
        assert(first["total_thoughts"].integer == 3);
        assert(first["next_thought_needed"].boolean);
        assert(first["history_length"].integer == 1);
        assert(first["branches"].array.length == 0);

        auto second = parseJSON(state.process(
                parseJSON(`{"thought":"build","thought_number":2}`)));
        assert(second["thought_number"].integer == 2);
        assert(second["total_thoughts"].integer == 3); // carried forward
        assert(second["history_length"].integer == 2);

        // thought_number past total_thoughts widens the total
        auto third = parseJSON(state.process(
                parseJSON(`{"thought":"ship","thought_number":5}`)));
        assert(third["total_thoughts"].integer == 5);
    }

    @("think revisions validate against history and correct errors")
    unittest
    {
        auto state = new ThinkingState;
        state.process(parseJSON(`{"thought":"one"}`));
        auto bad = state.process(parseJSON(
                `{"thought":"fix","is_revision":true,"revises_thought":9}`));
        assert(bad.startsWith("error: revises_thought=9 not found in history"));
        assert(bad.canFind("valid thought numbers: [1]"));
        assert(bad.canFind("revises_thought=1"));

        // the same error again falls back to one minimal thought
        auto retry = parseJSON(state.process(parseJSON(
                `{"thought":"fix","is_revision":true,"revises_thought":9}`)));
        assert(retry["history_length"].integer == 2);
        assert(retry["thought_number"].integer == 2);

        // a good reference records as a revision
        auto ok = parseJSON(state.process(parseJSON(
                `{"thought":"fixed","mode":"revision","revises_thought":1}`)));
        assert(ok["history_length"].integer == 3);

        // a revision with no history downgrades to a plain step
        auto fresh = new ThinkingState;
        auto downgraded = parseJSON(fresh.process(parseJSON(
                `{"thought":"solo","is_revision":true}`)));
        assert(downgraded["history_length"].integer == 1);
    }

    @("think infers modes from stray fields and tracks branches")
    unittest
    {
        auto state = new ThinkingState;
        // explicit false wins over stray branch fields (template payload)
        auto plain = parseJSON(state.process(parseJSON(
                `{"thought":"a","is_revision":false,"revises_thought":1,`
                ~ `"branch_id":"x"}`)));
        assert(plain["history_length"].integer == 1);
        assert(plain["branches"].array.length == 0); // stripped with the mode

        auto branch = parseJSON(state.process(parseJSON(
                `{"thought":"b","branch_from_thought":1,"branch_id":"approach-b"}`)));
        assert(branch["branches"].array.length == 1);
        assert(branch["branches"][0].str == "approach-b");

        // a missing partner names both fields
        auto pair = state.process(parseJSON(
                `{"thought":"c","branch_from_thought":1}`));
        assert(pair.canFind("error: branch mode requires branch_id"));
        assert(pair.canFind("Both branch_from_thought and branch_id must be set together"));

        // unknown mode values fall back to new
        auto junk = parseJSON(state.process(parseJSON(
                `{"thought":"d","mode":"sideways"}`)));
        assert(junk["history_length"].integer == 3); // the failed pair did not record
    }

    @("think refuses once history is full")
    unittest
    {
        auto state = new ThinkingState;
        foreach (i; 0 .. maxHistory)
            state.process(parseJSON(`{"thought":"x"}`));
        const full = state.process(parseJSON(`{"thought":"y"}`));
        assert(full == "error: thinking history full (200 steps max)");
    }

    @("think rejects mistyped fields before any recording")
    unittest
    {
        auto state = new ThinkingState;
        assert(state.process(parseJSON(`{"thought":5}`))
                == "error: thought must be a string");
        assert(state.process(parseJSON(`{"thought":"x","thought_number":true}`))
                == "error: thought_number must be an integer, not a boolean");
        assert(state.process(parseJSON(`{"thought":"x","branch_id":7}`))
                == "error: branch_id must be a string");
        assert(state.process(parseJSON(`{"thought":"x","next_thought_needed":"yes"}`))
                == "error: next_thought_needed must be a boolean");
        auto ok = parseJSON(state.process(parseJSON(`{"thought":"x"}`)));
        assert(ok["history_length"].integer == 1);
    }
}
