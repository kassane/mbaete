/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.todo;

import std.algorithm : canFind;
import std.array : join;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON, toJSON;
import std.string : indexOf, startsWith, strip, toLower;
import std.utf : count;
import mbaete.session : cutValid;

/++
The todo tool: a session checklist kept outside the message history,
so request pruning never drops the model's plan. Matching is fuzzy in
a controlled way (exact, then prefix, then substring, each unique),
duplicates are skipped, and every action returns the full list.
+/

/// Items one session may hold.
enum maxItems = 50;
/// Longest task text, in code points like the reference.
enum maxItemText = 500;
/// Reason appended when a full list refuses an add.
enum listFullReason = "todo list full";
/// Actions the tool accepts; sorted, the invalid-action error lists them.
static immutable validActions = ["add", "clear", "done", "list", "remove"];

/// One checklist item.
struct TodoItem
{
    /// Task text.
    string text;
    /// Whether the item is checked off.
    bool done;
}

/// A failed item, as the response's errors entries carry it.
private struct TaskError
{
    string task;
    string reason;
}

/// A match result: an index into items, or the error explaining why not.
private struct Match
{
    long index = -1;
    string error;
}

/// Session state behind the todo tool.
class TodoState
{
    /// Checklist items, in order.
    TodoItem[] items;

    /// Handle one action: JSON with the current list, or `error: ...`.
    string process(const(JSONValue) args)
    {
        string action;
        string display = "''";
        auto va = argOf(args, "action");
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

        if (action == "list")
            return response("list");
        if (action == "clear")
        {
            items = null;
            return response("clear");
        }

        string[] tasks;
        if (auto err = readTasks(args, tasks))
            return err;

        // Validate per item before any batch touches the list.
        string[] validTasks;
        TaskError[] errors;
        foreach (task; tasks)
        {
            if (!task.length)
                errors ~= TaskError("", "empty or whitespace-only task");
            else if (task.count > maxItemText)
                errors ~= TaskError(cutValid(task, 80),
                    format("exceeds %s character limit", maxItemText));
            else
                validTasks ~= task;
        }
        if (!validTasks.length)
        {
            if (tasks.length == 1)
            {
                if (!tasks[0].length)
                    return format(
                        "error: '%s' requires a non-empty 'tasks' parameter",
                        action);
                return format(
                    "error: task text exceeds %s character limit, please shorten it",
                    maxItemText);
            }
            return format("error: all %s items failed — no valid tasks provided",
                tasks.length);
        }

        if (action == "add")
            return batchAdd(validTasks, errors);
        if (action == "done")
            return batchDone(validTasks, errors);
        return batchRemove(validTasks, errors);
    }

    /// tasks (or the legacy task alias) as a stripped list, or an error.
    private string readTasks(const(JSONValue) args, out string[] tasks)
    {
        auto vt = argOf(args, "tasks");
        auto vk = argOf(args, "task");
        if (vt !is null && vk !is null)
        {
            string[] both, legacy;
            coerceList(*vt, both);
            coerceList(*vk, legacy);
            if (both != legacy)
                return "error: provide either 'tasks' or legacy alias 'task', "
                    ~ "not conflicting values";
        }
        if (vt is null && vk is null)
            return "error: action requires a 'tasks' parameter";
        coerceList(*(vt !is null ? vt : vk), tasks);
        if (!tasks.length)
            return "error: 'tasks' must not be empty";
        return null;
    }

    private string batchAdd(const(string)[] newTasks, TaskError[] errors)
    {
        string[] skipped;
        long added;
        bool[string] keys;
        foreach (item; items)
            keys[item.text.toLower] = true;
        foreach (task; newTasks)
        {
            const key = task.toLower;
            if (key in keys)
            {
                skipped ~= task;
                continue;
            }
            if (items.length >= maxItems)
            {
                errors ~= TaskError(cutValid(task, 80), listFullReason);
                continue;
            }
            items ~= TodoItem(task);
            keys[key] = true;
            ++added;
        }
        if (added + skipped.length == 0 && errors.length)
        {
            bool allFull = true;
            foreach (e; errors)
                if (e.reason != listFullReason)
                {
                    allFull = false;
                    break;
                }
            if (allFull)
                return format("error: todo list full (%s items max per session)",
                    maxItems);
            return allFailed(errors, newTasks);
        }
        return response("add", skipped, errors);
    }

    private string batchDone(const(string)[] tasks, TaskError[] errors)
    {
        long done;
        foreach (task; tasks)
        {
            const hit = matchItem(task, true);
            if (hit.error.length)
            {
                errors ~= TaskError(task, reasonOf(hit.error));
                continue;
            }
            if (!items[hit.index].done)
            {
                items[hit.index].done = true;
                ++done;
            }
            ++done;
        }
        if (done == 0 && errors.length)
            return allFailed(errors, tasks);
        return response("done", null, errors);
    }

    private string batchRemove(const(string)[] tasks, TaskError[] errors)
    {
        long removed;
        foreach (task; tasks)
        {
            const hit = matchItem(task, true);
            if (hit.error.length)
            {
                errors ~= TaskError(task, reasonOf(hit.error));
                continue;
            }
            items = items[0 .. hit.index] ~ items[hit.index + 1 .. $];
            ++removed;
        }
        if (removed == 0 && errors.length)
            return allFailed(errors, tasks);
        return response("remove", null, errors);
    }

    /// Find a matching item: exact, then prefix, then substring, each
    /// needing a unique hit; ambiguity lists the first five candidates.
    private Match matchItem(const(string) task, const bool includeDone) const
    {
        const lower = task.toLower;
        long[] exact, prefix, sub;
        foreach (i, item; items)
        {
            if (!includeDone && item.done)
                continue;
            const text = item.text.toLower;
            if (text == lower)
                exact ~= i;
            if (text.startsWith(lower))
                prefix ~= i;
            if (text.indexOf(lower) >= 0)
                sub ~= i;
        }
        if (exact.length == 1)
            return Match(exact[0]);
        if (prefix.length == 1)
            return Match(prefix[0]);
        if (sub.length == 1)
            return Match(sub[0]);
        const ambiguous = exact.length ? exact : prefix.length ? prefix : sub;
        if (!ambiguous.length)
            return Match(-1, format("error: no task matching '%s'", task));
        string[] texts;
        foreach (i; ambiguous[0 .. ambiguous.length > 5 ? 5 : ambiguous.length])
            texts ~= "'" ~ items[i].text ~ "'";
        return Match(-1, format(
                "error: '%s' matches multiple items — be more specific: %s",
                task, join(texts, "; ")));
    }

    /// The response every action returns: full list plus counts.
    private string response(const(string) action,
        const(string)[] skipped = null, const(TaskError[]) errors = null)
    {
        JSONValue resp;
        resp["action"] = action;
        resp["total"] = items.length;
        long remaining;
        JSONValue[] list;
        foreach (item; items)
        {
            if (!item.done)
                ++remaining;
            JSONValue entry;
            entry["task"] = item.text;
            entry["done"] = item.done;
            list ~= entry;
        }
        resp["remaining"] = remaining;
        JSONValue arr;
        arr.array = list;
        resp["items"] = arr;
        if (skipped.length)
        {
            JSONValue[] raw;
            foreach (task; skipped)
                raw ~= JSONValue(task);
            JSONValue list_;
            list_.array = raw;
            resp["skipped"] = list_;
        }
        if (errors.length)
        {
            JSONValue[] raw;
            foreach (e; errors)
            {
                JSONValue entry;
                entry["task"] = e.task;
                entry["reason"] = e.reason;
                raw ~= entry;
            }
            JSONValue list_;
            list_.array = raw;
            resp["errors"] = list_;
        }
        return resp.toJSON();
    }
}

/// Every item failed: one task names the reason, many lead with the first.
private string allFailed(const(TaskError[]) errors, const(string)[] tasks)
{
    if (tasks.length == 1)
        return "error: " ~ errors[0].reason;
    return format("error: all %s items failed — %s", errors.length, errors[0].reason);
}

/// A match error as an errors-entry reason: the prefix, dropped.
private string reasonOf(const(string) error)
{
    enum prefix = "error: ";
    return error.startsWith(prefix) ? error[prefix.length .. $] : error;
}

/// tasks coerced from a string, an array, or anything else: strings
/// strip, a JSON-encoded array inside a string unwraps, non-string
/// elements render as JSON (the reference uses Python's str()).
private void coerceList(const(JSONValue) raw, out string[] items)
{
    if (raw.type == JSONType.string)
    {
        const stripped = raw.str.strip;
        if (stripped.startsWith("["))
        {
            try
            {
                auto parsed = parseJSON(stripped);
                if (parsed.type == JSONType.array)
                {
                    foreach (e; parsed.array)
                        items ~= e.type == JSONType.string
                            ? e.str.strip : e.toJSON;
                    return;
                }
            }
            catch (Exception)
            {
            }
        }
        items ~= stripped;
    }
    else if (raw.type == JSONType.array)
    {
        foreach (e; raw.array)
            items ~= e.type == JSONType.string ? e.str.strip : e.toJSON;
    }
    else
        items ~= raw.toJSON.strip;
}

/// Pointer to a key's value, or null when the key is absent.
private const(JSONValue)* argOf(const(JSONValue) args, const(string) key)
{
    if (args.type != JSONType.object)
        return null;
    auto map = args.object;
    return key in map;
}

version (unittest)
{
    import std.algorithm : canFind;
    import std.array : replicate;
    import std.conv : to;

    @("todo adds, lists, completes and removes items")
    unittest
    {
        auto todo = new TodoState;
        auto added = parseJSON(todo.process(parseJSON(
                `{"action":"add","tasks":["write code","run tests"]}`)));
        assert(added["total"].integer == 2);
        assert(added["remaining"].integer == 2);
        assert(added["items"][0]["task"].str == "write code");
        assert(!added["items"][0]["done"].boolean);

        // duplicates are skipped whatever their case
        auto dupe = parseJSON(todo.process(parseJSON(
                `{"action":"add","tasks":["WRITE CODE"]}`)));
        assert(dupe["total"].integer == 2);
        assert(dupe["skipped"].array.length == 1);

        auto done = parseJSON(todo.process(parseJSON(`{"action":"done","tasks":"run"}`)));
        assert(done["remaining"].integer == 1);
        assert(done["items"][1]["done"].boolean);

        auto removed = parseJSON(todo.process(parseJSON(
                `{"action":"remove","tasks":["write code"]}`)));
        assert(removed["total"].integer == 1);

        auto cleared = parseJSON(todo.process(parseJSON(`{"action":"clear"}`)));
        assert(cleared["total"].integer == 0);

        auto listed = parseJSON(todo.process(parseJSON(`{"action":"list"}`)));
        assert(listed["total"].integer == 0);
    }

    @("todo matches fuzzily and reports misses")
    unittest
    {
        auto todo = new TodoState;
        todo.process(parseJSON(`{"action":"add","tasks":["alpha","alpine"]}`));
        const miss = todo.process(parseJSON(`{"action":"done","tasks":"gamma"}`));
        assert(miss == "error: no task matching 'gamma'");
        auto clash = todo.process(parseJSON(`{"action":"done","tasks":"al"}`));
        assert(clash.canFind("matches multiple items"));
        assert(clash.canFind("'alpha'; 'alpine'"));
        auto one = parseJSON(todo.process(parseJSON(`{"action":"done","tasks":"alpine"}`)));
        assert(one["remaining"].integer == 1);
        // the legacy task alias behaves like tasks
        auto legacy = parseJSON(todo.process(parseJSON(
                `{"action":"add","task":"gamma"}`)));
        assert(legacy["total"].integer == 3);
    }

    @("todo rejects bad actions and bad tasks")
    unittest
    {
        auto todo = new TodoState;
        assert(todo.process(parseJSON(`{"action":"jump"}`))
                == "error: invalid action 'jump', expected one of: "
                ~ "add, clear, done, list, remove");
        assert(todo.process(parseJSON(`{"action":"add"}`))
                == "error: action requires a 'tasks' parameter");
        assert(todo.process(parseJSON(`{"action":"add","tasks":[]}`))
                == "error: 'tasks' must not be empty");
        assert(todo.process(parseJSON(`{"action":"add","tasks":["a"],"task":["b"]}`))
                .canFind("not conflicting values"));
        assert(todo.process(parseJSON(`{"action":"add","tasks":[""]}`))
                == "error: 'add' requires a non-empty 'tasks' parameter");

        const over = todo.process(parseJSON(`{"action":"add","tasks":["`
                ~ "x".replicate(maxItemText + 1) ~ `"]}`));
        assert(over == "error: task text exceeds 500 character limit, please shorten it");

        // an empty add leaves the list untouched but valid adds still land
        auto ok = parseJSON(todo.process(parseJSON(
                `{"action":"add","tasks":["keep"]}`)));
        assert(ok["total"].integer == 1);
    }

    @("todo caps the list and unwraps JSON-encoded task strings")
    unittest
    {
        auto todo = new TodoState;
        string[] many;
        foreach (i; 0 .. maxItems)
            many ~= "task-" ~ i.to!string;
        const raw = `["` ~ join(many, `","`) ~ `"]`;
        auto fill = parseJSON(todo.process(
                parseJSON(`{"action":"add","tasks":` ~ raw ~ `}`)));
        assert(fill["total"].integer == maxItems);

        const full = todo.process(parseJSON(`{"action":"add","tasks":["one more"]}`));
        assert(full == "error: todo list full (50 items max per session)");

        // LLMs sometimes JSON-encode the array as a string
        auto wrapped = new TodoState;
        auto unwrapped = parseJSON(wrapped.process(parseJSON(
                `{"action":"add","tasks":"[\"a\", \"b\"]"}`)));
        assert(unwrapped["total"].integer == 2);
    }
}
