/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.customcmd;

/++
Custom `!name` commands: the prompt resolves the name to a file in the
global commands directory and either runs it, injecting its stdout as
the next user message, or inlines its text as one.

Four tiers decide the file (exact name then stem, executable then
text), a tie inside a tier is an ambiguity, and a name outside
`[a-zA-Z0-9_-]+` is refused before the directory is opened. A script
gets the project root as its first argument, the raw argument string as
its second when one was typed, the project root as its working
directory, the model id in its environment, and thirty seconds. What it
produced is cut to the context that is left before it is injected.
+/

import std.algorithm : canFind, endsWith, min, sort, startsWith;
import std.array : join, replace;
import std.ascii : isAlphaNum, isWhite;
import std.conv : to;
import core.time : MonoTime, dur;
import std.file : dirEntries, exists, isDir, isFile, read, SpanMode;
import std.format : format;
import std.path : baseName, buildPath, stripExtension;
import std.process : Config, Pipe, Pid, environment, pipe, spawnProcess;
import std.stdio : File, stdin;
import std.string : strip, stripLeft, toLower, toStringz;

import core.stdc.errno : EINTR, errno;
import core.sys.posix.poll : POLLERR, POLLHUP, POLLIN, poll, pollfd;
import core.sys.posix.signal : SIGKILL, kill;
import core.sys.posix.sys.wait : WEXITSTATUS, WIFEXITED, WIFSIGNALED, WTERMSIG,
    WNOHANG, waitpid;
import core.sys.posix.unistd : X_OK, access, readFd = read;
import core.thread : Thread;

import mbaete.config : globalConfigDir, globalDirName, homeEnv;
import mbaete.context : budgetFor, bytesPerToken, defaultContextWindow,
    messageOverheadBytes;
import mbaete.provider : modelEnv;
import mbaete.sanitize : stripEscapes;
import mbaete.tokens : countTokens, truncateToTokens;

/// The commands directory under the global config directory.
enum commandsDirName = "commands";
/// Seconds a script may run before it is killed.
enum scriptTimeoutSeconds = 30;
/// Bytes of a file the text gate sniffs before it decides.
enum headerBytes = 512;
/// How near the end of a full header an encoding error may start and
/// still be a character the header cut in half rather than bad bytes.
enum truncationTolerance = 3;
/// The reply reserve an injection is sized against, in tokens.
enum minOutputTokens = 16;
/// What the injection may not eat: that reserve plus the framing of the
/// message it arrives in, in bytes.
enum fitReserveBytes = minOutputTokens * bytesPerToken + messageOverheadBytes;
/// Poll ceiling while a script runs, in milliseconds.
private enum pollCeilingMs = 100;
/// How long the pipes are read once the child is gone.
private enum drainGraceSeconds = 2;
/// Bytes one read takes from a pipe.
private enum readChunkBytes = 4096;
/// Extensions that make a file a backup rather than a command.
private enum string[] backupSuffixes = [".bak", ".orig", ".swp", ".swo", ".tmp",
    ".pyc"];

/// What one `!name` line left for the prompt to do.
struct CustomCommandRun
{
    string content; /// the text to hand the model; empty when no turn runs
    string status; /// the line printed before the turn
    string historyLabel; /// the transcript's label, set when a turn runs
    string error; /// printed on stderr instead of a turn
    string note; /// printed instead of a turn: a skip
    string warning; /// printed on stderr, with or without the turn
    string relay; /// the script's stderr, printed as it arrived
}

/++
Run the command `line` names and fit what it produced to the context
that is left. Every refusal comes back as `error` or `note` for the
caller to print; nothing here writes to a terminal.
+/
CustomCommandRun runCustomCommand(const(string) line, const(string) baseDir,
    const(string) modelId, const(size_t) usedBytes, const(size_t) contextBudget)
{
    CustomCommandRun run;
    // The name is the first run of whitespace past the bang, and the
    // argument is everything after it with its own edges taken off.
    string rest = line.length > 1 ? line[1 .. $].stripLeft : "";
    if (!rest.length)
        return run;
    size_t at;
    while (at < rest.length && !isWhite(rest[at]))
        ++at;
    const name = rest[0 .. at];
    const arg = rest[at .. $].strip;
    if (!isCommandName(name))
    {
        run.error = "error: invalid command name: '" ~ name ~ "'";
        return run;
    }
    const commandsDir = buildPath(globalConfigDir(), commandsDirName);
    if (!exists(commandsDir) || !isDir(commandsDir))
    {
        run.error = "error: no commands directory at " ~ commandsDir;
        return run;
    }
    const found = resolve(commandsDir, name);
    if (found.error.length)
    {
        run.error = found.error;
        return run;
    }
    if (found.executable)
        collectScript(found.path, baseDir, modelId, name, arg, run);
    else
        collectTemplate(found.path, name, arg, run);
    if (!run.content.length)
        return run; // a refusal or a skip, already worded
    if (!fitToContext(run, usedBytes, contextBudget))
    {
        run.content = null;
        return run; // no room left, already worded
    }
    run.status = found.executable
        ? format("[!%s] output:\n%s", name, inert(run.content))
        : format("[!%s] inline: %s", name, homeHint(found.path));
    run.historyLabel = "[!" ~ name ~ "] " ~ line;
    return run;
}

/++
The names Tab offers after a bang. The same four tiers, keyed on the
file's stem, so a name with an extension is never offered as a command
and a stem that is not a command name is left out.
+/
string[] discoverCommands()
{
    const commandsDir = buildPath(globalConfigDir(), commandsDirName);
    if (!exists(commandsDir) || !isDir(commandsDir))
        return [];
    size_t[4][string] tiers; // per name: how far each tier got
    try
    {
        foreach (const entry; dirEntries(commandsDir, SpanMode.shallow))
        {
            const path = entry.name;
            const file = baseName(path);
            if (!isCandidate(path, file))
                continue;
            const key = stripExtension(file);
            if (!isCommandName(key))
                continue;
            const exact = file == key;
            size_t tier;
            if (isExecutable(path))
                tier = exact ? 0 : 1;
            else if (looksLikeText(path))
                tier = exact ? 2 : 3;
            else
                continue;
            if (key !in tiers)
                tiers[key] = size_t[4].init;
            tiers[key][tier]++;
        }
    }
    catch (Exception)
        return []; // a directory that will not list offers nothing
    string[] names;
    foreach (const key, const counts; tiers)
    {
        foreach (const count; counts)
        {
            if (!count)
                continue;
            // The first tier that has anything in it decides, and a tie
            // there is not a command to offer.
            if (count == 1)
                names ~= key;
            break;
        }
    }
    names.sort();
    return names;
}

// ---------- resolution ----------

/// The file the tiers chose, or why none of them could.
private struct Resolution
{
    string path; /// the winning file, empty when nothing matched
    bool executable;
    string error; /// ambiguity, not found, not readable as text
}

/++
Walk the four tiers over the directory: exact name then stem,
executable then text. The first tier holding a file wins, and a tier
holding more than one is an ambiguity the caller reports. A match that
is neither executable nor text is remembered, since it is why nothing
was found.
+/
private Resolution resolve(const(string) commandsDir, const(string) name)
{
    Resolution result;
    string[][4] tiers;
    bool unreadable;
    try
    {
        foreach (const entry; dirEntries(commandsDir, SpanMode.shallow))
        {
            const path = entry.name;
            const file = baseName(path);
            if (!isCandidate(path, file))
                continue;
            const exact = file == name;
            if (!exact && stripExtension(file) != name)
                continue;
            if (isExecutable(path))
                tiers[exact ? 0 : 1] ~= path;
            else if (looksLikeText(path))
                tiers[exact ? 2 : 3] ~= path;
            else
                unreadable = true;
        }
    }
    catch (Exception)
        return result; // a directory that will not list matches nothing
    foreach (i, const tier; tiers)
    {
        if (!tier.length)
            continue;
        if (tier.length > 1)
        {
            string[] ties;
            foreach (const path; tier)
                ties ~= baseName(path);
            ties.sort();
            result.error = "error: ambiguous command " ~ name ~ ": "
                ~ ties.join(", ");
            return result;
        }
        result.path = tier[0];
        result.executable = i < 2;
        return result;
    }
    result.error = unreadable
        ? "error: command not executable: " ~ name
        : "error: command not found: " ~ name;
    return result;
}

/// Whether the name is one the pattern accepts: letters, digits,
/// hyphens and underscores, at least one of them.
private bool isCommandName(const(string) name)
{
    if (!name.length)
        return false;
    foreach (const char c; name)
        if (!(isAlphaNum(c) || c == '_' || c == '-'))
            return false;
    return true;
}

/// The structural gate: a regular file that is not a dot-file, a `~`
/// backup or an editor's droppings.
private bool isCandidate(const(string) path, const(string) file)
{
    if (file.startsWith(".") || file.endsWith("~"))
        return false;
    const lowered = file.toLower;
    foreach (const suffix; backupSuffixes)
        if (lowered.endsWith(suffix))
            return false;
    try
        return isFile(path);
    catch (Exception)
        return false;
}

/// The execute bit, read the way an access check reads it.
private bool isExecutable(const(string) path) @trusted
{
    return access(toStringz(path), X_OK) == 0;
}

// ---------- text gates ----------

/++
Whether the first bytes of the file look like UTF-8 text: no null
byte, and an encoding error only where a full header may have been cut
in the middle of a character. The gate and the reader share the scan,
so a file Tab offers is never refused at run time for another reason.
+/
private bool looksLikeText(const(string) path)
{
    try
    {
        auto file = File(path, "rb");
        ubyte[headerBytes] header;
        const got = file.rawRead(header[]).length;
        const span = header[0 .. got];
        if (nullInHeader(span))
            return false;
        const bad = utf8ErrorAt(span);
        return bad < 0
            || (got == headerBytes && bad >= headerBytes - truncationTolerance);
    }
    catch (Exception)
        return false;
}

/++
The whole file as a template, or false when it will not read as text:
the same null and encoding scan, without the boundary tolerance.
+/
private bool readTemplate(const(string) path, out string text) @trusted
{
    try
    {
        auto bytes = cast(ubyte[]) read(path);
        if (nullInHeader(bytes) || utf8ErrorAt(bytes) >= 0)
            return false;
        text = cast(string) bytes;
        return true;
    }
    catch (Exception)
        return false;
}

/// Whether the file opens with a null byte inside the sniffed window.
private bool nullInHeader(scope const(ubyte)[] bytes)
{
    const span = bytes.length > headerBytes ? bytes[0 .. headerBytes] : bytes;
    return span.canFind(cast(ubyte) 0);
}

/++
Byte index of the first byte that cannot begin a UTF-8 sequence the
decoder accepts, or -1 when the slice decodes. Every fault in a
sequence reports its lead byte, which is where a decoder names the
start of the problem, and a sequence that runs off the end reports its
lead too.
+/
private ptrdiff_t utf8ErrorAt(scope const(ubyte)[] bytes)
{
    size_t at;
    while (at < bytes.length)
    {
        const lead = bytes[at];
        if (lead < 0x80)
        {
            ++at;
            continue;
        }
        int extra;
        ubyte low = 0x80;
        ubyte high = 0xBF;
        if (lead >= 0xC2 && lead < 0xE0)
            extra = 1;
        else if (lead >= 0xE0 && lead < 0xF0)
        {
            extra = 2;
            if (lead == 0xE0)
                low = 0xA0; // no overlong form
            else if (lead == 0xED)
                high = 0x9F; // no surrogates
        }
        else if (lead >= 0xF0 && lead < 0xF5)
        {
            extra = 3;
            if (lead == 0xF0)
                low = 0x90; // no overlong form
            else if (lead == 0xF4)
                high = 0x8F; // nothing past U+10FFFF
        }
        else
            return cast(ptrdiff_t) at; // a stray or impossible lead
        if (at + extra >= bytes.length)
            return cast(ptrdiff_t) at; // the sequence runs off the end
        foreach (step; 1 .. extra + 1)
        {
            const next = bytes[at + step];
            const from = step == 1 ? low : cast(ubyte) 0x80;
            const to = step == 1 ? high : cast(ubyte) 0xBF;
            if (next < from || next > to)
                return cast(ptrdiff_t) at;
        }
        at += extra + 1;
    }
    return -1;
}

// ---------- running ----------

/++
Run an executable command: the project root as its first argument, the
raw argument string as its second when one was typed, the project root
as its working directory, and the model id in its environment. The two
streams stay apart, so a progress note on stderr never becomes the
injected text.
+/
private void collectScript(const(string) path, const(string) baseDir,
    const(string) modelId, const(string) name, const(string) arg,
    ref CustomCommandRun run)
{
    string[] argv = [path, baseDir];
    if (arg.length)
        argv ~= arg;
    string[string] env;
    if (modelId.length)
        env[modelEnv] = modelId;
    const child = runChild(argv, baseDir, env, scriptTimeoutSeconds);
    if (child.startError.length)
    {
        run.error = "error: failed to start command " ~ name ~ ": "
            ~ child.startError;
        return;
    }
    if (child.timedOut)
    {
        run.error = format("error: command timed out after %ss: %s",
            scriptTimeoutSeconds, name);
        return;
    }
    if (child.status != 0)
    {
        const detail = child.errText.strip.length ? child.errText.strip
            : child.outText.strip.length ? child.outText.strip
            : "exit code " ~ to!string(child.status);
        run.error = "error: command failed: " ~ detail;
        return;
    }
    if (child.errText.length)
        run.relay = child.errText;
    const output = child.outText.strip;
    if (!output.length)
    {
        run.note = "command produced no output, skipping.";
        return;
    }
    run.content = output;
}

/// The template with its argument stood in for the markers, or a
/// refusal when the file will not read as text.
private void collectTemplate(const(string) path, const(string) name,
    const(string) arg, ref CustomCommandRun run)
{
    string text;
    if (!readTemplate(path, text))
    {
        run.error = "error: command not executable: " ~ name;
        return;
    }
    if (arg.length)
        text = text.replace("$1", arg).replace("$@", arg);
    if (!text.strip.length)
    {
        run.note = "command produced no output, skipping.";
        return;
    }
    run.content = text;
}

/++
Cut what a command produced to the context that is left: a window with
no room for the message it arrives in is a warning and no turn, and
output past the room is cut on a token boundary. Returns whether there
is still something to inject.
+/
private bool fitToContext(ref CustomCommandRun run, const(size_t) usedBytes,
    const(size_t) contextBudget)
{
    const headroom = contextBudget > usedBytes + fitReserveBytes
        ? contextBudget - usedBytes - fitReserveBytes : 0;
    const budget = headroom / bytesPerToken;
    if (!budget)
    {
        run.warning = "not enough context headroom to inject command output.";
        return false;
    }
    if (countTokens(run.content) > budget)
    {
        run.content = truncateToTokens(run.content, budget);
        run.warning = "command output truncated to fit context window.";
    }
    return true;
}

/// What the prompt shows of an injected output: escape sequences go
/// whole so no tail of a color code is left behind.
private string inert(const(string) text)
{
    return stripEscapes(text);
}

/// The path as the caller shortens it: under HOME it opens with `~`.
private string homeHint(const(string) path)
{
    const home = environment.get(homeEnv);
    return home.length && path.startsWith(home)
        ? "~" ~ path[home.length .. $] : path;
}

/// What one child left behind: its exit status the way a shell reports
/// it, each stream on its own, and why there is no status at all when
/// the spawn itself failed.
private struct ChildRun
{
    int status = -1; /// the exit code, or the negated signal number
    bool exited; /// the child was reaped
    bool timedOut; /// the deadline hit before it exited
    string outText;
    string errText;
    string startError; /// the child never started
}

/++
Spawn the child and read it to the end. The two pipes are polled
together so neither can fill while the other is read, the exit is
waited for under the deadline that kills it, and what is left in the
pipes after that gets a grace before the read ends close. The child
takes this process's stdin, the way the caller's own input would be.
+/
private ChildRun runChild(const(string[]) argv, const(string) baseDir,
    const string[string] extraEnv, const int timeoutSeconds) @trusted
{
    ChildRun result;
    Pipe outPipe;
    Pipe errPipe;
    Pid pid;
    try
    {
        outPipe = pipe();
        errPipe = pipe();
        // The spawn closes this process's copies of the child's ends and
        // every other descriptor in the child, so the read ends see EOF
        // when the last writer is gone.
        pid = spawnProcess(argv, stdin, outPipe.writeEnd, errPipe.writeEnd,
            extraEnv, Config.none, baseDir);
    }
    catch (Exception e)
    {
        result.startError = e.msg;
        return result;
    }

    const int[2] readFds = [outPipe.readEnd.fileno, errPipe.readEnd.fileno];
    ubyte[][2] sink;
    bool[2] live = [true, true];
    int statusWord;
    long sliceMs = 1;
    const deadline = MonoTime.currTime + dur!"seconds"(timeoutSeconds);
    MonoTime grace = deadline;
    ubyte[readChunkBytes] chunk;

    while (true)
    {
        if (live[0] || live[1])
        {
            pollfd[2] waits;
            foreach (i; 0 .. 2)
            {
                waits[i].fd = live[i] ? readFds[i] : -1;
                waits[i].events = POLLIN;
                waits[i].revents = 0;
            }
            const ready = poll(&waits[0], 2, cast(int) sliceMs);
            if (ready > 0)
            {
                foreach (i; 0 .. 2)
                {
                    if (!live[i]
                        || !(waits[i].revents & (POLLIN | POLLHUP | POLLERR)))
                        continue;
                    const got = readFd(readFds[i], chunk.ptr, chunk.length);
                    if (got > 0)
                        sink[i] ~= chunk[0 .. got];
                    else
                        live[i] = false;
                }
            }
            else if (ready < 0 && errno != EINTR)
                live[0] = live[1] = false; // the pipe itself failed
        }
        else
            Thread.sleep(dur!"msecs"(sliceMs)); // both ends closed, child not done

        if (!result.exited)
        {
            if (waitpid(pid.processID, &statusWord, WNOHANG) == pid.processID)
            {
                result.exited = true;
                result.status = exitCodeOf(statusWord);
                grace = MonoTime.currTime + dur!"seconds"(drainGraceSeconds);
            }
            else if (MonoTime.currTime >= deadline)
            {
                result.timedOut = true;
                kill(pid.processID, SIGKILL);
                waitpid(pid.processID, &statusWord, 0);
                result.exited = true;
                result.status = exitCodeOf(statusWord);
                grace = MonoTime.currTime + dur!"seconds"(drainGraceSeconds);
            }
        }
        else if ((!live[0] && !live[1]) || MonoTime.currTime >= grace)
            break;
        sliceMs = min(sliceMs * 2, pollCeilingMs);
    }
    result.outText = cast(string) sink[0];
    result.errText = cast(string) sink[1];
    return result;
}

/// The exit status a shell reports: the code, or the negated signal
/// number when a signal took the child down.
private int exitCodeOf(int statusWord) @trusted
{
    if (WIFEXITED(statusWord))
        return WEXITSTATUS(statusWord);
    if (WIFSIGNALED(statusWord))
        return -WTERMSIG(statusWord);
    return -1;
}

// ---------- tests ----------
version (unittest)
{
    import std.array : replicate;
    import std.conv : octal;
    import std.file : mkdirRecurse, rmdirRecurse, setAttributes, tempDir, write;
    import std.uuid : randomUUID;

    import mbaete.config : xdgConfigEnv;
    import mbaete.tools : realPathOf;

    /// A fake config home holding a commands directory; the environment
    /// it took and the files in it go back the way they were.
    private struct CommandsHome
    {
        string root;
        string commands;
        string previous;
        bool had;

        static CommandsHome open()
        {
            CommandsHome home;
            home.root = realPathOf(buildPath(tempDir(), "mbaete-commands-"
                    ~ randomUUID().toString.replace("-", "")));
            home.commands = buildPath(home.root, globalDirName, commandsDirName);
            mkdirRecurse(home.commands);
            home.previous = environment.get(xdgConfigEnv);
            home.had = home.previous.length > 0;
            environment[xdgConfigEnv] = home.root;
            return home;
        }

        void close()
        {
            if (had)
                environment[xdgConfigEnv] = previous;
            else
                environment.remove(xdgConfigEnv);
            try
                rmdirRecurse(root);
            catch (Exception)
            {
            }
        }

        /// A file in the commands directory, executable or a template.
        string put(const(string) name, const(string) body, const bool executable)
        {
            const path = buildPath(commands, name);
            write(path, body);
            if (executable)
                setAttributes(path, octal!755);
            return path;
        }
    }

    /// The budget a run of the default window has left for a prompt.
    private enum testBudget = budgetFor(defaultContextWindow);

    @("a script resolves, runs, and hands its stdout over")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("greet", "#!/bin/sh\necho hi there\n", true);

        const run = runCustomCommand("!greet", "/tmp", "test-model", 0, testBudget);
        assert(!run.error.length && !run.note.length, run.error);
        assert(run.content == "hi there", run.content);
        assert(run.status == "[!greet] output:\nhi there", run.status);
        assert(run.historyLabel == "[!greet] !greet", run.historyLabel);
        assert(!run.relay.length);
    }

    @("a template inlines with its argument stood in")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("review", "explain $1 in detail, then $@ again", false);

        const run = runCustomCommand("!review recursion", "/tmp", "test-model",
            0, testBudget);
        assert(!run.error.length, run.error);
        assert(run.content == "explain recursion in detail, then recursion again",
            run.content);
        assert(run.status == "[!review] inline: " ~ home.commands ~ "/review",
            run.status);
        // The markers stay when no argument was given.
        const plain = runCustomCommand("!review", "/tmp", "test-model", 0, testBudget);
        assert(plain.content == "explain $1 in detail, then $@ again",
            plain.content);
    }

    @("an executable wins over a template of the same name")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        // The exact name is a template, the stem an executable: the
        // executable tier comes first whichever way the names line up.
        home.put("tool", "text template", false);
        home.put("tool.sh", "#!/bin/sh\necho from the stem\n", true);
        home.put("deploy", "text fallback", false);
        home.put("deploy.sh", "#!/bin/sh\necho deployed\n", true);

        const stem = runCustomCommand("!tool", "/tmp", "test-model", 0, testBudget);
        assert(stem.content == "from the stem", stem.content);
        const exact = runCustomCommand("!deploy", "/tmp", "test-model", 0, testBudget);
        assert(exact.content == "deployed", exact.content);
    }

    @("a tie inside a tier is an ambiguity, not a pick")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("dup.sh", "#!/bin/sh\necho a\n", true);
        home.put("dup.py", "#!/usr/bin/env python3\nprint('b')\n", true);
        home.put("ask.txt", "text a", false);
        home.put("ask.md", "text b", false);

        const tie = runCustomCommand("!dup", "/tmp", "test-model", 0, testBudget);
        assert(tie.error == "error: ambiguous command dup: dup.py, dup.sh",
            tie.error);
        const textTie = runCustomCommand("!ask", "/tmp", "test-model", 0, testBudget);
        assert(textTie.error == "error: ambiguous command ask: ask.md, ask.txt",
            textTie.error);
    }

    @("names the pattern refuses and names nobody has say so")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("greet", "#!/bin/sh\necho hi\n", true);

        const bad = runCustomCommand("!foo;bar", "/tmp", "test-model", 0, testBudget);
        assert(bad.error == "error: invalid command name: 'foo;bar'", bad.error);
        const slash = runCustomCommand("!../evil", "/tmp", "test-model", 0, testBudget);
        assert(slash.error == "error: invalid command name: '../evil'", slash.error);
        const missing = runCustomCommand("!nosuch", "/tmp", "test-model", 0,
            testBudget);
        assert(missing.error == "error: command not found: nosuch", missing.error);
        // A dot-file and a backup are not there to be found at all.
        home.put(".hidden", "nope", false);
        home.put("greet~", "nope", false);
        home.put("greet.bak", "nope", false);
        assert(!runCustomCommand("!.hidden", "/tmp", "test-model", 0, testBudget)
            .content.length);
        assert(!runCustomCommand("!greet~", "/tmp", "test-model", 0, testBudget)
            .content.length);

        environment.remove(xdgConfigEnv);
        environment[xdgConfigEnv] = buildPath(home.root, "absent");
        const noDir = runCustomCommand("!greet", "/tmp", "test-model", 0, testBudget);
        assert(noDir.error == "error: no commands directory at "
            ~ buildPath(home.root, "absent", globalDirName, commandsDirName),
            noDir.error);
    }

    @("a failing script reports its own words first")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("loud", "#!/bin/sh\necho oops >&2; echo out; exit 1\n", true);
        home.put("quiet", "#!/bin/sh\necho out; exit 3\n", true);
        home.put("silent", "#!/bin/sh\nexit 42\n", true);

        const loud = runCustomCommand("!loud", "/tmp", "test-model", 0, testBudget);
        assert(loud.error == "error: command failed: oops", loud.error);
        const quiet = runCustomCommand("!quiet", "/tmp", "test-model", 0, testBudget);
        assert(quiet.error == "error: command failed: out", quiet.error);
        const silent = runCustomCommand("!silent", "/tmp", "test-model", 0, testBudget);
        assert(silent.error == "error: command failed: exit code 42", silent.error);
        // Nothing of a failure reaches the model.
        assert(!loud.content.length && !quiet.content.length);
    }

    @("empty output is a skip, and stderr still reaches the terminal")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("empty", "#!/bin/sh\n", true);
        home.put("chatty", "#!/bin/sh\necho note >&2\n", true);

        const empty = runCustomCommand("!empty", "/tmp", "test-model", 0, testBudget);
        assert(empty.note == "command produced no output, skipping.", empty.note);
        assert(!empty.content.length && !empty.historyLabel.length);

        const chatty = runCustomCommand("!chatty", "/tmp", "test-model", 0, testBudget);
        assert(chatty.relay == "note\n", chatty.relay);
        assert(chatty.note == "command produced no output, skipping.", chatty.note);
    }

    @("the script gets the project root, the argument, and the model id")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("show", "#!/bin/sh\necho \"$1|$2|$MBAETE_MODEL\"\n", true);

        const base = realPathOf(buildPath(home.root, "project"));
        mkdirRecurse(base);
        const run = runCustomCommand("!show staging --dry-run", base, "qwen3.6-35b",
            0, testBudget);
        assert(run.content == base ~ "|staging --dry-run|qwen3.6-35b", run.content);

        const bare = runCustomCommand("!show", base, "qwen3.6-35b", 0, testBudget);
        assert(bare.content == base ~ "||qwen3.6-35b", bare.content);
    }

    @("a binary template is refused as not executable")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("binary", "\x00\x01\x02\x03binary data", false);

        const run = runCustomCommand("!binary", "/tmp", "test-model", 0, testBudget);
        assert(run.error == "error: command not executable: binary", run.error);
    }

    @("a script that outlives its budget is killed")
    unittest
    {
        const child = runChild(["/bin/sh", "-c", "sleep 30"], "/tmp", null, 1);
        assert(child.timedOut, "the deadline should have fired");
        assert(child.exited, "the child should be reaped");
        assert(!child.outText.length);
    }

    @("discovery offers what Tab would complete")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        home.put("greet", "#!/bin/sh\necho hi\n", true);
        home.put("context", "a prompt template", false);
        home.put("emoji", "a".replicate(511) ~ "\U0001F642 end", false);
        home.put("binary", "\x00\x01\x02binary data", false);
        home.put("dup.sh", "#!/bin/sh\necho a\n", true);
        home.put("dup.py", "#!/bin/sh\necho b\n", true);
        home.put(".hidden", "x", false);
        home.put("ask~", "x", false);
        home.put("ask.bak", "x", false);

        assert(discoverCommands() == ["context", "emoji", "greet"],
            discoverCommands().to!string);
    }

    @("the encoding gate names the byte a decoder names")
    unittest
    {
        const ubyte[] bad = [0xFF];
        assert(utf8ErrorAt(bad) == 0);
        const ubyte[] stray = ['a', 'b', 'c', 0xFF];
        assert(utf8ErrorAt(stray) == 3);
        const ubyte[] overlong = [0xC0, 0xAF];
        assert(utf8ErrorAt(overlong) == 0);
        const ubyte[] surrogate = [0xED, 0xA0, 0x80];
        assert(utf8ErrorAt(surrogate) == 0);
        const ubyte[] broken = [0xE2, 0x28, 0xA1];
        assert(utf8ErrorAt(broken) == 0);
        const ubyte[] cut = [0xF0];
        assert(utf8ErrorAt(cut) == 0);
        const ubyte[] pastEnd = ['a', 'b', 0xF0, 0x9F];
        assert(utf8ErrorAt(pastEnd) == 2);
        const ubyte[] good = [0xF0, 0x9F, 0x99, 0x82, 'h', 'i'];
        assert(utf8ErrorAt(good) == -1);
        // The tolerance only applies to a header the read filled whole.
        ubyte[headerBytes] header;
        header[] = 'a';
        header[headerBytes - truncationTolerance] = 0xFF;
        assert(utf8ErrorAt(header[]) == headerBytes - truncationTolerance);
        assert(utf8ErrorAt(header[0 .. headerBytes - 1])
            == headerBytes - truncationTolerance);
    }

    @("an encoding fault at the header's cut is forgiven only in a full header")
    unittest
    {
        auto home = CommandsHome.open();
        scope (exit)
            home.close();
        // 512 bytes: the fault sits where a read may have split a character.
        home.put("cut", "a".replicate(509) ~ "\xFF" ~ "aa", false);
        assert(looksLikeText(buildPath(home.commands, "cut")));
        // 511 bytes: nothing was cut, so the fault is the file's own.
        home.put("short", "a".replicate(509) ~ "\xFF" ~ "a", false);
        assert(!looksLikeText(buildPath(home.commands, "short")));
    }

    @("output is cut to the context that is left")
    unittest
    {
        CustomCommandRun run;
        run.content = "word ".replicate(4000);

        // Room to spare: nothing is cut and nothing is said.
        assert(fitToContext(run, 0, testBudget));
        assert(!run.warning.length);
        assert(run.content.length == "word ".replicate(4000).length);

        // Some room, not enough for all of it: cut on a token boundary.
        enum roomTokens = 64;
        const someRoom = fitToContext(run,
            testBudget - fitReserveBytes - roomTokens * bytesPerToken, testBudget);
        assert(someRoom);
        assert(run.warning == "command output truncated to fit context window.",
            run.warning);
        assert(countTokens(run.content) < 4000, countTokens(run.content).to!string);

        // No room at all: a warning, and nothing to inject.
        CustomCommandRun tight;
        tight.content = "word ".replicate(4000);
        assert(!fitToContext(tight, testBudget, testBudget));
        assert(tight.warning ==
            "not enough context headroom to inject command output.");
    }
}
