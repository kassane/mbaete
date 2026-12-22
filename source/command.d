/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.command;

import std.algorithm : max, min, sort, startsWith;
import std.array : join, split;
import std.ascii : isAlpha;
import std.conv : octal, to;
import core.time : MonoTime, dur;
import std.file : exists, getAttributes, isDir, isFile, mkdirRecurse, remove;
import std.format : format;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.path : buildPath, isAbsolute, relativePath;
import std.process : Redirect, environment, pipeProcess;
import std.random : uniform;
import std.string : fromStringz, indexOf, strip, toStringz, toLower;

import core.stdc.errno : EACCES, EINTR, ENOENT, errno;
import core.stdc.string : strerror;
import core.sys.posix.fcntl : F_DUPFD, O_CLOEXEC, O_CREAT, O_RDONLY, O_TRUNC,
    O_WRONLY, fcntl, open;
import core.sys.posix.poll : POLLIN, poll, pollfd;
import core.sys.posix.signal : SIGKILL, kill;
import core.sys.posix.sys.wait : WEXITSTATUS, WIFEXITED, WIFSIGNALED, WTERMSIG,
    WNOHANG, waitpid;
import core.sys.posix.unistd : _exit, chdir, close, dup2, execv, fork, pipe2,
    read, setsid, write;
import core.thread : Thread;

import mbaete.config : runtimeDirName;
import mbaete.mcp : saveLargeOutput;
import mbaete.sanitize : stripControls, stripEscapes;
import mbaete.tools : ToolContext, argOf, isTruthy, missingArg, realPathOf,
    typeErr, within;

/++
Command execution behind run_command, run_shell_command and run_python.

The child is spawned in its own session, so a timeout kills the whole tree
with one signal. Output is captured through a pipe, escape sequences are
dropped whole, a carriage return rewinds the line so a progress bar keeps
only its last frame, and control bytes go; full cursor emulation is not
ported, so a screen the program repaints cell by cell keeps its text as
written instead of as left. Results past the inline cap spill to a file
the same way MCP results do. Network jailing, command policy, the
interactive approval flow and cancellation are not ported; the whitelist
mode still refuses anything not named on the command line.
+/

/// Timeout ceiling, in seconds.
enum maxTimeout = 7200;
/// Default timeout, in seconds.
enum defaultTimeout = 30;
/// Output returned inline; past this the result spills to a file.
enum maxInlineOutput = 10 * 1024;
/// Retained output cap; past this the capture reports truncation.
enum maxFileOutput = 1 * 1024 * 1024;
/// Detached processes tracked at once.
enum maxBackgroundProcesses = 8;
/// After the process exits, how long the pipe's stragglers get before the
/// whole group is killed; the reference joins its reader twice at 2s.
enum postExitGraceSeconds = 2;
/// After a kill, how long the drain keeps reading before giving up.
enum killDrainSeconds = 2;
/// Directory the background logs live in, under the runtime dir.
enum backgroundDirName = "bg";
/// Fds the child closes before exec, everything it did not wire up.
enum inheritedFdCeiling = 4096;
/// PATH when the environment has none: the reference's os.defpath.
enum defaultPathEnv = ":/bin:/usr/bin";
/// Longest a capture waits between process checks, in milliseconds; the
/// reference backs its sleep off from 1ms to 100ms the same way.
enum maxPollSliceMs = 100;
/// The shell the string form runs under.
enum shellPath = "/bin/sh";
/// Bytes read per turn of the capture loop.
enum readChunkBytes = 4096;
/// Where a detached run's log lives and how it is named.
enum backgroundLogPrefix = "bg_";
/// Extension of a detached run's log file.
enum backgroundLogSuffix = ".log";
/// Random hex digits in a detached run's log name.
enum backgroundLogHexDigits = 12;

/// Detached runs still tracked, reaped whenever a slot count is asked.
private int[] backgroundPids;

/// The command tools' names: the shell one decides prefer-shell, the
/// interpreter one labels its own schema.
enum runShellToolName = "run_shell_command";
/// Tool name for the interpreter-run variant.
enum runPythonToolName = "run_python";
/// Tool name for the argv-run variant.
enum runCommandToolName = "run_command";

/// How a normalized call runs: exec an argv vector, or hand a string to sh.
private enum ExecutionMode
{
    argv,
    shell,
}

/// A command call after canonicalization.
private struct NormalizedCommand
{
    ExecutionMode mode;
    string[] argv;
    string command;
    string repairNote;
}

/// Python's int() over a JSON value: numbers convert (floats truncate),
/// numeric strings parse, bools count; anything else fails.
private bool tryPyInt(const(JSONValue) value, ref long seconds)
{
    switch (value.type)
    {
    case JSONType.integer:
        seconds = value.integer;
        return true;
    case JSONType.uinteger:
        seconds = value.uinteger > long.max ? long.max : cast(long) value.uinteger;
        return true;
    case JSONType.float_:
        // int(nan) and int(inf) raise in Python, so they must not reach
        // the cast.
        if (value.floating != value.floating || value.floating > long.max
            || value.floating < long.min)
            return false;
        seconds = cast(long) value.floating;
        return true;
    case JSONType.true_:
        seconds = 1;
        return true;
    case JSONType.false_:
        seconds = 0;
        return true;
    case JSONType.string:
        try
        {
            seconds = to!long(strip(value.str));
            return true;
        }
        catch (Exception)
            return false;
    default:
        return false;
    }
}

/// Keep a timeout within 1..maxTimeout; default when missing or not a
/// number, the reference's clamp_timeout.
private int clampTimeout(const(JSONValue) value)
{
    auto seconds = 0L;
    if (!tryPyInt(value, seconds))
        return defaultTimeout;
    return cast(int) max(1L, min(seconds, cast(long) maxTimeout));
}

/// Characters that only make sense to a shell.
enum shellChars = "|&;><$`\\\"'*?~#!{}()[]\n\r";

private bool hasShellChars(const(string) s)
{
    foreach (const c; s)
        if (indexOf(shellChars, c) >= 0)
            return true;
    return false;
}

/// True if p is a filesystem root: /, \, or X:\ (drive root).
private bool isRootPath(const(string) p)
{
    const s = strip(p);
    if (s == "/" || s == "\\")
        return true;
    return s.length == 3 && s[0].isAlpha && s[1] == ':' && (s[2] == '/' || s[2] == '\\');
}

private bool isSpaceChar(char c)
{
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

/// What may follow a root token: whitespace, a separator, or the end.
private bool isCdTerminator(char c)
{
    return isSpaceChar(c) || c == ';' || c == '&' || c == '|';
}

/// A lone root token at index j: nothing but a terminator behind it.
private bool isRootToken(const(string) s, size_t j)
{
    return j + 1 >= s.length || isCdTerminator(s[j + 1]);
}

/++
Match the reference cd-root scan: a `cd` at a statement start (the string
start or after ; & | with optional whitespace) pointing at a filesystem
root, with whitespace after `cd` and a terminator after the root.
+/
private bool mentionsCdRoot(const(string) command)
{
    const lc = command.toLower;
    size_t i = 0;
    while (i < lc.length)
    {
        if (lc[i .. $].startsWith("cd"))
        {
            size_t back = i;
            while (back > 0 && isSpaceChar(lc[back - 1]))
                --back;
            const statementStart = back == 0
                || lc[back - 1] == ';' || lc[back - 1] == '&' || lc[back - 1] == '|';
            if (statementStart)
            {
                size_t j = i + 2;
                if (j < lc.length && isSpaceChar(lc[j]))
                {
                    while (j < lc.length && isSpaceChar(lc[j]))
                        ++j;
                    if (j < lc.length)
                    {
                        if (lc[j] == '/' || lc[j] == '\\')
                        {
                            if (isRootToken(lc, j))
                                return true;
                        }
                        else if (j + 2 < lc.length && lc[j].isAlpha && lc[j + 1] == ':'
                            && (lc[j + 2] == '/' || lc[j + 2] == '\\')
                            && (j + 3 >= lc.length || isCdTerminator(lc[j + 3])))
                            return true;
                    }
                }
            }
        }
        ++i;
    }
    return false;
}

private string cdRootError(const(string) baseDir)
{
    return "error: accessing the filesystem root is not allowed. "
        ~ "The base directory for this project is: " ~ baseDir ~ " ";
}

private string jsonTypeName(const(JSONValue) v)
{
    switch (v.type)
    {
    case JSONType.null_:
        return "NoneType";
    case JSONType.float_:
        return "float";
    case JSONType.integer:
    case JSONType.uinteger:
        return "int";
    case JSONType.string:
        return "str";
    case JSONType.array:
        return "list";
    case JSONType.object:
        return "dict";
    case JSONType.true_:
    case JSONType.false_:
        return "bool";
    default:
        return "unknown";
    }
}

/// Python's repr for a short string, as it appears in error text.
private string pyRepr(const(string) s)
{
    return "'" ~ s ~ "'";
}

// ---------- normalize ----------

/// Every string of a JSON array; the caller has already checked them.
private string[] stringList(const(JSONValue)[] values)
{
    string[] list;
    foreach (ref const(JSONValue) value; values)
        list ~= value.str;
    return list;
}

/++
Canonicalize a command call the way the reference does, in four rules: an
argv array passes through (a shell call noting the mismatch), a
JSON-stringified argv array becomes one, a plain string runs under the
shell when the shell is allowed, and a string without shell metacharacters
splits into argv while one with them is refused. Returns null with `norm`
filled, or the error text the tool returns.
+/
private string normalizeCommandCall(const(JSONValue) command, bool preferShell,
    bool unrestricted, bool shellAllowed, const(string) toolName,
    out NormalizedCommand norm)
{
    if (command.type == JSONType.array)
    {
        foreach (i, ref const(JSONValue) arg; command.array)
            if (arg.type != JSONType.string)
                return format(
                    `error: "command" must be an array of strings; argument %s is %s`,
                    i + 1, jsonTypeName(arg));
        norm = NormalizedCommand(ExecutionMode.argv);
        norm.argv = stringList(command.array);
        if (preferShell)
            norm.repairNote =
                "run_shell_command received an argv array; "
                ~ "executed with run_command semantics";
        return null;
    }
    if (command.type != JSONType.string)
        return typeErr(toolName, "command", "a string or an array of strings");

    const text = command.str;
    try
    {
        const parsed = parseJSON(text);
        if (parsed.type == JSONType.array)
        {
            bool allStrings = true;
            foreach (ref const(JSONValue) value; parsed.array)
                if (value.type != JSONType.string)
                {
                    allStrings = false;
                    break;
                }
            if (allStrings)
            {
                norm = NormalizedCommand(ExecutionMode.argv);
                norm.argv = stringList(parsed.array);
                norm.repairNote = format(
                    "%s received a JSON-stringified argv array; "
                    ~ "converted to argv array", toolName);
                return null;
            }
        }
    }
    catch (JSONException)
    {
        // not JSON at all: a plain string, handled below
    }

    if (preferShell)
    {
        norm = NormalizedCommand(ExecutionMode.shell);
        norm.command = text;
        return null;
    }
    if (unrestricted && shellAllowed)
    {
        norm = NormalizedCommand(ExecutionMode.shell);
        norm.command = text;
        norm.repairNote =
            "run_command received a shell string; "
            ~ "executed with run_shell_command semantics";
        return null;
    }
    if (!hasShellChars(text))
    {
        norm = NormalizedCommand(ExecutionMode.argv);
        norm.argv = text.split();
        norm.repairNote = "run_command received a string; converted to argv array";
        return null;
    }
    return `error: "command" must be a JSON array of strings, not a single string.` ~ "\n"
        ~ `Wrong: "command": "grep -n pattern file.py"` ~ "\n"
        ~ `Right: "command": ["grep", "-n", "pattern", "file.py"]` ~ "\n"
        ~ "Each argument must be a separate element in the array.\n"
        ~ "Shell syntax (&&, |, >, 2>&1, etc.) is not supported — "
        ~ "run one command at a time.";
}

// ---------- spawning ----------

/// errno text the way python prints an OSError: `[Errno N] message`.
private string osErrorText(int errNo)
{
    return format("[Errno %s] %s", errNo, fromStringz(strerror(errNo)));
}

/++
Move a fd above the std slots the child rewrites with dup2. A parent that
closed its own stdin or stdout would otherwise hand out 0, 1 or 2 and
collide with them. Returns false only when the duplication itself failed.
+/
private bool liftAboveStd(ref int fd) @trusted
{
    if (fd > 2)
        return true;
    const lifted = fcntl(fd, F_DUPFD, 3);
    if (lifted < 0)
        return false;
    close(fd);
    fd = lifted;
    return true;
}

/++
Fork a child in its own session: stdin from /dev/null, stdout and stderr
to `outFd`, working directory `baseDir`, then exec `argv`. The exec-error
pipe is CLOEXEC, so a successful exec closes it and the parent reads EOF;
a failed one writes its errno first. Returns the pid, or -1 with errNo
set. Only async-signal-safe calls run between fork and exec, and argv is
built before it, so nothing allocates in the child.
+/
private int spawnChild(const(string[]) argv, const(string) baseDir,
    ref int outFd, out int errNo) @trusted
{
    immutable(char)*[] cargs;
    foreach (const arg; argv)
        cargs ~= toStringz(arg);
    cargs ~= null; // execv wants a NULL-terminated vector
    const baseDirZ = toStringz(baseDir);
    const devNullZ = toStringz("/dev/null");

    int[2] errPipe;
    if (pipe2(errPipe, O_CLOEXEC) != 0)
    {
        errNo = errno;
        return -1;
    }
    int nullFd = open(devNullZ, O_RDONLY);
    if (nullFd < 0)
    {
        errNo = errno;
        close(errPipe[0]);
        close(errPipe[1]);
        return -1;
    }
    if (!liftAboveStd(errPipe[1]) || !liftAboveStd(outFd)
        || !liftAboveStd(nullFd))
    {
        errNo = errno;
        close(errPipe[0]);
        close(errPipe[1]);
        close(nullFd);
        return -1;
    }

    const pid = fork();
    if (pid < 0)
    {
        errNo = errno;
        close(errPipe[0]);
        close(errPipe[1]);
        close(nullFd);
        return -1;
    }
    if (pid == 0)
    {
        // The child: setsid first, so a later kill(-pid) can only reach
        // this tree, then the fds the child keeps are wired up and every
        // fd the parent held is closed before the exec.
        // Linux's setsid returns the new session id, so only a negative
        // value is a failure; every wiring step reports its errno the same
        // way the exec failure below does.
        if (setsid() < 0 || chdir(baseDirZ) != 0
            || (nullFd != 0 && dup2(nullFd, 0) < 0)
            || (outFd != 1 && dup2(outFd, 1) < 0)
            || (outFd != 2 && dup2(outFd, 2) < 0))
        {
            const err = errno;
            write(errPipe[1], &err, err.sizeof);
            _exit(127);
        }
        for (int fd = 3; fd < inheritedFdCeiling; ++fd)
            if (fd != errPipe[1])
                close(fd);
        execv(cargs[0], cast(const(char)**) &cargs[0]);
        const err = errno;
        write(errPipe[1], &err, err.sizeof);
        _exit(127);
    }

    close(errPipe[1]);
    close(nullFd);
    errNo = 0;
    int reported = 0;
    size_t got;
    while (got < reported.sizeof)
    {
        const n = read(errPipe[0], (cast(ubyte*) &reported) + got,
            reported.sizeof - got);
        if (n > 0)
        {
            got += n;
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        break; // EOF: the exec succeeded and CLOEXEC closed the pipe
    }
    close(errPipe[0]);
    if (got == reported.sizeof)
    {
        errNo = reported;
        int status;
        waitpid(pid, &status, 0);
        return -1;
    }
    return pid;
}

/++
The wording for a child that never started. The argv runner names the
resolved program for the two cases python distinguishes by exception
type; the shell and interpreter runs get the generic errno text.
+/
private string startFailure(const(string) label, const(string) program,
    int errNo)
{
    if (program.length != 0)
    {
        if (errNo == ENOENT)
            return format(`error: command executable not found: "%s"`, program);
        if (errNo == EACCES)
            return format(`error: permission denied executing: "%s"`, program);
    }
    return format("error: failed to start %s: %s", label, osErrorText(errNo));
}

/++
Kill a process and its descendants. The child called setsid, so its
process group is the tree root and one group signal reaches all of it;
the plain kill covers a group that is already gone.
+/
private void killTree(int pid) @trusted
{
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL);
}

/// The child's exit status as python reports it: the code, or the
/// negated signal number when a signal took it down.
private int childReturnCode(int status) @trusted
{
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    if (WIFSIGNALED(status))
        return -WTERMSIG(status);
    return -1;
}

// ---------- capture ----------

/// Wait up to timeoutMs for data on fd: 1 ready, 0 timed out, -1 error.
private int pollFd(int fd, int timeoutMs) @trusted
{
    pollfd item;
    item.fd = fd;
    item.events = POLLIN;
    item.revents = 0;
    while (true)
    {
        const ready = poll(&item, 1, timeoutMs);
        if (ready < 0 && errno == EINTR)
            continue;
        return ready;
    }
}

/++
One read of whatever the writer left buffered; false means the write end
is gone. Bytes past the retained cap are counted as truncation and
dropped, but the pipe is still drained so a chatty child never blocks on
a full buffer.
+/
private bool readOnce(int fd, ref string sink, ref size_t retained,
    ref bool truncated) @trusted
{
    ubyte[readChunkBytes] chunk;
    const got = read(fd, chunk.ptr, chunk.length);
    if (got == 0)
        return false;
    if (got < 0)
        return errno == EINTR; // a real read error ends the stream
    const room = maxFileOutput > retained ? maxFileOutput - retained : 0;
    const take = min(cast(size_t) got, room);
    if (take != 0)
    {
        sink ~= cast(const(char)[]) chunk[0 .. take];
        retained += take;
    }
    if (cast(size_t) got > take)
        truncated = true;
    return true;
}

/++
Drain until the writer closes or the budget runs out; false means the
pipe is still open, which happens when a grandchild inherited it.
+/
private bool drainToEof(int fd, ref string sink, ref size_t retained,
    ref bool truncated, int seconds) @trusted
{
    const deadline = MonoTime.currTime + dur!"seconds"(seconds);
    while (true)
    {
        const ready = pollFd(fd, maxPollSliceMs);
        if (ready > 0)
        {
            if (!readOnce(fd, sink, retained, truncated))
                return true;
            continue;
        }
        if (MonoTime.currTime >= deadline)
            return false;
    }
}

/++
Rewrite the text the way a terminal would: a carriage return moves the
cursor to the line start and later bytes overwrite in place, so a
progress bar keeps only its last frame instead of concatenating every
repaint. A return before a newline is a line ending, and one at the very
end only moves the cursor, so neither erases anything.
+/
private string collapseCr(const(string) text)
{
    char[] line;
    size_t column;
    string done;
    foreach (i, const char c; text)
    {
        if (c == '\r')
        {
            if (i + 1 < text.length && text[i + 1] == '\n')
                continue; // CRLF: the line ends, nothing rewinds
            column = 0;
            continue;
        }
        if (c == '\n')
        {
            done ~= line;
            done ~= '\n';
            line.length = 0;
            column = 0;
            continue;
        }
        if (column < line.length)
            line[column] = c;
        else
            line ~= c;
        ++column;
    }
    return (done ~ line).idup;
}

/// Escape sequences first, since they hide the text a control strip would
/// leave behind, then the carriage-return rewind, then the control bytes.
private string sanitizeCommandOutput(const(string) raw)
{
    return stripControls(collapseCr(stripEscapes(raw)));
}

/++
Wait for the child to exit or the deadline to hit, drain what is left,
then assemble the tool result: status line, sanitized output, the
truncation note, and a spill file past the inline cap. A descendant that
still holds the pipe after the exit gets a grace period, then the group
is killed and the drain repeats; the reference joins its reader twice at
two seconds each. Detached runs are reaped on the way, so a `kill -0`
loop over a background PID sees it disappear when it should.
+/
private string captureProcess(int pid, int readFd, int timeoutSeconds,
    const(string) baseDir) @trusted
{
    string sink;
    size_t retained;
    bool truncated;
    bool eof;
    string status;
    int childReturn = -1;
    long sliceMs = 1;
    const deadline = MonoTime.currTime + dur!"seconds"(timeoutSeconds);

    while (true)
    {
        if (eof)
            Thread.sleep(dur!"msecs"(sliceMs));
        else
        {
            const ready = pollFd(readFd, cast(int) sliceMs);
            if (ready > 0)
                eof = !readOnce(readFd, sink, retained, truncated);
            else if (ready < 0)
                eof = true; // the pipe itself failed; wait for the child
        }

        cast(void) reapBackgrounds();
        int statusWord;
        const reaped = waitpid(pid, &statusWord, WNOHANG);
        if (reaped == pid)
        {
            childReturn = childReturnCode(statusWord);
            break;
        }
        if (MonoTime.currTime >= deadline)
        {
            killTree(pid);
            waitpid(pid, &statusWord, 0);
            status = format("error: command timed out after %ss", timeoutSeconds);
            break;
        }
        sliceMs = min(sliceMs * 2, maxPollSliceMs);
    }

    if (!eof)
    {
        if (!drainToEof(readFd, sink, retained, truncated,
                postExitGraceSeconds))
        {
            killTree(pid);
            cast(void) drainToEof(readFd, sink, retained, truncated, killDrainSeconds);
        }
    }
    close(readFd);

    const output = sanitizeCommandOutput(sink);
    if (status.length == 0 && childReturn != 0)
        status = format("Exit code: %s", childReturn);

    string[] parts;
    if (status.length != 0)
        parts ~= status;
    if (output.length != 0)
        parts ~= output;
    if (truncated)
        parts ~= "[output truncated at 1MB]";
    string result = parts.length != 0 ? join(parts, "\n") : "(no output)";

    if (result.length > maxInlineOutput)
    {
        auto saved = false;
        const notice = saveLargeOutput(result, baseDir, null, truncated, "",
            saved);
        // A failed write hands back the capped text with the status line
        // already on top; only the summary notice needs it added.
        result = saved && status.length != 0 ? status ~ "\n" ~ notice : notice;
    }
    return result;
}

// ---------- detached runs ----------

/++
Reap the detached runs that finished and return how many still live.
Called for the slot count and on every capture wait, so a background PID
the model is looping on disappears the moment it is really gone.
+/
private int reapBackgrounds() @trusted
{
    int alive;
    size_t kept;
    foreach (const pid; backgroundPids)
    {
        int status;
        if (waitpid(pid, &status, WNOHANG) == 0)
        {
            backgroundPids[kept++] = pid;
            ++alive;
        }
    }
    backgroundPids.length = kept;
    return alive;
}

/++
Create the log a detached run writes to: `.mbaete/bg/bg_<12 hex>.log`,
with the path shown relative to the base directory when it sits under it.
Returns null with the handles filled, or the error text.
+/
private string openBackgroundLog(const(string) baseDir, out string logPath,
    out string logRel, out int fd)
{
    const dir = buildPath(baseDir, runtimeDirName, backgroundDirName);
    try
    {
        if (!exists(dir))
            mkdirRecurse(dir);
    }
    catch (Exception e)
        return format("error: failed to create background log directory: %s",
            e.msg);
    logPath = buildPath(dir, format("%s%0*x%s", backgroundLogPrefix,
            backgroundLogHexDigits, uniform(0L, 1L << (4 * backgroundLogHexDigits)),
            backgroundLogSuffix));
    fd = open(toStringz(logPath), O_WRONLY | O_CREAT | O_TRUNC, octal!644);
    if (fd < 0)
        return format("error: failed to open background log file: %s",
            osErrorText(errno));
    try
    {
        const abs = realPathOf(logPath);
        const rel = relativePath(abs, realPathOf(baseDir));
        logRel = rel.startsWith("..") ? abs : rel;
    }
    catch (Exception)
        logRel = logPath;
    return null;
}

/// The result a detached run reports back.
private string backgroundResult(int pid, const(string) logRel)
{
    return format(
        "Started background process.\nPID: %s\nLog: %s\n"
        ~ "The process runs detached; stdout and stderr are appended to the "
        ~ "log file. Use read_file on the log to inspect output, or shell "
        ~ "tools (kill, ps) to manage the process. To wait for it to exit, "
        ~ "run one command that loops until the PID is gone, with a timeout "
        ~ "that covers the job. Do not poll with repeated short sleeps.",
        pid, logRel);
}

/// Best-effort delete of a log whose spawn never happened.
private void removeQuietly(const(string) path)
{
    try
    {
        if (exists(path))
            remove(path);
    }
    catch (Exception)
    {
    }
}

// ---------- lookup ----------

/// PATH for the child, falling back to the reference's os.defpath.
private string searchPath()
{
    const path = environment.get("PATH");
    return path is null ? defaultPathEnv : path;
}

/// The first executable named `name` on `searchPath`, or null.
private string whichOnPath(const(string) name, const(string) searchPath)
{
    foreach (const entry; searchPath.split(':'))
    {
        const candidate = buildPath(entry.length != 0 ? entry : ".", name);
        if (isExecutableFile(candidate))
            return candidate.idup;
    }
    return null;
}

/// A file shutil.which would accept: a regular file with an execute bit
/// set for somebody.
private bool isExecutableFile(const(char)[] path)
{
    try
    {
        if (!exists(path) || !isFile(path))
            return false;
        return (getAttributes(path) & octal!111) != 0;
    }
    catch (Exception)
        return false;
}

/// Seconds /copy waits on the clipboard utility before killing it.
enum clipboardTimeoutSeconds = 5;
/// Milliseconds between the polls of that wait.
enum clipboardPollMs = 20;

/++
Copy `text` to the system clipboard, best-effort and platform-dependent
the way the reference's /copy is: pbcopy where the platform has it, then
wl-copy and xclip. Returns null once the utility took the text, or the
message to show the user.
+/
// @trusted like captureProcess: the waitpid status word needs the local's
// address, which -preview=safer bans in default-safe code.
string copyToClipboard(const(string) text) @trusted
{
    if (!text.length)
        return "nothing to copy — no output yet.";

    string[] args;
    version (OSX)
        args = ["pbcopy"];
    else
    {
        const path = searchPath();
        if (whichOnPath("wl-copy", path).length)
            args = ["wl-copy"];
        else if (whichOnPath("xclip", path).length)
            args = ["xclip", "-selection", "clipboard"];
        else
            return "no clipboard utility found (install xclip or wl-clipboard).";
    }

    try
    {
        auto pipes = pipeProcess(args, Redirect.stdin);
        pipes.stdin.rawWrite(text);
        pipes.stdin.close();

        const deadline = MonoTime.currTime + dur!"seconds"(clipboardTimeoutSeconds);
        while (true)
        {
            int statusWord;
            const reaped = waitpid(pipes.pid.processID, &statusWord, WNOHANG);
            if (reaped == pipes.pid.processID)
            {
                if (WIFEXITED(statusWord) && WEXITSTATUS(statusWord) == 0)
                    return null;
                return format("clipboard copy failed: exit code %s",
                    WIFEXITED(statusWord) ? WEXITSTATUS(statusWord) : -1);
            }
            if (MonoTime.currTime >= deadline)
            {
                killTree(pipes.pid.processID);
                waitpid(pipes.pid.processID, &statusWord, 0);
                return format("clipboard copy failed: timed out after %ss",
                    clipboardTimeoutSeconds);
            }
            Thread.sleep(dur!"msecs"(clipboardPollMs));
        }
    }
    catch (Exception e)
        return format("clipboard copy failed: %s", e.msg);
}

/++
Whitelist mode's startup check, the reference's resolve_commands: every
name must be on PATH and must resolve outside the workspace, so the model
cannot edit a script and then run it. Returns name -> absolute path, or
throws with the message the run fails on.
+/
string[string] resolveCommands(const(string[]) names, const(string) baseDir)
{
    const base = realPathOf(baseDir);
    const path = searchPath();
    string[] sorted;
    foreach (const name; names)
        if (name.strip.length)
            sorted ~= name.strip;
    sort(sorted);
    string[string] resolved;
    foreach (const name; sorted)
    {
        const found = whichOnPath(name, path);
        if (found.length == 0)
            throw new Exception(format("command %s not found on PATH",
                    pyRepr(name)));
        const abs = realPathOf(found);
        if (within(abs, base))
            throw new Exception(format(
                    "command %s resolves to %s, which is inside base directory "
                    ~ "%s. Commands inside the workspace can be modified by "
                    ~ "the model.", pyRepr(name), abs, base));
        resolved[name] = abs;
    }
    return resolved;
}

/// The whitelist as the errors show it: sorted names, or (none).
private string allowedList(const(string[string]) resolved)
{
    if (resolved.length == 0)
        return "(none)";
    string[] names;
    foreach (name; resolved.keys)
        names ~= name;
    sort(names);
    return join(names, ", ");
}

/++
The interpreter run_python drives. The reference runs snippets on its own
interpreter; we are not python, so python3 comes first and python after,
both from the child's PATH.
+/
private string findPython()
{
    const path = searchPath();
    const three = whichOnPath("python3", path);
    return three.length != 0 ? three : whichOnPath("python", path);
}

// ---------- runners ----------

/++
Fork `argv` in its own session and either capture its output or detach it
to a background log. `label` names the child when the start fails for a
generic reason; `program` is the resolved path the argv runner reports
ENOENT and EACCES against, empty for the shell and interpreter runs.
+/
private string spawnRun(const(string[]) argv, const(string) baseDir,
    int timeoutSeconds, bool background, const(string) label,
    const(string) program) @trusted
{
    int readFd = -1;
    int outFd = -1;
    string logPath;
    string logRel;
    if (background)
    {
        if (auto err = openBackgroundLog(baseDir, logPath, logRel, outFd))
            return err;
    }
    else
    {
        int[2] ends;
        // CLOEXEC so the exec cannot leak the ends into a grandchild; the
        // child's dup2 to 1 and 2 clears the flag on the copies it keeps.
        if (pipe2(ends, O_CLOEXEC) != 0)
            return startFailure(label, program, errno);
        outFd = ends[1];
        readFd = ends[0];
    }

    int errNo;
    const pid = spawnChild(argv, baseDir, outFd, errNo);
    close(outFd);
    if (pid < 0)
    {
        if (readFd >= 0)
            close(readFd);
        if (background)
            removeQuietly(logPath);
        return startFailure(label, program, errNo);
    }
    if (background)
    {
        backgroundPids ~= pid;
        return backgroundResult(pid, logRel);
    }
    return captureProcess(pid, readFd, timeoutSeconds, baseDir);
}

/// Execute an argv-form command and return its output.
private string runArgv(const(string[]) argv, bool unrestricted,
    const(string[string]) resolvedCommands, const(string) baseDir,
    int timeoutSeconds, bool background)
{
    if (argv.length == 0)
        return "error: run_command requires a non-empty 'command' array, e.g. "
            ~ `["ls", "-la"] or ["git", "status"]. The first element is the `
            ~ "program name, remaining elements are its arguments.";

    if (argv[0].toLower == "cd")
    {
        const target = argv.length > 1 ? argv[1] : "";
        if (isRootPath(target))
            return cdRootError(baseDir);
    }
    if (!exists(baseDir))
        return "error: base directory does not exist: " ~ baseDir;
    if (!isDir(baseDir))
        return "error: base directory is not a directory: " ~ baseDir;

    const cmdName = argv[0];
    const hasPath = indexOf(cmdName, '/') >= 0 || indexOf(cmdName, '\\') >= 0;
    string resolvedPath;
    if (unrestricted)
    {
        if (hasPath)
        {
            const candidate = isAbsolute(cmdName) ? cmdName
                : buildPath(baseDir, cmdName);
            resolvedPath = realPathOf(candidate);
        }
        else
        {
            const found = whichOnPath(cmdName, searchPath());
            if (found.length == 0)
                return format("error: command not found on PATH: %s",
                    pyRepr(cmdName));
            resolvedPath = realPathOf(found);
        }
    }
    else
    {
        if (hasPath)
            return format(
                "error: command must be a bare name, not a path: %s. "
                ~ "Allowed commands: %s", pyRepr(cmdName),
                allowedList(resolvedCommands));
        const hit = cmdName in resolvedCommands;
        if (hit is null)
            return format("error: command %s is not allowed. Allowed commands: %s",
                pyRepr(cmdName), allowedList(resolvedCommands));
        resolvedPath = *hit;
    }

    string[] full;
    full ~= resolvedPath;
    full ~= argv[1 .. $];
    return spawnRun(full, baseDir, timeoutSeconds, background, "command",
        resolvedPath);
}

/// Execute a shell string via sh -c and return its captured output.
private string runShell(const(string) command, const(string) baseDir,
    int timeoutSeconds, bool background)
{
    if (!exists(baseDir))
        return "error: base directory does not exist: " ~ baseDir;
    if (!isDir(baseDir))
        return "error: base directory is not a directory: " ~ baseDir;
    if (mentionsCdRoot(command))
        return cdRootError(baseDir);

    string[] argv;
    argv ~= shellPath;
    argv ~= "-c";
    argv ~= command;
    return spawnRun(argv, baseDir, timeoutSeconds, background,
        "shell command", null);
}

// ---------- entries ----------

/++
run_command and run_shell_command: pull the arguments, normalize, then
execute. The availability gate lives in dispatch (tools.d); everything
after it is here.
+/
string runCommandCall(const(string) name, const(JSONValue) args,
    const(ToolContext) ctx)
{
    auto command = argOf(args, "command");
    if (command is null)
        return missingArg(name, "command");
    const preferShell = name == runShellToolName;
    NormalizedCommand norm;
    if (auto err = normalizeCommandCall(*command, preferShell,
            ctx.commandsUnrestricted, ctx.shellAllowed, name, norm))
        return err;

    int timeoutSeconds = defaultTimeout;
    auto timeout = argOf(args, "timeout");
    if (timeout !is null)
        timeoutSeconds = clampTimeout(*timeout);

    bool background;
    auto bg = argOf(args, "background");
    if (bg !is null && bg.type != JSONType.null_)
        background = isTruthy(*bg);

    // The reference always runs a shell call's argv form unrestricted.
    const unrestricted = preferShell || ctx.commandsUnrestricted;

    string result;
    string capacityNote;
    if (background && reapBackgrounds() >= maxBackgroundProcesses)
    {
        background = false;
        capacityNote = format(
            "background slot limit reached (%s processes already running); "
            ~ "ran in foreground", maxBackgroundProcesses);
    }
    if (norm.mode == ExecutionMode.shell)
        result = runShell(norm.command, ctx.baseDir, timeoutSeconds, background);
    else
        result = runArgv(norm.argv, unrestricted, ctx.resolvedCommands,
            ctx.baseDir, timeoutSeconds, background);

    if (norm.repairNote.length != 0)
        result = format("%s\n(auto-corrected: %s)", result, norm.repairNote);
    if (capacityNote.length != 0)
        result = format("%s\n(note: %s)", result, capacityNote);
    return result;
}

/// run_python: the availability gate is dispatch's; the timeout parse,
/// the interpreter hunt and the capture are here.
string runPythonCall(const(JSONValue) args, const(ToolContext) ctx)
{
    auto code = argOf(args, "code");
    if (code is null || code.type != JSONType.string)
        return "error: run_python tool requires 'code' as a string";
    if (code.str.strip().length == 0)
        return "error: run_python tool requires non-empty 'code'";

    int timeoutSeconds = defaultTimeout;
    auto timeout = argOf(args, "timeout");
    if (timeout !is null)
    {
        auto seconds = 0L;
        if (!tryPyInt(*timeout, seconds))
            return "error: timeout must be an integer";
        timeoutSeconds = cast(int) max(1L, min(seconds, cast(long) maxTimeout));
    }

    const interpreter = findPython();
    if (interpreter.length == 0)
        return "error: no Python interpreter is available";
    if (!exists(ctx.baseDir))
        return "error: base directory does not exist: " ~ ctx.baseDir;
    if (!isDir(ctx.baseDir))
        return "error: base directory is not a directory: " ~ ctx.baseDir;

    string[] argv;
    argv ~= interpreter;
    argv ~= "-c";
    argv ~= code.str;
    return spawnRun(argv, ctx.baseDir, timeoutSeconds, false,
        "python interpreter", null);
}

version (unittest)
{
    import std.array : replace;
    import std.file : rmdirRecurse, tempDir;
    import std.uuid : randomUUID;

    /// Fresh workspace for one command test; the caller removes it.
    private string commandScratch()
    {
        auto dir = buildPath(tempDir(), "mbaete-command-"
                ~ randomUUID().toString.replace("-", ""));
        mkdirRecurse(dir);
        return realPathOf(dir);
    }

    /// Remove a scratch workspace; a leftover log must not fail the test.
    private void removeScratch(const(string) dir)
    {
        try
            rmdirRecurse(dir);
        catch (Exception)
        {
        }
    }

    /// A context in the unrestricted mode, the one that runs anything.
    private ToolContext fullContext(const(string) dir)
    {
        auto ctx = ToolContext(dir);
        ctx.commandsUnrestricted = true;
        ctx.shellAllowed = true;
        return ctx;
    }

    @("run_command captures the output of an argv call")
    unittest
    {
        const dir = commandScratch();
        scope (exit)
            removeScratch(dir);
        // The trailing newline is the program's, kept as written.
        const result = runCommandCall("run_command",
            parseJSON(`{"command":["echo","hi"]}`), fullContext(dir));
        assert(result == "hi\n", result);
    }

    @("a restricted mode refuses names it was not given")
    unittest
    {
        const dir = commandScratch();
        scope (exit)
            removeScratch(dir);
        auto ctx = ToolContext(dir);
        const refused = runCommandCall("run_command",
            parseJSON(`{"command":["ls"]}`), ctx);
        assert(refused ==
            "error: command 'ls' is not allowed. Allowed commands: (none)",
            refused);
        // A string without shell characters still splits, and the repair
        // note trails the refusal it could not avoid.
        const asSplit = runCommandCall("run_command",
            parseJSON(`{"command":"echo hi"}`), ctx);
        assert(asSplit.startsWith(
            "error: command 'echo' is not allowed. Allowed commands: (none)"),
            asSplit);
        assert(indexOf(asSplit, "(auto-corrected: run_command received a "
                ~ "string; converted to argv array)") >= 0, asSplit);
        // A string with shell characters is refused outright.
        const asShell = runCommandCall("run_command",
            parseJSON(`{"command":"echo hi | wc"}`), ctx);
        assert(asShell.startsWith(
            `error: "command" must be a JSON array of strings, not a single string.`),
            asShell);
    }

    @("cd into the filesystem root is refused")
    unittest
    {
        const dir = commandScratch();
        scope (exit)
            removeScratch(dir);
        const argvForm = runCommandCall("run_command",
            parseJSON(`{"command":["cd","/"]}`), fullContext(dir));
        assert(indexOf(argvForm, "accessing the filesystem root is not allowed") >= 0,
            argvForm);
        const shellForm = runCommandCall("run_shell_command",
            parseJSON(`{"command":"cd / && pwd"}`), fullContext(dir));
        assert(indexOf(shellForm, "accessing the filesystem root is not allowed") >= 0,
            shellForm);
    }

    @("a timeout kills the process and reports it")
    unittest
    {
        const dir = commandScratch();
        scope (exit)
            removeScratch(dir);
        const result = runCommandCall("run_command",
            parseJSON(`{"command":["sleep","30"],"timeout":1}`), fullContext(dir));
        assert(result == "error: command timed out after 1s", result);
    }

    @("a detached run disappears from the reaper when it exits")
    unittest
    {
        const dir = commandScratch();
        scope (exit)
            removeScratch(dir);
        const started = runCommandCall("run_command",
            parseJSON(`{"command":["sleep","0.3"],"background":true}`),
            fullContext(dir));
        assert(started.startsWith("Started background process."), started);
        assert(indexOf(started, "PID: ") > 0, started);
        assert(indexOf(started, "Log: ") > 0, started);

        bool gone;
        foreach (_; 0 .. 100) // ten seconds of budget
        {
            if (reapBackgrounds() == 0)
            {
                gone = true;
                break;
            }
            Thread.sleep(dur!"msecs"(100));
        }
        assert(gone, "background child never reaped");
    }
}
