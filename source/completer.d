/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.completer;

/++
What the prompt offers when Tab is pressed.

Candidates come from what already exists: the command registry the
prompt dispatches from, and the skill catalog the session discovered.
Anything a completion would promise but the port does not do -- the
custom `!` commands, the path arguments, the `@file` mentions -- is left
alone rather than suggested.
+/

import std.algorithm : sort, startsWith;
import std.string : indexOf, toLower;

import mbaete.input : inputCommands;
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
reference tries them: a line opening with `/` completes its command and
stops, since no command here takes an argument worth completing, then
a `$skill` mention at the end. Each list comes back sorted, so the
order does not depend on how a table is walked.
+/
Completion[] completions(const(char)[] before, const(SkillInfo[string]) catalog)
{
    if (before.length && before[0] == '/')
    {
        if (before.indexOf(' ') >= 0 || before.indexOf('\t') >= 0)
            return null;
        const string text = before.idup;
        const prefix = text.toLower;
        Completion[] options;
        foreach (const name; inputCommands.keys)
            if (name.startsWith(prefix))
                options ~= Completion(before.length, name,
                    inputCommands[name].desc);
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
    @("a / line completes its command, and an argument stops it")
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
        assert(got[0].text == "/clear"); // sorted, and the group comes first

        assert(completions("/help me", catalog).length == 0);
        assert(completions("/HELP", catalog).length == 1); // folded to lower case
        assert(completions("look at /he", catalog).length == 0); // not the start
        assert(completions("plain text", catalog).length == 0);
        assert(completions("", catalog).length == 0);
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
