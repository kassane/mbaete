/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.completer;

/++
What the prompt offers when Tab is pressed.

Candidates come from what already exists: the command registry the
prompt dispatches from, the skill catalog the session discovered, the
model catalog a listing already fetched, the commands directory a
`!` name resolves in, and the directory a path argument or an `@file`
mention names. Nothing is offered that the port does not do.
+/

import std.algorithm : canFind, sort, startsWith;
import std.file : DirEntry, SpanMode, dirEntries, isDir;
import std.path : baseName, expandTilde;
import std.string : lastIndexOf, toLower;

import mbaete.customcmd : discoverCommands;
import mbaete.input : inputCommands;
import mbaete.provider : reasoningLevels;
import mbaete.skills : SkillInfo, findSkillPrefix, isWordByte;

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
type completes next, which is model ids through `modelCandidates` (it
must stay cheap and network-free), the reasoning levels, or the
directories a `dir_path` argument names. Then a `$skill` mention at the
end completes against the discovered catalog, and behind that an `@`
mention completes the file path it carries. The command, bang, skill
and path lists come back sorted, so their order does not depend on how
a table is walked; the argument lists keep the order their source gives
them, since that order carries meaning.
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
    if (prefix !is null)
    {
        Completion[] options;
        foreach (const name; catalog.keys)
            if (name.startsWith(prefix))
                options ~= Completion(prefix.length, name,
                    catalog[name].description);
        return sorted(options);
    }

    const filePrefix = findFilePrefix(text);
    if (filePrefix is null)
        return null;
    return pathCompletions(filePrefix, false);
}

/++
What the argument of an already-named command offers. Its type decides:
`dir_path` against the directories the typed path names, `model` against
the ids the catalog cache holds, `reasoning` against the levels plus the
revert mark, and a command with no type -- or a name the registry does
not have -- offers nothing.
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

    if (info.argType == "dir_path")
        return pathCompletions(typed, true);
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

/++
The partial file path typed after an `@` in `text`, under the boundary
rule the skill marker uses: the `@` sits on a word boundary, and every
character behind it is one a path may hold. Null when the cursor is not
in a mention, an empty string when only the marker is typed, which
offers the working directory.
+/
string findFilePrefix(const(string) text)
{
    const at = text.lastIndexOf('@');
    if (at < 0)
        return null;
    if (at > 0 && isWordByte(text[at - 1]))
        return null;
    const partial = text[at + 1 .. $];
    foreach (const c; partial)
        if (!isPathChar(c))
            return null;
    return partial;
}

/// A byte a path may hold behind its `@`: letters, digits, and the
/// four marks `._/~-`.
private bool isPathChar(const char c)
{
    return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z'
        || c >= '0' && c <= '9' || c == '.' || c == '_' || c == '/'
        || c == '~' || c == '-';
}

/++
The candidates the directory a path names offers: its entries sorted by
name, each one whose name begins with the last segment of the text, and
for a `dir_path` argument only the directories among them. A `~` at the
front expands first, but what a candidate replaces in the line is the
last segment as typed, since that is what the buffer holds. A directory
that is absent or unreadable offers nothing, and a completer must never
raise.
+/
private Completion[] pathCompletions(const string typed, const bool onlyDirectories)
{
    string expanded;
    try
        expanded = expandTilde(typed);
    catch (Exception)
        expanded = typed;

    const string dir = pathDir(expanded);
    const string wanted = pathBase(expanded);
    const string typedName = pathBase(typed);
    const string look = dir.length ? dir : ".";

    bool readable;
    try
        readable = isDir(look);
    catch (Exception)
        readable = false;
    if (!readable)
        return null;

    Completion[] options;
    try
    {
        foreach (entry; dirEntries(look, SpanMode.shallow))
        {
            const string name = baseName(entry.name);
            if (!name.startsWith(wanted))
                continue;
            if (onlyDirectories && !isDirectoryOf(entry))
                continue;
            options ~= Completion(typedName.length, name, "");
        }
    }
    catch (Exception)
        return null;
    return sorted(options);
}

/// A directory test that never raises: a link that will not resolve
/// reads as not a directory, which is what asking the file system
/// would say too.
private bool isDirectoryOf(DirEntry entry)
{
    try
        return entry.isDir;
    catch (Exception)
        return false;
}

/++
Everything before the last slash of `text`, with any run of slashes
behind it trimmed away unless the whole part is slashes, which is the
root. Empty when there is no slash at all.
+/
private string pathDir(const string text)
{
    const slash = text.lastIndexOf('/');
    if (slash < 0)
        return "";
    const string head = text[0 .. slash + 1];
    bool allSlashes = true;
    foreach (const c; head)
        if (c != '/')
        {
            allSlashes = false;
            break;
        }
    if (allSlashes)
        return head;
    size_t end = head.length;
    while (end && head[end - 1] == '/')
        end--;
    return head[0 .. end];
}

/// Everything past the last slash of `text`, which is the segment a
/// candidate replaces. The whole text when it holds no slash.
private string pathBase(const string text)
{
    const slash = text.lastIndexOf('/');
    return slash < 0 ? text : text[slash + 1 .. $];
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

    /// A working directory of the test's own, with `body` run inside it
    /// and the process put back where it was afterwards.
    private void inOwnDirectory(void delegate(string root) body)
    {
        import std.array : replace;
        import std.file : chdir, getcwd, mkdirRecurse, rmdirRecurse, tempDir;
        import std.path : buildPath;
        import std.uuid : randomUUID;

        const root = buildPath(tempDir(), "mbaete-paths-"
                ~ randomUUID().toString.replace("-", ""));
        mkdirRecurse(root);
        const previous = getcwd();
        chdir(root);
        scope (exit)
        {
            chdir(previous);
            rmdirRecurse(root);
        }
        body(root);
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

    @("a dir_path argument completes the directories it names")
    unittest
    {
        import std.conv : to;
        import std.file : mkdirRecurse, write;
        import std.path : buildPath;

        SkillInfo[string] catalog;
        inOwnDirectory((string root) {
            mkdirRecurse(buildPath(root, "alpha"));
            mkdirRecurse(buildPath(root, "alpine"));
            write(buildPath(root, "notes.txt"), "x");

            // Nothing typed: every directory of the working one, sorted.
            auto got = completions("/add-dir ", catalog);
            assert(got.length == 2, got.length.to!string);
            assert(got[0].text == "alpha" && got[1].text == "alpine");
            assert(got[0].back == 0, "the candidate goes at the cursor");

            got = completions("/add-dir al", catalog);
            assert(got.length == 2 && got[0].text == "alpha");
            assert(got[0].back == 2, "only what was typed after the command");

            // The segment may sit behind a directory of its own, and
            // the argument may name the working directory outright.
            got = completions("/add-dir ./al", catalog);
            assert(got.length == 2 && got[0].text == "alpha");
            got = completions("/add-dir-ro " ~ root ~ "/", catalog);
            assert(got.length == 2 && got[0].text == "alpha");
            assert(got[0].back == 0);

            // A file is never offered to a directory argument.
            assert(completions("/add-dir no", catalog).length == 0);

            // A directory that is not there offers nothing, and the
            // completer answers instead of raising.
            assert(completions("/add-dir /no/such/place/x", catalog).length == 0);
            assert(completions("/add-dir /no/such/place/", catalog).length == 0);

            // The tilde is the home directory before the listing is
            // read, so both spellings offer the same entries.
            const home = expandTilde("~");
            assert(completions("/add-dir ~/", catalog).length
                == completions("/add-dir " ~ home ~ "/", catalog).length);
        });
    }

    @("an @mention completes the path behind it")
    unittest
    {
        import std.conv : to;
        import std.file : mkdirRecurse, write;
        import std.path : buildPath;

        SkillInfo[string] catalog;

        // The boundary rule, on its own.
        assert(findFilePrefix("review @./sr") == "./sr");
        assert(findFilePrefix("review @") == "");
        assert(findFilePrefix("@src") == "src");
        assert(findFilePrefix("(@src/foo") == "src/foo");
        assert(findFilePrefix(",@path") == "path");
        assert(findFilePrefix("a @old text @./ne") == "./ne"); // the rightmost
        assert(findFilePrefix("@~/docs") == "~/docs");
        assert(findFilePrefix("user@example.com") is null); // an address
        assert(findFilePrefix("review @foo,") is null); // punctuation behind it
        assert(findFilePrefix("@my file.txt") is null); // a space behind it
        assert(findFilePrefix("plain text") is null);
        assert(findFilePrefix("") is null);

        inOwnDirectory((string root) {
            write(buildPath(root, "agent.py"), "");
            write(buildPath(root, "tools.py"), "");
            mkdirRecurse(buildPath(root, "src"));

            // Files and directories alike, sorted, and only the last
            // segment is what a candidate replaces.
            auto got = completions("review @", catalog);
            assert(got.length == 3, got.length.to!string);
            assert(got[0].text == "agent.py" && got[1].text == "src"
                && got[2].text == "tools.py");
            assert(got[0].back == 0);

            got = completions("review @ag", catalog);
            assert(got.length == 1 && got[0].text == "agent.py");
            assert(got[0].back == 2);

            got = completions("review @src", catalog);
            assert(got.length == 1 && got[0].text == "src");
            assert(got[0].back == 3, "the marker and the typed part stay");

            // What a candidate inserts lands straight behind the @,
            // since the marker itself is never part of the segment.
            got = completions("@" ~ buildPath(root, "ag"), catalog);
            assert(got.length == 1 && got[0].text == "agent.py");
            assert(got[0].back == 2);

            // Prose with an @ in it, and a path that is not there.
            assert(completions("mail me @now here", catalog).length == 0);
            assert(completions("user@host", catalog).length == 0);
            assert(completions("@no/such/place/", catalog).length == 0);
            assert(completions("@~/no-such-place/", catalog).length == 0);

            // A slash command settles its argument, so no path follows it.
            assert(completions("/help @" ~ buildPath(root, "ag"),
                catalog).length == 0);
        });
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
