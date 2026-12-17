/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.completer;

/++
What the prompt offers when Tab is pressed.

Candidates come from what already exists: the command registry the
prompt dispatches from, the skill catalog the session discovered, the
model catalog a listing already fetched, and the commands directory a
`!` name resolves in. Anything a completion would promise but the port
does not do -- the path arguments, the `@file` mentions -- is left
alone rather than suggested.
+/

import std.algorithm : canFind, sort, startsWith;
import std.string : toLower;

import mbaete.customcmd : discoverCommands;
import mbaete.input : inputCommands;
import mbaete.provider : reasoningLevels;
import mbaete.skills : SkillInfo, findSkillPrefix;

/// What one candidate would put in the line.
struct Completion
{
    size_t back; /// how far before the cursor the replacement begins
    string text; /// what takes the place of [cursor - back .. cursor)
    string display; /// beside it in the list: what it is, may be empty
}

/++
Candidates for the text typed up to the cursor, in the order the
reference tries them: a line opening with `/` completes its command, a
line opening with `!` completes the name behind it while no space has
been typed, and once a space has settled the name the argument's own
type completes next -- model ids through `modelCandidates`, which must
stay cheap and network-free, and the reasoning levels -- then a
`$skill` mention at the end. The command, bang and skill lists come
back sorted, so their order does not depend on how a table is walked;
the argument lists keep the order their source gives them, since that
order carries meaning.
+/
Completion[] completions(const(char)[] before, const(SkillInfo[string]) catalog,
    string[] delegate() modelCandidates = null)
{
    if (before.length && before[0] == '/')
    {
        const string text = before.idup;
        size_t cut = text.length;
        foreach (i, const c; text)
            if (c == ' ' || c == '\t')
            {
                cut = i;
                break;
            }
        if (cut == text.length) // no space yet: the name is still open
        {
            const prefix = text.toLower;
            Completion[] options;
            foreach (const name; inputCommands.keys)
                if (name.startsWith(prefix))
                    options ~= Completion(before.length, name,
                        inputCommands[name].desc);
            return sorted(options);
        }
        return argumentCompletions(text, cut, modelCandidates);
    }

    // A bang with no space behind it yet: the name itself is still
    // being typed, and the whole line is what a candidate replaces.
    if (before.length && before[0] == '!' && !before.canFind(' '))
    {
        const string text = before.idup;
        const partial = text[1 .. $];
        Completion[] options;
        foreach (const name; discoverCommands())
            if (name.startsWith(partial))
                options ~= Completion(text.length, "!" ~ name, "");
        return sorted(options);
    }

    const string text = before.idup;
    const prefix = findSkillPrefix(text);
    if (prefix is null)
        return null;
    Completion[] options;
    foreach (const name; catalog.keys)
        if (name.startsWith(prefix))
            options ~= Completion(prefix.length, name,
                catalog[name].description);
    return sorted(options);
}

/++
What the argument of an already-named command offers. Its type decides:
`model` against the ids the catalog cache holds, `reasoning` against the
levels plus the revert mark, and a command with no type -- or a name the
registry does not have -- offers nothing.
+/
private Completion[] argumentCompletions(const string text, const size_t cut,
    string[] delegate() modelCandidates)
{
    const string cmd = text[0 .. cut].toLower;
    const info = cmd in inputCommands;
    if (info is null || !info.argType.length)
        return null;

    // The argument begins past the whole run of spaces, so what gets
    // replaced is what was typed after them.
    size_t start = cut;
    while (start < text.length && (text[start] == ' ' || text[start] == '\t'))
        start++;
    const string typed = text[start .. $];
    const prefix = typed.toLower;

    if (info.argType == "model")
    {
        if (modelCandidates is null)
            return null;
        string[] pool;
        try
            pool = modelCandidates(); // a completer must never raise
        catch (Exception)
            return null;
        Completion[] options;
        foreach (const id; pool)
            if (id.toLower.startsWith(prefix))
                options ~= Completion(typed.length, id, "");
        return options;
    }
    if (info.argType == "reasoning")
    {
        Completion[] options;
        foreach (const level; reasoningLevels)
            if (level.startsWith(prefix))
                options ~= Completion(typed.length, level, "");
        if ("-".startsWith(prefix))
            options ~= Completion(typed.length, "-", "");
        return options;
    }
    return null;
}

/// The longest run every candidate starts with, which is the most a
/// first Tab can put in the line when several candidates match.
string commonPrefix(const(string) a, const(string) b)
{
    size_t i;
    while (i < a.length && i < b.length && a[i] == b[i])
        i++;
    return a[0 .. i];
}

private Completion[] sorted(ref Completion[] options)
{
    sort!((a, b) => a.text < b.text)(options);
    return options;
}

// ---------- tests ----------
version (unittest)
{
    /// A model source that raises, the way a broken catalog might.
    private string[] explodingModels()
    {
        throw new Exception("no catalog");
    }

    @("a / line completes its command, and a space ends that")
    unittest
    {
        SkillInfo[string] catalog;

        auto got = completions("/he", catalog);
        assert(got.length == 1 && got[0].text == "/help");
        assert(got[0].back == "/he".length);
        assert(got[0].display == "Show this help message");

        // Everything but the quick shell opens with a slash.
        got = completions("/", catalog);
        size_t slashed;
        foreach (const name; inputCommands.keys)
            if (name[0] == '/')
                slashed++;
        assert(got.length == slashed);
        assert(got[0].text == "/add-dir"); // sorted, and the group comes first

        // The name is settled by a space, so no command is offered; a
        // command with nothing to complete for its argument stays empty.
        assert(completions("/help me", catalog).length == 0);
        assert(completions("/HELP", catalog).length == 1); // folded to lower case
        assert(completions("look at /he", catalog).length == 0); // not the start
        assert(completions("plain text", catalog).length == 0);
        assert(completions("", catalog).length == 0);
    }

    @("a settled argument completes against its own type")
    unittest
    {
        SkillInfo[string] catalog;
        // Deliberately not alphabetical: the source's order is kept.
        string[] delegate() ids = () => ["zeta", "alpha", "beta"];

        auto got = completions("/model ", catalog, ids);
        assert(got.length == 3 && got[0].text == "zeta" && got[2].text == "beta");
        assert(got[0].back == 0, "nothing typed: the candidate goes at the cursor");

        got = completions("/model b", catalog, ids);
        assert(got.length == 1 && got[0].text == "beta");
        assert(got[0].back == 1 && !got[0].display.length);

        // The prefix is folded on both sides, and the id keeps its case.
        got = completions("/model  Z", catalog, ids);
        assert(got.length == 1 && got[0].text == "zeta");
        assert(got[0].back == 1, "only what was typed after the spaces");

        // No delegate means no ids to offer, and a source that raises
        // must not take the keypress with it.
        assert(completions("/model a", catalog).length == 0);
        assert(completions("/model a", catalog, () => explodingModels()).length == 0);

        // A name the registry does not have, and a command whose
        // argument has no type, both offer nothing.
        assert(completions("/nosuch x", catalog, ids).length == 0);
        assert(completions("/help me", catalog, ids).length == 0);
        assert(completions("/model", catalog, ids)[0].text == "/model");
    }

    @("the reasoning levels complete in their own order, revert last")
    unittest
    {
        SkillInfo[string] catalog;

        auto got = completions("/reasoning ", catalog);
        assert(got.length == reasoningLevels.length + 1);
        foreach (i, const level; reasoningLevels)
            assert(got[i].text == level, "the levels keep their order");
        assert(got[$ - 1].text == "-");
        assert(got[0].back == 0);

        got = completions("/reasoning h", catalog);
        assert(got.length == 1 && got[0].text == "high" && got[0].back == 1);

        got = completions("/reasoning N", catalog); // folded on both sides
        assert(got.length == 1 && got[0].text == "none");

        got = completions("/reasoning -", catalog);
        assert(got.length == 1 && got[0].text == "-");
    }

    @("a $mention completes against the catalog")
    unittest
    {
        SkillInfo[string] catalog;
        catalog["alpha"] = SkillInfo("alpha", "First skill", "/s/alpha", true);
        catalog["alpine"] = SkillInfo("alpine", "Second skill", "/s/alpine", true);
        catalog["beta"] = SkillInfo("beta", "Other skill", "/s/beta", true);

        auto got = completions("load $al", catalog);
        assert(got.length == 2);
        assert(got[0].text == "alpha" && got[1].text == "alpine"); // sorted
        assert(got[0].back == "al".length);
        assert(got[0].display == "First skill");

        got = completions("load $beta", catalog);
        assert(got.length == 1 && got[0].text == "beta");

        // The bare marker offers the whole catalog.
        assert(completions("$", catalog).length == 3);

        assert(completions("no mention", catalog).length == 0);
        assert(completions("a$al", catalog).length == 0); // the marker is in a word
    }

    @("a ! line completes the name behind it")
    unittest
    {
        import std.array : replace;
        import std.conv : to;
        import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : environment;
        import std.uuid : randomUUID;

        import mbaete.config : globalDirName, xdgConfigEnv;
        import mbaete.customcmd : commandsDirName;

        SkillInfo[string] catalog;
        // A commands directory of the test's own, gone again after.
        const root = buildPath(tempDir(), "mbaete-completer-"
                ~ randomUUID().toString.replace("-", ""));
        const dir = buildPath(root, globalDirName, commandsDirName);
        mkdirRecurse(dir);
        const previous = environment.get(xdgConfigEnv);
        const had = previous.length > 0;
        environment[xdgConfigEnv] = root;
        scope (exit)
        {
            if (had)
                environment[xdgConfigEnv] = previous;
            else
                environment.remove(xdgConfigEnv);
            rmdirRecurse(root);
        }
        write(buildPath(dir, "greet"), "hello");
        write(buildPath(dir, "context"), "a template");
        write(buildPath(dir, "dup.sh"), "a");
        write(buildPath(dir, "dup.py"), "b");

        auto got = completions("!", catalog);
        // The stem tie is not a name to offer; the two others are.
        assert(got.length == 2, got.length.to!string);
        assert(got[0].text == "!context" && got[1].text == "!greet"); // sorted
        assert(got[0].back == 1 && !got[0].display.length);

        got = completions("!gr", catalog);
        assert(got.length == 1 && got[0].text == "!greet");
        assert(got[0].back == "!gr".length);

        // A space ends the name, and nothing matches a name that is not
        // there. The line is replaced whole, bang and all.
        assert(completions("!greet ", catalog).length == 0);
        assert(completions("!none", catalog).length == 0);
        assert(completions("plain text", catalog).length == 0);
    }

    @("candidates share their longest prefix")
    unittest
    {
        assert(commonPrefix("/help", "/here") == "/he");
        assert(commonPrefix("/help", "/help") == "/help");
        assert(commonPrefix("/help", "/status") == "/");
        assert(commonPrefix("", "/help") == "");
        assert(commonPrefix("alpha", "alpine") == "alp");
    }
}
