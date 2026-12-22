/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.input;

import std.algorithm : canFind, endsWith, sort, startsWith;
import std.array : join, replicate;
import std.string : indexOf, splitLines, strip, toLower;

/// What one line of input turned out to be.
struct ParsedInput
{
    string raw; /// the line with its outer blank lines taken off
    string cmd; /// the command name, folded to lower case
    string cmdArg; /// its argument, the continuation lines joined back
    bool isCommand; /// a `/...` line, or `!!`
    bool isCustom; /// a `!name` line, run from the commands directory
}

/// One flag a command takes besides its argument, and what the flag does.
struct CommandOption
{
    string flag; /// as it is typed, e.g. `--fav [ID]`
    string desc; /// what toggling it does
}

/// One command the prompt runs itself.
struct CommandInfo
{
    string desc; /// what it does, which is all /help shows of it
    string arg; /// the usage fragment after the names, empty when it takes none
    string argType; /// what its argument completes against ("" = nothing)
    CommandOption[] options; /// flags /help lists under the command
    bool replOnly; /// a one-shot script refuses it by name instead of running it
}

/// What a command leaves behind for the prompt to do with.
struct CommandOutcome
{
    string text; /// printed when set
    bool isError; /// printed as a failure rather than as an answer
    bool stop; /// the session ends here
}

private enum CommandInfo exitInfo = CommandInfo("Exit the REPL");
private enum CommandInfo clearInfo = CommandInfo(
        "Reset conversation to initial state");

/// The one flag /compact takes: middle turns leave with the rest.
enum compactDropFlag = "--drop";

/// The command that reviews the session and keeps what it learned.
enum learnCommand = "/learn";

/// The command that answers a question without keeping it.
enum btwCommand = "/btw";

/// The command that runs the loop again over the history as it stands.
enum continueCommand = "/continue";

/// The transcript row /continue leaves: the answer to the last ask.
enum continueHistoryLabel = "(continued)";

/// What /btw says when its turn is cut short: the session never saw it.
enum btwAbortText = "/btw aborted; your conversation is unchanged.";

/// What /btw says when a pipe, not a person, is driving the prompt.
enum btwNeedsTty = "error: /btw is only available in the interactive REPL.";

/// What /btw says when it is asked nothing.
enum btwUsage = "usage: /btw <question>";

/++
The prompt /learn runs its turn on (reference: LEARN_PROMPT): the model
goes back over the session and files what is worth keeping, in the
reference's own words with this port's paths.
+/
enum learnPrompt = "Review this session for concrete mistakes, confusions, or surprises you "
    ~ "encountered with tools, commands, APIs, or syntax. Persist concise notes "
    ~ "to `.mbaete/memory/MEMORY.md` for any durable lessons that will help in "
    ~ "future sessions. If you were confused by something, add a note so you do "
    ~ "not repeat the mistake. Do not store transient workspace state that may "
    ~ "change soon, such as whether a file currently exists, current branch "
    ~ "contents, or one-off task status. Keep MEMORY.md short (bulleted notes). "
    ~ "For detailed topics, create separate files in `.mbaete/memory/` and "
    ~ "reference them from MEMORY.md. If there is nothing worth noting, say so.";

/++
Every command the prompt answers itself, the ones that reach the model
riding the turn path: /learn on the fixed prompt named above, /btw on
its argument with the conversation left alone, and /continue on the
history as it stands. This registry is the only source for both dispatch
and /help, so a command cannot be run without being listed, or listed
without being run.
+/
enum CommandInfo[string] inputCommands = [
    "!!": CommandInfo("Run a shell command and print output (no LLM)", "<command>",
        "", null, true),
    "/add-dir": CommandInfo("Grant read+write access to a directory", "<path>", "dir_path"),
    "/add-dir-ro": CommandInfo("Grant read-only access to a directory", "<path>",
        "dir_path"),
    "/btw": CommandInfo("Ask a temporary question without changing context",
        "<question>", "", null, true),
    "/clear": clearInfo,
    "/compact": CommandInfo("Compress conversation context", "", "",
        [CommandOption(compactDropFlag,
            "Also remove middle turns for more aggressive reduction")]),
    "/continue": CommandInfo("Reset turn counter and continue the agent loop",
        "", "", null, true),
    "/copy": CommandInfo("Copy last output to clipboard", "", "", null, true),
    "/exit": exitInfo,
    "/extend": CommandInfo("Double max turns, or set to N", "[N]"),
    "/help": CommandInfo("Show this help message"),
    learnCommand: CommandInfo("Review session for mistakes and persist to memory"),
    "/model": CommandInfo("Switch model within the current provider (no arg = pick, - = revert)",
        "[name|-]", "model",
        [CommandOption("--fav [ID]", "Toggle favorite for the current or given model")]),
    "/new": clearInfo,
    "/profile": CommandInfo("Switch LLM profile (no arg = list, - = revert)",
        "[name]"),
    "/quit": exitInfo,
    "/reasoning": CommandInfo("Set the reasoning effort for the session (no arg = show, - = revert)",
        "[level|-]", "reasoning"),
    "/remember": CommandInfo("Add a durable project fact to AGENTS.md", "<text>"),
    "/restore": CommandInfo("Summarize & collapse since checkpoint"),
    "/save": CommandInfo("Set a context checkpoint", "[label]"),
    "/status": CommandInfo("Show session stats (model, context, tools, mode)"),
    "/tools": CommandInfo("List all available tools"),
    "/unsave": CommandInfo("Cancel active checkpoint"),
];

/++
Parse one line the way the reference does: the first line names the
command and everything after it is its argument, so a command can be
handed a whole block of text. A line that starts with `/` is a command
whatever follows, a line that opens with `!` and a name is a custom
command the runner resolves, and a name the registry does not have is
refused by the caller rather than passed on as a task.
+/
ParsedInput parseInputLine(const(char)[] line)
{
    string text = trimOuterBlank(line);
    if (!text.length)
        return ParsedInput.init;

    const nl = text.indexOf('\n');
    string first = (nl < 0 ? text : text[0 .. nl]).strip;
    const string rest = nl < 0 ? "" : text[nl + 1 .. $];

    // Quick shell: !! <command> runs and prints, no model involved.
    if (first == "!!" || first.startsWith("!! "))
        return ParsedInput(text, "!!", first[2 .. $].strip, true);

    // A bang command: !name runs from the commands directory, and a
    // bang with a space after it is a sentence that happens to open
    // with one. The name and its argument are split later, by the runner.
    if (first.startsWith("!") && first.length > 1
        && !first[1 .. $].startsWith(" "))
    {
        ParsedInput custom;
        custom.raw = text;
        custom.isCustom = true;
        return custom;
    }

    if (first.startsWith("/"))
    {
        size_t cut = first.length;
        foreach (i, const c; first)
            if (c == ' ' || c == '\t')
            {
                cut = i;
                break;
            }
        string arg = first[cut .. $].strip;
        if (rest.length)
            arg = arg.length ? arg ~ "\n" ~ rest : rest;
        return ParsedInput(text, toLower(first[0 .. cut]), arg, true);
    }

    return ParsedInput(text);
}

/++
Whether one-shot input should run as a command script: the first
non-blank line names a slash command or a bang command. A `!!` line is
deliberate text rather than a script, so the shell stays at the prompt.
+/
bool isCommandScript(const(char)[] text)
{
    foreach (rawLine; text.splitLines)
    {
        const parsed = parseInputLine(rawLine);
        if (!parsed.raw.length)
            continue;
        if (parsed.isCustom)
            return true;
        if (parsed.isCommand && parsed.cmd == "!!")
            return false;
        return parsed.isCommand;
    }
    return false;
}

/++
The /help listing, built from the registry so the two cannot drift:
commands that share a description share a row, and the usage fragment
stands between the names and the description.
+/
string commandHelp()
{
    enum cmdCol = 24;
    enum optCol = 20;
    string[] lines = ["Available commands:"];
    string[] names = inputCommands.keys;
    names.sort;
    string[] seen;
    foreach (const name; names)
    {
        if (seen.canFind(name))
            continue;
        const info = inputCommands[name];
        string[] group;
        foreach (const other; names)
            if (inputCommands[other] == info)
                group ~= other;
        seen ~= group;
        string label = group.join(", ");
        if (info.arg.length)
            label ~= " " ~ info.arg;
        lines ~= row("  ", label, info.desc, cmdCol);
        foreach (const opt; info.options)
            lines ~= row("      ", opt.flag, opt.desc, optCol);
    }
    return lines.join("\n");
}

/// What the prompt says about a name the registry does not have.
string unknownCommandText(const(string) cmd)
{
    return "error: unknown command " ~ cmd ~ ". Run /help to list commands.";
}

/++
Whether the prompt keeps this command for itself, so a one-shot script
refuses it by name rather than running it here.
+/
bool replOnlyCommand(const(string) cmd)
{
    const info = cmd in inputCommands;
    return info !is null && info.replOnly;
}

/// What a one-shot script says about a command the prompt keeps for itself.
string replOnlyText(const(string) cmd)
{
    return cmd ~ " is not available in oneshot mode.";
}

/// The reference's column rule: short labels stand beside the text.
private string row(const(string) indent, const(string) label,
    const(string) desc, const size_t col)
{
    if (label.length < col)
        return indent ~ label ~ " ".replicate(col - label.length) ~ desc;
    return indent ~ label ~ "\n" ~ indent ~ " ".replicate(col) ~ desc;
}

/// Leading and trailing blank lines go; the ones inside stay.
private string trimOuterBlank(const(char)[] text)
{
    string[] rows;
    foreach (const row; text.splitLines)
        rows ~= row.idup;
    while (rows.length && !rows[0].strip.length)
        rows = rows[1 .. $];
    while (rows.length && !rows[$ - 1].strip.length)
        rows = rows[0 .. $ - 1];
    return rows.join("\n");
}

// ---------- tests ----------
version (unittest)
{
    @("a line is a command, its argument, or plain text")
    unittest
    {
        assert(!parseInputLine("").isCommand);
        assert(!parseInputLine("   \n  ").isCommand);

        auto got = parseInputLine("/help");
        assert(got.isCommand && got.cmd == "/help" && !got.cmdArg.length);

        got = parseInputLine("/REMEMBER  save this");
        assert(got.cmd == "/remember");
        assert(got.cmdArg == "save this");

        // The first line names it, the rest is the argument whole.
        got = parseInputLine("/remember\nfirst line\nsecond line");
        assert(got.cmdArg == "first line\nsecond line");

        got = parseInputLine("a question\nwith a break");
        assert(!got.isCommand && got.raw == "a question\nwith a break");

        got = parseInputLine("!! ls -l");
        assert(got.cmd == "!!" && got.cmdArg == "ls -l");

        got = parseInputLine("!!");
        assert(got.cmd == "!!" && !got.cmdArg.length);

        // A name that merely opens with the quick shell's bytes is a
        // custom command, not the quick shell.
        const bang = parseInputLine("!!bang");
        assert(bang.isCustom && !bang.isCommand);

        // A bang with a name behind it is custom; with a space it is
        // a sentence, and so is a bang on its own.
        const custom = parseInputLine("!greet the room");
        assert(custom.isCustom && !custom.isCommand);
        assert(custom.raw == "!greet the room");
        assert(parseInputLine("!\tgreet").isCustom);
        assert(!parseInputLine("! greet").isCustom);
        assert(!parseInputLine("!").isCustom);

        // Whatever follows the slash is the command, so a bare one is one too.
        assert(parseInputLine("/").cmd == "/");
    }

    @("model and reasoning carry the argument type Tab completes on")
    unittest
    {
        assert(inputCommands["/model"].argType == "model");
        assert(inputCommands["/model"].arg == "[name|-]");
        assert(inputCommands["/reasoning"].argType == "reasoning");
        assert(inputCommands["/reasoning"].arg == "[level|-]");
        // Commands with nothing to complete stay silent about it.
        assert(!inputCommands["/help"].argType.length);
        assert(!inputCommands["!!"].argType.length);
        // They are listed like every other command.
        const text = commandHelp();
        assert(text.canFind("/model [name|-]"));
        assert(text.canFind("/reasoning [level|-]"));
    }

    @("profile is registered for scripts as well as the REPL")
    unittest
    {
        assert(inputCommands["/profile"].arg == "[name]");
        assert(!inputCommands["/profile"].replOnly);
        assert(commandHelp().canFind("/profile [name]"));
    }

    @("the canonical checkpoint and whitelist commands are all listed")
    unittest
    {
        foreach (const name; ["/save", "/unsave", "/restore", "/add-dir",
            "/add-dir-ro", "/extend", "/copy"])
            assert(name in inputCommands, name);
        assert(inputCommands["/extend"].arg == "[N]");
        assert(inputCommands["/save"].arg == "[label]");
        assert(inputCommands["/add-dir"].argType == "dir_path");
        assert(inputCommands["/add-dir-ro"].argType == "dir_path");
        assert(!inputCommands["/copy"].argType.length);
    }

    @("the outer blank lines go and the middle ones stay")
    unittest
    {
        assert(parseInputLine("\n\n  /help  \n\n").cmd == "/help");
        assert(parseInputLine("one\n\ntwo").raw == "one\n\ntwo");
    }

    @("one-shot input is a script when its first line names a command")
    unittest
    {
        assert(isCommandScript("/status"));
        assert(isCommandScript("  \n/status"));
        assert(isCommandScript("/help\n/status"));
        assert(isCommandScript("!greet"));
        assert(!isCommandScript("!! echo hi"));
        assert(!isCommandScript("! foo"));
        assert(!isCommandScript("hello"));
        assert(!isCommandScript(""));
    }

    @("the prompt keeps !! and /copy for itself")
    unittest
    {
        assert(replOnlyCommand("!!") && replOnlyCommand("/copy"));
        assert(!replOnlyCommand("/status") && !replOnlyCommand("/bogus"));
        assert(replOnlyText("/copy") == "/copy is not available in oneshot mode.");
    }

    @("/learn runs the fixed prompt and is listed like any command")
    unittest
    {
        const info = inputCommands[learnCommand];
        assert(info.desc == "Review session for mistakes and persist to memory");
        assert(!info.replOnly); // a one-shot script may run it
        assert(!info.arg.length); // its argument is the session, not a word
        assert(commandHelp().canFind(learnCommand));
        // The prompt points at this port's notes file and says what to
        // leave out of it.
        assert(learnPrompt.startsWith("Review this session"));
        assert(learnPrompt.canFind(".mbaete/memory/MEMORY.md"));
        assert(learnPrompt.canFind("transient workspace state"));
        assert(isCommandScript(learnCommand));
    }

    @("/btw and /continue are the prompt's own commands")
    unittest
    {
        const btw = inputCommands[btwCommand];
        assert(btw.arg == "<question>");
        assert(btw.replOnly); // a one-shot script refuses them by name
        const cont = inputCommands[continueCommand];
        assert(!cont.arg.length);
        assert(cont.replOnly);
        assert(commandHelp().canFind(btwCommand));
        assert(commandHelp().canFind(continueCommand));
        assert(commandHelp().canFind("Ask a temporary question"));
        // What each one says when it cannot run, or its turn is cut short.
        assert(btwUsage == "usage: /btw <question>");
        assert(btwNeedsTty.startsWith("error: "));
        assert(btwAbortText.endsWith("conversation is unchanged."));
        assert(continueHistoryLabel == "(continued)");
    }

    @("help lists the registry with the shared descriptions on one row")
    unittest
    {
        const text = commandHelp();
        assert(text.canFind("Available commands:"));
        assert(text.canFind("/clear, /new"));
        assert(text.canFind("/exit, /quit"));
        assert(text.canFind("/remember <text>"));
        assert(text.canFind("!! <command>"));
        assert(text.canFind("--fav [ID]"),
            "a flag the command takes shows under it: " ~ text);
    }
}
