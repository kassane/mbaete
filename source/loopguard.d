/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.loopguard;

/++
Repeat-loop guard for tool calls: the third identical (tool, canonical
arguments) pair inside the sliding window is answered with an error
result instead of dispatched, so a model looping on one invocation gets
told to change approach. One guard lives per user request. Mutating
calls evict prior read-only entries, so a verify read after an edit is
never flagged. Thinking and todo tools are exempt once they land.
+/

import std.algorithm.searching : canFind;
import std.algorithm.sorting : sort;
import std.array : join;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;

/// Entries kept per user request.
enum windowSize = 6;
/// Identical calls allowed; the next one trips the guard.
enum repeatThreshold = 3;
/// Filesystem-writing tools; they evict read-only entries from the window.
static immutable mutatingTools = [
    "write_file", "edit_file", "delete_file",
    "run_command", "run_shell_command", "run_python",
];

private struct Entry
{
    string name;
    string args;
    bool readOnly;
}

/// Outcome of one inspection: a suppressed call carries the error text the
/// model sees as its tool result; count is identical calls seen so far.
struct GuardVerdict
{
    /// The call should not run; `reason` becomes its tool result.
    bool suppress;
    /// Error text handed to the model when suppressed.
    string reason;
    /// Identical calls seen so far, including this one.
    uint count;
}

/++
Suppresses repeated identical calls within one user request: the third
 sighting of the same tool and canonical arguments comes back as an
error result instead of running. Mutating calls evict the read-only
entries sharing their arguments, so a read followed by a write does not
trip the guard.
+/
struct LoopGuard
{
    private Entry[] recent;

    /++
    Record a call and decide whether to run it. Identical means same tool
    name and same canonical argument JSON, so key order and whitespace
    differences do not slip past the guard.
    +/
    GuardVerdict inspect(const(string) name, const(string) argsJson, const bool mutating)
    {
        auto canonical = canonicalArgs(argsJson);
        if (mutating)
        {
            Entry[] kept;
            foreach (entry; recent)
                if (!entry.readOnly)
                    kept ~= entry;
            recent = kept;
        }

        uint seen;
        foreach (entry; recent)
            if (entry.name == name && entry.args == canonical)
                ++seen;
        if (seen >= repeatThreshold - 1)
        {
            auto count = seen + 1;
            return GuardVerdict(true,
                format("error: repeat-loop guard tripped: %s was called with "
                    ~ "identical arguments %s times. Try a different approach.",
                    name, count), count);
        }

        recent ~= Entry(name.idup, canonical, !mutating);
        while (recent.length > windowSize)
            recent = recent[1 .. $];
        return GuardVerdict(false, "", seen + 1);
    }

    /// Forget the window for the next user request.
    void reset()
    {
        recent = null;
    }
}

/// Whether a call changes state, for the window's purposes.
bool isMutatingTool(const(string) name)
{
    return mutatingTools.canFind(name);
}

/// Arguments compared canonically: objects recurse with sorted keys;
/// unparseable text compares raw.
string canonicalArgs(const(string) raw)
{
    if (!raw.length)
        return "";
    JSONValue value;
    try
        value = parseJSON(raw);
    catch (Exception)
        return raw;
    return canonicalize(value);
}

private string canonicalize(const(JSONValue) value)
{
    switch (value.type)
    {
    case JSONType.object:
        auto obj = value.object;
        auto keys = obj.keys;
        sort(keys);
        string[] parts;
        foreach (key; keys)
            parts ~= JSONValue(key).toString ~ ":" ~ canonicalize(obj[key]);
        return "{" ~ join(parts, ",") ~ "}";
    case JSONType.array:
        string[] parts;
        foreach (element; value.array)
            parts ~= canonicalize(element);
        return "[" ~ join(parts, ",") ~ "]";
    default:
        return value.toString;
    }
}

version (unittest)
{
    import std.string : indexOf;

    @("guard trips on the third identical call")
    unittest
    {
        LoopGuard guard;
        const first = guard.inspect("read_file", `{"path":"a"}`, false);
        const second = guard.inspect("read_file", `{"path": "a"}`, false);
        auto third = guard.inspect("read_file", `{"path":"a"}`, false);
        assert(!first.suppress && first.count == 1);
        assert(!second.suppress && second.count == 2);
        assert(third.suppress && third.count == 3);
        assert(third.reason.indexOf("identical") >= 0);
    }

    @("guard canonicalizes argument key order")
    unittest
    {
        LoopGuard guard;
        assert(!guard.inspect("read_file", `{"a":1,"b":2}`, false).suppress);
        assert(!guard.inspect("read_file", `{"b":2,"a":1}`, false).suppress);
        assert(guard.inspect("read_file", `{"a":1,"b":2}`, false).suppress);
        assert(canonicalArgs("not json") == "not json");
        assert(canonicalArgs("") == "");
    }

    @("mutating calls evict read-only entries")
    unittest
    {
        assert(isMutatingTool("write_file") && isMutatingTool("edit_file")
                && isMutatingTool("delete_file"));
        assert(!isMutatingTool("read_file") && !isMutatingTool("grep"));

        LoopGuard guard;
        assert(!guard.inspect("read_file", `{"p":1}`, false).suppress);
        assert(!guard.inspect("read_file", `{"p":1}`, false).suppress);
        assert(!guard.inspect("write_file", `{"p":1}`, true).suppress);
        // the two reads are gone; this one counts as the first again
        const after = guard.inspect("read_file", `{"p":1}`, false);
        assert(!after.suppress && after.count == 1);
    }

    @("guard window evicts the oldest entries")
    unittest
    {
        auto distinct = [
            `{"n":1}`, `{"n":2}`, `{"n":3}`, `{"n":4}`, `{"n":5}`, `{"n":6}`
        ];
        LoopGuard guard;
        foreach (args; distinct)
            assert(!guard.inspect("read_file", args, false).suppress);
        // the oldest entry fell out, so its repeats start counting fresh
        assert(!guard.inspect("read_file", distinct[0], false).suppress);
        assert(!guard.inspect("read_file", distinct[0], false).suppress);
        assert(guard.inspect("read_file", distinct[0], false).suppress);

        guard.reset();
        assert(!guard.inspect("read_file", distinct[0], false).suppress);
    }
}
