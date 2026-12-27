/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.tools;

import openai : ChatMessage;
import std.algorithm : any, sort;
import std.array : join, replace, split;
import std.conv : to;
import std.ascii : isAlpha, isDigit, isHexDigit;
import std.datetime : Clock, UTC;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;
import std.base64 : Base64;
import std.file : DirEntry, FileException, SpanMode, append, dirEntries, exists,
    getcwd, getSize, isDir, isFile, isSymlink, mkdirRecurse, read, readLink, rename,
    rmdirRecurse, write;
import std.format : format;
import std.json : JSONException, JSONType, JSONValue, toJSON;
import std.path : baseName, buildNormalizedPath, buildPath, dirName,
    extension, globMatch, isAbsolute, relativePath;
import std.process : environment;
import std.regex : Regex, matchFirst, regex;
import std.stdio : File, KeepTerminator;
import std.string : indexOf, lastIndexOf, startsWith, strip, toLower;
import std.utf : validate;
import mbaete.command : defaultTimeout, maxTimeout, runCommandCall,
    runCommandToolName, runPythonCall, runPythonToolName, runShellToolName;
import mbaete.config : homeEnv, projectConfigFileName, runtimeDirName;
import mbaete.edit : EditError, replaceContent, splitTextLines;
import mbaete.fetch : fetchTool;
import mbaete.goal : GoalState, budgetGateDecision, completeGoal,
    completeGoalTool;
import mbaete.loops : LoopRegistry;
import mbaete.mcp : McpClient, mcpToolPrefix;
import mbaete.memory : memoryRelPath;
import mbaete.outline : maxOutlineFiles, outlineTool;
import mbaete.skills : SkillInfo, activateSkill, skillNames, useSkillToolName;
import mbaete.snapshot : SnapshotState;
import mbaete.summaries : SummaryState;
import mbaete.thinking : ThinkingState;
import mbaete.todo : TodoState;
import mbaete.tracker : FileAccessTracker;

/++
Tool implementations behind the agent loop: path resolution inside the
workspace, file reads/writes with checksum guards, the trash, glops and
regex search, plus the dispatch switch and the schemas advertised to the
model. Refusals come back as `error: ...` strings, never exceptions.
+/

enum defaultMaxOutputBytes = 50 * 1024;
/// Default cap on read_file lines when --max-output-lines is absent.
enum defaultMaxReadLines = 2000;
/// Longest line read_file prints before it is cut off.
enum maxLineLength = 2000;
/// Bytes read from the head to decide whether a file is binary.
enum binaryCheckBytes = 8 * 1024;
/// Extensions view_image accepts, mapped to the MIME type it stashes.
immutable string[string] imageMime = [
    ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
    ".gif": "image/gif", ".webp": "image/webp", ".bmp": "image/bmp",
];
/// Largest image view_image reads; bigger ones are refused, not stashed.
enum maxImageBytes = 20 * 1024 * 1024;
/// Text an injected image turn carries, with or without a question.
enum imageSyntheticPrefix = "[image]";
/// Question asked when a batch of stashed images carries none.
enum imageDefaultQuestion = "Describe and analyze the attached image(s).";
/// One read_multiple_files call may request at most this many entries.
enum maxReadFiles = 20;
/// Hex characters kept from a file's SHA-256 checksum.
enum checkSumHexLen = 8;
/// Rows list_files returns at most.
enum maxListResults = 100;
/// Directory entries list_files walks before it stops.
enum maxListWalkEntries = 20_000;
/// Matches grep reports at most.
enum maxGrepMatches = 100;
/// Files grep scans at most.
enum maxGrepFiles = 20_000;
/// Context lines grep shows around a match.
enum maxGrepContextLines = 100;
/// Longest grep line considered before it is skipped.
enum maxGrepLineChars = 8 * 1024 * 1024;

/// Seconds a trashed file survives before it is swept.
enum trashMaxAgeSeconds = 7 * 24 * 3600;
/// Bytes the trash holds before the oldest entries are dropped.
enum trashMaxBytes = 50 * 1024 * 1024;
/// Directory the trash writes to, inside the runtime directory.
enum trashDirName = "trash";
/// Index file recording what the trash holds.
enum trashIndexName = "index.jsonl";
/// Transcript file a session appends to, relative to the project root.
enum historyRelPath = "HISTORY.md";
/// Path read_file resolves against when no argument names one.
enum defaultReadPath = ".";

/// Which files a tool call may touch.
enum FilesMode
{
    unrestricted, /// only the filesystem root itself is blocked
    sandbox, /// base directory plus explicitly granted extra roots
    runtime, /// .mbaete/ only
}

/// One image view_image stashed, waiting for the next turn's request.
struct StashedImage
{
    string dataUrl; /// Image as a data URL.
    string question; /// Question asked with it, or null.
}

/// Images view_image has loaded and the loop has not attached yet.
class ImageStash
{
    StashedImage[] items; /// Stashed images, oldest first.
}

/// Everything a tool call needs beyond its arguments: where paths resolve
/// against and which roots are reachable.
struct ToolContext
{
    string baseDir; /// Directory relative paths resolve against.
    FilesMode mode = FilesMode.sandbox; /// Which roots the sandbox grants.
    string[] extraReadRoots; /// Additional roots readable beyond baseDir.
    string[] extraWriteRoots; /// Additional roots writable beyond baseDir.
    /// Byte cap per tool result; --max-output-kb sets it.
    size_t maxOutputBytes = defaultMaxOutputBytes;
    /// Default read_file line window; --max-output-lines sets it.
    long maxReadLines = defaultMaxReadLines;
    /// Connected MCP client, or null when none is configured.
    McpClient mcp;
    /// Discovered skills behind use_skill; empty when discovery is off.
    SkillInfo[string] skills;
    /// Read-before-write guard; null when --no-read-guard turns it off.
    FileAccessTracker tracker;
    /// think history; null until a session creates it.
    ThinkingState thinking;
    /// todo checklist; same lifecycle as thinking.
    TodoState todo;
    /// Snapshot checkpoint state; created with every session.
    SnapshotState snapshot;
    /// Images view_image staged for the next turn; created with every session.
    ImageStash images;
    /// Rolling summaries of old turns; only when proactive_summaries is on.
    SummaryState summaries;
    /// The session's goal: what it is driving at and what it has spent.
    /// Created with every session; isolated forks carry a fresh empty one.
    GoalState goal;
    /// Box around the session's message array: a restore splices it in place.
    ChatMessage[]* messagesBox;
    /// Background loops /loop registers; fired between REPL commands.
    LoopRegistry loops;
    /// Command mode: anything runs when true, only the names in
    /// `resolvedCommands` when false, and nothing at all when that is empty.
    bool commandsUnrestricted;
    /// Shell strings allowed; the full mode sets it, the whitelist does not.
    bool shellAllowed;
    /// Whitelist mode: command name -> absolute path, resolved at startup.
    string[string] resolvedCommands;
    /// Tool names this context may dispatch; empty allows every tool a
    /// request offers. A restricted loop sets it so a model that invents
    /// a call outside its schemas still gets the refusal.
    const(string)[] allowedTools;
}

/++
The MCP client a context carries. The cast is confined here: the loop
passes `const ToolContext` down while a call drives the client's buffers.
+/
private McpClient mcpClientOf(const(ToolContext) ctx) @trusted
{
    return cast(McpClient) ctx.mcp;
}

/++
The read-before-write tracker a context carries. Same confinement as
`mcpClientOf`: the loop hands `const ToolContext` down while recording
mutates the tracker's sets.
+/
private FileAccessTracker trackerOf(const(ToolContext) ctx) @trusted
{
    return cast(FileAccessTracker) ctx.tracker;
}

/++
The think history a context carries. Same confinement as `trackerOf`:
the loop hands `const ToolContext` down while a step appends history.
+/
private ThinkingState thinkingOf(const(ToolContext) ctx) @trusted
{
    return cast(ThinkingState) ctx.thinking;
}

/// The todo list a context carries; same confinement as `thinkingOf`.
private TodoState todoOf(const(ToolContext) ctx) @trusted
{
    return cast(TodoState) ctx.todo;
}

/++
The refusal a restricted loop gives a tool outside its allowlist: the
name, then the tools that run here, sorted the way the message promises.
+/
string toolDenied(const(string) name, const(const(string)[]) allowed)
{
    auto names = allowed.dup;
    names.sort();
    return format("error: tool '%s' is not available in this isolated run; "
        ~ "available tools: %s", name, names.join(", "));
}

/++
The session's message array as a box; same confinement as `mcpClientOf`:
the loop hands a const context down while a restore splices in place.
+/
private ChatMessage[]* messagesBoxOf(const(ToolContext) ctx) @trusted
{
    return cast(ChatMessage[]*) ctx.messagesBox;
}

/++
The snapshot state a context carries. Public because the loop touches it
directly (dirty marking after each executed call, prompt injection per
turn); the const cast is confined here, as in `thinkingOf`.
+/
SnapshotState snapshotOf(const(ToolContext) ctx) @trusted
{
    return cast(SnapshotState) ctx.snapshot;
}

/// The staged images a context carries; same confinement as `snapshotOf`.
ImageStash imageStashOf(const(ToolContext) ctx) @trusted
{
    return cast(ImageStash) ctx.images;
}

/// The rolling summaries a context carries; same confinement as `snapshotOf`.
SummaryState summariesOf(const(ToolContext) ctx) @trusted
{
    return cast(SummaryState) ctx.summaries;
}

/// The goal state a context carries; same confinement as `snapshotOf`.
GoalState goalOf(const(ToolContext) ctx) @trusted
{
    return cast(GoalState) ctx.goal;
}

/// Path escape or bad path argument; rendered as `error: <msg>` by callers.
class PathError : Exception
{
    /// Stores the message the callers render.
    this(string msg)
    {
        super(msg);
    }
}

/// Project config files the agent must never touch (case-insensitive,
/// since macOS and Windows filesystems are).
private bool isProtectedConfig(const(string) resolved)
{
    auto name = baseName(resolved).toLower;
    return name == projectConfigFileName || name == "mcp.json";
}

/// SHA-256 hex, first 8 chars: the checksum trailer read_file, write_file
/// and edit_file pass around.
string checksumOf(const(ubyte)[] data)
{
    return sha256Of(data).toHexString!(LetterCase.lower)[0 .. checkSumHexLen].idup;
}

/// std.file.read returns void[]; the cast to bytes is trusted because the
/// slice length comes from the allocator, not from user data.
private ubyte[] readBytes(const(string) path) @trusted
{
    return cast(ubyte[]) read(path);
}

/// Checksum of a file on disk, empty when it cannot be read.
private string computeChecksum(const(string) path)
{
    try
        return checksumOf(readBytes(path));
    catch (Exception)
        return null;
}

/// Display clip for long lines: cut to the cap and state what is missing,
/// so a model cannot take the visible prefix for the whole line.
string clipLine(const(char)[] line)
{
    size_t chars;
    try
        chars = countChars(line);
    catch (Exception)
        chars = line.length;
    if (chars <= maxLineLength)
        return line.idup;
    auto head = takeChars(line, maxLineLength);
    auto omitted = chars - maxLineLength;
    return head ~ format(" [+%s char%s]", omitted, omitted == 1 ? "" : "s");
}

private size_t countChars(const(char)[] s)
{
    size_t i = 0;
    size_t n = 0;
    while (i < s.length)
    {
        auto j = i;
        try
        {
            import std.utf : decode;

            decode(s, j);
        }
        catch (Exception)
            j = i + 1;
        i = j;
        ++n;
    }
    return n;
}

private string takeChars(const(char)[] s, size_t n)
{
    size_t i = 0;
    size_t taken = 0;
    while (i < s.length && taken < n)
    {
        auto j = i;
        try
        {
            import std.utf : decode;

            decode(s, j);
        }
        catch (Exception)
            j = i + 1;
        i = j;
        ++taken;
    }
    return s[0 .. i].idup;
}

/// Expand a leading `~` to $HOME; `~user` syntax is refused.
string expandTilde(const(string) raw)
{
    if (!raw.startsWith("~"))
        return raw.idup;
    if (raw == "~" || raw.startsWith("~/"))
    {
        auto home = environment.get(homeEnv);
        if (!home.length)
            throw new PathError(format("cannot expand %s: %s is not set", raw, homeEnv));
        return raw == "~" ? home.idup : buildPath(home, raw[2 .. $]);
    }
    throw new PathError(format(
            "Path '%s' uses ~user syntax, which is not supported. Use an absolute path instead.",
            raw));
}

private string realpathTrusted(const(char)[] path) @trusted
{
    import core.stdc.stdlib : free;
    import core.stdc.string : strlen;
    import core.sys.posix.stdlib : realpath;
    import std.string : toStringz;

    auto p = realpath(path.toStringz, null);
    if (p is null)
        return null;
    scope (exit)
        free(p);
    return p[0 .. strlen(p)].idup;
}

/// Resolve symlinks plus "." and ".." for the longest existing prefix,
/// then append the missing tail: non-strict realpath, so files about to be
/// created resolve like files that already exist.
string realPathOf(const(string) path)
{
    auto normalized = buildNormalizedPath(path);
    auto full = realpathTrusted(normalized);
    if (full.length)
        return full;
    auto dir = dirName(normalized);
    if (dir == normalized)
        return normalized;
    return buildNormalizedPath(buildPath(realPathOf(dir), baseName(normalized)));
}

/// Path containment at a component boundary: "/baseball" is not inside "/base".
bool within(const(string) path, const(string) rootDir)
{
    if (path == rootDir)
        return true;
    if (rootDir == "/")
        return path.startsWith("/");
    return path.startsWith(rootDir ~ "/");
}

/++
Resolve a tool path and prove it stays inside the allowed roots. Symlinks
are followed for both the path and the roots, so a link cannot smuggle a
call outside the sandbox. Throws PathError with the model-facing message.
+/
string safeResolve(const(string) filePath, const(string) baseDir,
    FilesMode mode = FilesMode.sandbox,
    const(string)[] extraReadRoots = null,
    const(string)[] extraWriteRoots = null)
{
    auto base = realPathOf(baseDir);
    auto expanded = expandTilde(filePath);
    auto resolved = isAbsolute(expanded)
        ? realPathOf(expanded) : realPathOf(buildPath(base, expanded));

    final switch (mode)
    {
    case FilesMode.unrestricted:
        if (resolved == "/")
            throw new PathError(format(
                    "Path '%s' resolves to the filesystem root, which is not allowed even in unrestricted mode",
                    filePath));
        return resolved;

    case FilesMode.runtime:
        auto runtimeRoot = realPathOf(buildPath(base, runtimeDirName));
        if (within(resolved, runtimeRoot))
            return resolved;
        throw new PathError(format(
                "Path '%s' resolves to %s, which is outside %s/ (filesystem access is disabled)",
                filePath, resolved, runtimeDirName));

    case FilesMode.sandbox:
        if (within(resolved, base))
            return resolved;
        foreach (root; extraReadRoots)
            if (within(resolved, realPathOf(root)))
                return resolved;
        foreach (root; extraWriteRoots)
            if (within(resolved, realPathOf(root)))
                return resolved;
        throw new PathError(format(
                "Path '%s' resolves to %s, which is outside base directory %s. "
                ~ "You are not allowed to access that directory by any means.",
                filePath, resolved, base));
    }
}

/// Membership check used by the listing and search walks: same roots as
/// safeResolve, but a predicate (walked files may not resolve first).
bool isWithinRoots(const(string) path, const(ToolContext) ctx)
{
    if (ctx.mode == FilesMode.unrestricted)
        return true;
    string resolved;
    try
        resolved = realPathOf(path);
    catch (Exception)
        return false;
    final switch (ctx.mode)
    {
    case FilesMode.unrestricted:
        return true;
    case FilesMode.runtime:
        return within(resolved, realPathOf(buildPath(ctx.baseDir, runtimeDirName)));
    case FilesMode.sandbox:
        if (within(resolved, realPathOf(ctx.baseDir)))
            return true;
        foreach (root; ctx.extraReadRoots)
            if (within(resolved, realPathOf(root)))
                return true;
        foreach (root; ctx.extraWriteRoots)
            if (within(resolved, realPathOf(root)))
                return true;
        return false;
    }
}

/// Join without resolving symlinks: existence and type checks must see the
/// path the caller named, so a dangling symlink stays visible.
private string lexicalPath(const(string) filePath, const(string) baseDir)
{
    auto expanded = expandTilde(filePath);
    return isAbsolute(expanded) ? expanded : buildPath(baseDir, expanded);
}

/// Reject glob patterns that are absolute or contain '..' (either
/// separator style, so "../foo" and "..\foo" are both caught).
private string checkPattern(const(string) pattern)
{
    if (pattern.startsWith("/") || pattern.startsWith("\\")
        || (pattern.length >= 2 && isAlpha(pattern[0]) && pattern[1] == ':'))
        return format("error: pattern '%s' must be relative, not absolute", pattern);
    foreach (part; pattern.split('/'))
        if (part == "..")
            return format("error: pattern '%s' contains '..', which is not allowed", pattern);
    foreach (part; pattern.split('\\'))
        if (part == "..")
            return format("error: pattern '%s' contains '..', which is not allowed", pattern);
    return null;
}

/++
full_match semantics: "**" spans path segments, "*" and "?" stay inside one
segment and never cross '/'.
+/
bool fullGlobMatch(const(string) pattern, const(string) path)
{
    return matchComponents(pattern.split('/'), path.split('/'));
}

private bool matchComponents(const(string)[] pat, const(string)[] seg)
{
    if (!pat.length)
        return !seg.length;
    if (pat[0] == "**")
    {
        foreach (i; 0 .. seg.length + 1)
            if (matchComponents(pat[1 .. $], seg[i .. $]))
                return true;
        return false;
    }
    if (!seg.length)
        return false;
    if (!globMatch(seg[0], pat[0]))
        return false;
    return matchComponents(pat[1 .. $], seg[1 .. $]);
}

/// Split "/opt/lib/**/*.d" into the glob-free root and the relative
/// pattern, so the root can be authorized like any other path.
private string[2] splitAbsoluteGlob(const(string) pattern)
{
    auto parts = pattern.split('/');
    size_t globStart = parts.length;
    foreach (i, part; parts)
        if (part.indexOf('*') >= 0 || part.indexOf('?') >= 0
            || part.indexOf('[') >= 0 || part.indexOf(']') >= 0)
        {
            globStart = i;
            break;
        }
    string[2] result;
    if (globStart == 0)
    {
        result[0] = "/";
        result[1] = join(parts, "/");
    }
    else
    {
        result[0] = join(parts[0 .. globStart], "/");
        result[1] = globStart < parts.length ? join(parts[globStart .. $], "/") : "*";
    }
    if (!result[0].startsWith("/"))
        result[0] = "/" ~ result[0];
    return result;
}

/// Fully resolved runtime-dir path for the memory/history special cases.
private string runtimeFile(const(string) baseDir, const(string) rel)
{
    return realPathOf(buildPath(realPathOf(baseDir), runtimeDirName, rel));
}

/// Whether a JSON value counts as true: non-null, non-false, non-empty, non-zero.
bool isTruthy(const(JSONValue) v)
{
    final switch (v.type)
    {
    case JSONType.null_:
    case JSONType.false_:
        return false;
    case JSONType.true_:
        return true;
    case JSONType.integer:
        return v.integer != 0;
    case JSONType.uinteger:
        return v.uinteger != 0;
    case JSONType.float_:
        return v.floating != 0;
    case JSONType.string:
        return v.str.length != 0;
    case JSONType.array:
        return v.array.length != 0;
    case JSONType.object:
        return v.object.length != 0;
    }
}

/++
Read a file as numbered lines (or list a directory). The output ends with a
`[checksum=...]` trailer so a later edit can prove the file did not change.
+/
string readFile(const(string) filePath, const(ToolContext) ctx,
    long offset = 1, long limit = defaultMaxReadLines, long tail = -1,
    FileAccessTracker stage = null)
{
    string resolved;
    try
        resolved = safeResolve(filePath, ctx.baseDir, ctx.mode,
            ctx.extraReadRoots, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (!exists(resolved))
    {
        if (resolved == runtimeFile(ctx.baseDir, memoryRelPath))
            return format(
                "%1$s/%2$s does not exist yet. This file stores durable, reusable "
                    ~ "lessons (short bulleted notes) that persist across sessions. "
                    ~ "Create it when you learn something worth remembering — tool quirks, "
                    ~ "API pitfalls, syntax surprises, or project-specific conventions. "
                    ~ "For detailed topics, create separate files in %1$s/ and reference "
                    ~ "them from MEMORY.md.",
                runtimeDirName, memoryRelPath);
        if (resolved == runtimeFile(ctx.baseDir, historyRelPath))
            return format(
                "No history yet. Update %s/%s when you learn something worth "
                    ~ "remembering long-term about the project.",
                runtimeDirName, memoryRelPath);
        return format("error: path does not exist: \"%s\"", filePath);
    }

    if (isDir(resolved))
    {
        string[] names;
        try
        {
            foreach (child; dirEntries(resolved, SpanMode.shallow))
                names ~= baseName(child.name) ~ (child.isDir ? "/" : "");
        }
        catch (FileException e)
            return format("error: read_file: permission denied listing directory %s: %s",
                filePath, e.msg);
        names.sort;
        string[] emitted;
        size_t bytes;
        bool truncated;
        foreach (name; names)
        {
            const encoded = name.length + 1;
            if (bytes + encoded > ctx.maxOutputBytes)
            {
                truncated = true;
                break;
            }
            emitted ~= name;
            bytes += encoded;
        }
        auto result = join(emitted, "\n");
        if (truncated)
            result ~= format("\n[truncated at %sKB]", ctx.maxOutputBytes / 1024);
        return result;
    }

    ubyte[] raw;
    try
        raw = readBytes(resolved);
    catch (Exception e)
    {
        if (!exists(resolved))
            return format("error: file not found (removed after check): %s", filePath);
        return format("error: read_file: permission denied opening %s: %s", filePath, e.msg);
    }

    if (raw[0 .. raw.length < binaryCheckBytes ? raw.length : binaryCheckBytes]
        .any!(b => b == 0))
    {
        if (extension(resolved).toLower() in imageMime)
            return format(
                "error: %s is an image file. Use view_image to analyze it.", filePath);
        return format("error: binary file detected: %s", filePath);
    }

    const(char)[] text;
    try
    {
        validate(cast(const(char)[]) raw);
        text = cast(const(char)[]) raw;
    }
    catch (Exception e)
        return format("error: failed to decode %s as UTF-8: %s", filePath, e.msg);

    auto lines = splitTextLines(text);

    size_t start;
    if (tail >= 0)
    {
        auto t = tail < 1 ? 1 : tail;
        if (t == 1 && limit > 1)
            t = limit;
        start = lines.length > cast(size_t) t ? lines.length - cast(size_t) t : 0;
    }
    else
        start = offset > 1 ? cast(size_t)(offset - 1) : 0;

    auto sliceStart = start < lines.length ? start : lines.length;
    long sliceEndLong = cast(long) start + limit;
    if (sliceEndLong < cast(long) sliceStart)
        sliceEndLong = sliceStart;
    if (sliceEndLong > cast(long) lines.length)
        sliceEndLong = cast(long) lines.length;
    auto selected = lines[sliceStart .. cast(size_t) sliceEndLong];

    string[] emitted;
    size_t bytes;
    size_t emittedLines;
    foreach (i, line; selected)
    {
        auto numbered = format("%s: %s", sliceStart + i + 1, clipLine(line));
        const encoded = numbered.length + 1;
        if (bytes + encoded > ctx.maxOutputBytes)
            break;
        emitted ~= numbered;
        bytes += encoded;
        ++emittedLines;
    }

    // Only a read that reached the model counts: an empty file counts, a
    // window that produced no line does not. A batch stages its reads and
    // folds them in only once the section is emitted.
    FileAccessTracker sink = stage;
    if (sink is null && ctx.tracker !is null)
        sink = trackerOf(ctx);
    if (sink !is null && (emittedLines > 0 || lines.length == 0))
        sink.recordRead(resolved);

    auto remaining = cast(long) lines.length - (cast(long) start + cast(long) emittedLines);
    auto result = join(emitted, "\n");
    if (remaining > 0)
        result ~= format("\n[%s more lines, use offset=%s to continue]",
            remaining, start + emittedLines + 1);
    auto suffix = format("[checksum=%s]", checksumOf(raw));
    return result.length ? result ~ "\n" ~ suffix : suffix;
}

/// The arguments one read asked for, rendered the way the batch shows
/// them: `tail=N`, or `offset=O limit=L`.
private string formatReadRequest(long offset, long limit, bool hasTail, long tailLines)
{
    if (hasTail)
        return format("tail=%s", tailLines);
    return format("offset=%s limit=%s", offset, limit);
}

/// One entry's section: header lines, then content or the inline error.
private string buildReadSection(const(string) title, const(string) status,
    const(string) request, const(string) 
    body, bool truncated,
    const(string) nextOffset, const(string) checksum)
{
    string[] parts = [
        format("=== FILE: %s ===", title), "status: " ~ status,
        "request: " ~ request
    ];
    if (status == "ok")
    {
        parts ~= "content_truncated: " ~ (truncated ? "true" : "false");
        if (checksum.length)
            parts ~= "checksum: " ~ checksum;
        if (body.length)
            parts ~= body;
        if (nextOffset.length)
            parts ~= format("[next_offset=%s]", nextOffset);
    }
    else
        parts ~= body;
    return join(parts, "\n");
}

/// A read result split the way the batch needs it: content without the
/// trailing checksum and pagination lines, whether the content was
/// paginated or clipped, and the two extracted values.
private struct ReadParts
{
    string content;
    bool truncated;
    string nextOffset;
    string checksum;
}

private ReadParts splitReadResult(const(string) result)
{
    ReadParts p;
    auto lines = splitTextLines(result);
    if (lines.length)
    {
        auto last = lines[$ - 1];
        enum checksumPrefix = "[checksum=";
        if (last.length > checksumPrefix.length + 1 && last.startsWith(checksumPrefix)
            && last[$ - 1] == ']')
        {
            p.checksum = last[checksumPrefix.length .. $ - 1];
            lines = lines[0 .. $ - 1];
        }
    }
    if (lines.length)
    {
        auto last = lines[$ - 1];
        enum offsetMarker = "use offset=";
        if (last.length > 2 && last[0] == '[' && last[$ - 1] == ']'
            && indexOf(last, offsetMarker) >= 0)
        {
            p.truncated = true;
            // Digits only, the way the reference's offset=(\d+) reads it:
            // the trailer continues with " to continue" after the number.
            const at = last.indexOf("offset=");
            if (at >= 0)
            {
                auto from = at + "offset=".length;
                auto to = from;
                while (to + 1 < last.length && isDigit(last[to]))
                    ++to;
                p.nextOffset = last[from .. to];
            }
            lines = lines[0 .. $ - 1];
        }
    }
    // A clipped line shows more than the cap after its "N: " prefix; the
    // reference reads that as truncated content too.
    if (!p.truncated)
        foreach (line; lines)
        {
            auto cut = indexOf(line, ": ");
            auto shown = cut >= 0 ? line[cut + 2 .. $] : "";
            if (countChars(shown) > maxLineLength)
            {
                p.truncated = true;
                break;
            }
        }
    p.content = join(lines, "\n");
    return p;
}

/// The Python type name the reference prints for a misplaced value, so a
/// malformed batch entry reads the same in both.
private string pyTypeName(const(JSONValue) v)
{
    switch (v.type)
    {
    case JSONType.object:
        return "dict";
    case JSONType.array:
        return "list";
    case JSONType.string:
        return "str";
    case JSONType.integer:
    case JSONType.uinteger:
        return "int";
    case JSONType.float_:
        return "float";
    case JSONType.true_:
    case JSONType.false_:
        return "bool";
    case JSONType.null_:
        return "NoneType";
    default:
        return "value";
    }
}

/// One batch entry parsed, read and rendered. `ok` reports whether the
/// read succeeded; `staged` carries its reads for the caller to absorb
/// once the section is emitted.
private string readOneEntry(const(JSONValue) entry, size_t index,
    const(ToolContext) ctx, out bool ok, out FileAccessTracker staged)
{
    ok = false;
    staged = null;
    if (entry.type != JSONType.object)
    {
        return buildReadSection(format("file %s", index + 1), "error",
            formatReadRequest(1, ctx.maxReadLines, false, 0),
            format("error: expected object or string, got %s", pyTypeName(entry)),
            false, null, null);
    }

    auto fpv = argOf(entry, "file_path");
    string filePath;
    if (fpv !is null && (*fpv).type == JSONType.string)
        filePath = (*fpv).str;
    auto title = filePath.length ? filePath : format("file %s", index + 1);
    if (fpv is null)
        return buildReadSection(title, "error",
            formatReadRequest(1, ctx.maxReadLines, false, 0),
            "error: missing file_path", false, null, null);
    if ((*fpv).type != JSONType.string)
        return buildReadSection(title, "error",
            formatReadRequest(1, ctx.maxReadLines, false, 0),
            typeErr("read_multiple_files", "file_path", "a string"),
            false, null, null);

    auto offset = 0L;
    auto limit = 0L;
    auto tailLines = 0L;
    auto hasTail = false;
    if (auto err = parseReadRequest(entry, ctx, offset, limit, hasTail, tailLines))
        return buildReadSection(title, "error",
            formatReadRequest(offset, limit, false, 0), err, false, null, null);

    auto request = formatReadRequest(offset, limit, hasTail, tailLines);

    // Directories are listings, not reads: the batch refuses them so a
    // model does not get a dump where it asked for content.
    try
    {
        auto resolved = safeResolve(filePath, ctx.baseDir, ctx.mode,
            ctx.extraReadRoots, ctx.extraWriteRoots);
        if (exists(resolved) && isDir(resolved))
            return buildReadSection(title, "error", request,
                "error: is a directory, use read_file to list directories",
                false, null, null);
    }
    catch (PathError)
    {
        // The read below renders the path error in its own wording.
    }

    staged = ctx.tracker !is null ? new FileAccessTracker : null;
    auto result = readFile(filePath, ctx, offset, limit,
        hasTail ? tailLines : -1, staged);
    if (result.startsWith("error:"))
        return buildReadSection(title, "error", request, result, false, null, null);

    auto parts = splitReadResult(result);
    ok = true;
    return buildReadSection(title, "ok", request, parts.content, parts.truncated,
        parts.nextOffset, parts.checksum);
}

/++
Batch read: one section per entry with its errors inline, tallies in the
header, and a size budget that drops whole trailing sections instead of
clipping them mid-file. The batch never fails as a whole.
+/
private string readFiles(const(JSONValue) args, const(ToolContext) ctx)
{
    auto fv = argOf(args, "files");
    const(JSONValue)[] entries;
    if (fv !is null && (*fv).type == JSONType.string)
    {
        JSONValue only;
        only["file_path"] = JSONValue((*fv).str);
        entries = [only];
    }
    else if (fv !is null && (*fv).type == JSONType.array)
        entries = (*fv).array;
    else
        return "error: 'files' must be an array";
    if (!entries.length)
        return "error: read_files requires a non-empty 'files' array. Each entry is "
            ~ "either a path string or an object like {\"file_path\": \"...\", "
            ~ "\"offset\": 1, \"limit\": 200}. To read a single file, use read_file instead.";
    if (entries.length > maxReadFiles)
        return format("error: too many files requested (%s), maximum is %s",
            entries.length, maxReadFiles);

    string[] sections;
    long succeeded, failed;
    size_t skipped, totalBytes;
    foreach (i, entry; entries)
    {
        auto ok = false;
        FileAccessTracker staged;
        auto section = readOneEntry(entry, i, ctx, ok, staged);
        const sectionBytes = section.length + 2;
        if (totalBytes + sectionBytes > ctx.maxOutputBytes && sections.length)
        {
            skipped = entries.length - i;
            break;
        }
        sections ~= section;
        if (staged !is null)
            trackerOf(ctx).absorb(staged);
        totalBytes += sectionBytes;
        if (ok)
            ++succeeded;
        else
            ++failed;
        if (totalBytes > ctx.maxOutputBytes)
        {
            skipped = entries.length - (i + 1);
            break;
        }
    }

    auto output = format("files_succeeded: %s\nfiles_with_errors: %s\nbatch_truncated: %s",
        succeeded, failed, skipped ? "true" : "false");
    if (sections.length)
        output ~= "\n\n" ~ join(sections, "\n\n");
    if (skipped)
        output ~= format("\n\n[batch_truncated: %s file(s) skipped due to size limit]",
            skipped);
    return output;
}

/++
Load an image for the model: resolve it like any other read, prove it is
a format worth stashing, then park a data URL that the loop attaches to
the next turn's request.
+/
private string viewImage(const(JSONValue) args, const(ToolContext) ctx)
{
    string imagePath;
    if (auto err = requireStr(args, "view_image", "image_path", imagePath))
        return err;
    auto question = optionalStr(args, "question", "");
    string resolved;
    try
        resolved = safeResolve(imagePath, ctx.baseDir, ctx.mode,
            ctx.extraReadRoots, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (!exists(resolved))
        return format("error: file not found: %s", imagePath);
    if (isDir(resolved))
        return format("error: %s is a directory, not an image file", imagePath);

    const ext = extension(resolved).toLower();
    auto mime = ext in imageMime;
    if (mime is null)
        return format("error: unsupported image format (%s). "
                ~ "Supported: PNG, JPEG, GIF, WebP (and BMP on some providers).",
            ext);

    ulong size;
    try
        size = getSize(resolved);
    catch (Exception e)
        return format("error: view_image: failed to stat %s: %s", imagePath, e.msg);
    if (size == 0)
        return "error: image file is empty";
    if (size > maxImageBytes)
        return format("error: image too large (%s bytes, max %s)", size, maxImageBytes);

    ubyte[] data;
    try
        data = readBytes(resolved);
    catch (Exception e)
        return format("error: view_image: failed to read %s: %s", imagePath, e.msg);

    imageStashOf(ctx).items ~= StashedImage(
        "data:" ~ *mime ~ ";base64," ~ Base64.encode(data).idup, question);
    return format(
        "Image loaded: %s (%s KB). The image has been attached and will be visible "
            ~ "on your next turn. Proceed to analyze it.",
        baseName(resolved), size / 1024);
}

/// rename(2) first, copy+remove across filesystems.
private void movePath(const(string) src, const(string) dst)
{
    try
    {
        rename(src, dst);
        return;
    }
    catch (Exception)
    {
    }
    import std.file : remove, symlink;

    if (isSymlink(src))
    {
        auto target = readLink(src);
        symlink(target, dst);
        remove(src);
    }
    else
    {
        auto data = read(src);
        write(dst, data);
        remove(src);
    }
}

/++
Create or overwrite a file with content, or atomically rename move_from to
file_path — exactly one of the two. Ends with a `[checksum=...]` trailer for
the bytes written or moved.
+/
string writeFile(const(string) filePath, const(JSONValue) content, bool hasContent,
    const(string) moveFrom, const(ToolContext) ctx)
{
    // An empty content string with move_from set means "not provided".
    if (hasContent && !isTruthy(content) && moveFrom.length)
        hasContent = false;
    if (hasContent && moveFrom.length)
        return format(
            "error: write_file received both 'content' and 'move_from'. These are "
                ~ "mutually exclusive: set 'content' (a string) to create or overwrite "
                ~ "%s, OR set 'move_from' (a source path) to atomically rename that path "
                ~ "to %s. Drop whichever one does not apply and retry.",
            filePath, filePath);
    if (!hasContent && !moveFrom.length)
        return format(
            "error: write_file requires exactly one of 'content' or 'move_from'. "
                ~ "To create or overwrite %s, pass 'content' as a string (use \"\" for an "
                ~ "empty file). To rename an existing file to %s, pass 'move_from' with the "
                ~ "source path. Retry with one of these arguments.",
            filePath, filePath);

    string resolved;
    try
        resolved = safeResolve(filePath, ctx.baseDir, ctx.mode, null, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (isProtectedConfig(resolved))
        return format(
            "error: cannot overwrite %s — this file must never be modified by the agent "
                ~ "under any circumstances",
            baseName(resolved));

    if (ctx.tracker !is null)
    {
        auto refusal = trackerOf(ctx).checkWriteAllowed(resolved, exists(resolved));
        if (refusal.length)
            return refusal;
    }

    if (moveFrom.length)
    {
        string moveResolved;
        try
            moveResolved = safeResolve(moveFrom, ctx.baseDir, ctx.mode, null, ctx.extraWriteRoots);
        catch (PathError e)
            return "error: " ~ e.msg;
        if (isProtectedConfig(moveResolved))
            return format(
                "error: cannot move %s — this file must never be modified by the agent "
                    ~ "under any circumstances",
                baseName(moveResolved));
        if (moveResolved == resolved)
            return format(
                "error: write_file move_from='%s' and file_path='%s' resolve to the same "
                    ~ "location, so the rename would be a no-op. To rename a file, set "
                    ~ "file_path to the new destination path.",
                moveFrom, filePath);

        // Existence and type checks use the caller-named path so dangling
        // symlinks behave the same as in delete_file.
        auto moveOriginal = lexicalPath(moveFrom, ctx.baseDir);
        if (!exists(moveOriginal) && !isSymlink(moveOriginal))
            return format("error: move_from not found: %s", moveFrom);
        if (!isSymlink(moveOriginal) && isDir(moveOriginal))
            return format(
                "error: move_from='%s' is a directory. write_file's move_from only renames "
                    ~ "regular files and symlinks, not directories. Use run_command with "
                    ~ "'mv' to move a directory.",
                moveFrom);

        mkdirRecurse(dirName(resolved));
        movePath(moveOriginal, resolved);
        if (ctx.tracker !is null)
            trackerOf(ctx).recordWrite(resolved);
        auto movedChecksum = computeChecksum(resolved);
        if (movedChecksum.length)
            return format("Moved %s -> %s\n[checksum=%s]", moveFrom, filePath, movedChecksum);
        return format("Moved %s -> %s", moveFrom, filePath);
    }

    mkdirRecurse(dirName(resolved));
    string text;
    if (content.type == JSONType.string)
        text = content.str;
    else
        text = toJSON(content, true);
    write(resolved, text);
    if (ctx.tracker !is null)
        trackerOf(ctx).recordWrite(resolved);
    return format("Wrote %s bytes to %s\n[checksum=%s]",
        text.length, filePath, checksumOf(cast(const(ubyte)[]) text));
}

/// Compare against a syntactically valid supplied checksum; empty result
/// means "no usable checksum, no guard". Invalid or absent values are
/// treated as no checksum so weak models are not penalised.
private string verifyChecksum(const(string) resolved, const(string) expected,
    const(string) filePath, const(string) toolName)
{
    auto want = expected.strip.toLower;
    if (!want.length || want.length != checkSumHexLen)
        return null;
    foreach (ch; want)
        if (!isHexDigit(ch))
            return null;
    auto actual = computeChecksum(resolved);
    if (!actual.length)
        return format("error: %s: cannot compute checksum for %s", toolName, filePath);
    if (want != actual)
        return format(
            "error: %s: checksum mismatch on %s. Expected %s, but the file currently "
                ~ "hashes to %s. The file changed since you last read it. Re-read and retry.",
            toolName, filePath, want, actual);
    return null;
}

/// True when the file uses CRLF exclusively (every LF has a CR partner).
private bool isPureCrlf(const(char)[] content)
{
    if (content.indexOf("\r\n") < 0)
        return false;
    return content.replace("\r\n", "").indexOf('\n') < 0;
}

/++
Replace old_string with new_string in an existing file. CRLF-only files are
edited on normalized text with the endings restored. Returns `Edited
<path>` plus a fresh checksum.
+/
string editFile(const(string) filePath, const(string) oldString,
    const(string) newString, const(ToolContext) ctx,
    bool replaceAll = false, long lineNumber = 0, const(string) checksum = "")
{
    string resolved;
    try
        resolved = safeResolve(filePath, ctx.baseDir, ctx.mode, null, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (isProtectedConfig(resolved))
        return format(
            "error: cannot edit %s — this file must never be modified by the agent "
                ~ "under any circumstances",
            baseName(resolved));
    if (!exists(resolved))
        return format("error: file does not exist: %s", filePath);

    if (ctx.tracker !is null)
    {
        auto refusal = trackerOf(ctx).checkWriteAllowed(resolved, true);
        if (refusal.length)
            return refusal;
    }

    auto guard = verifyChecksum(resolved, checksum, filePath, "edit_file");
    if (guard.length)
        return guard;

    if (!oldString.length)
        return "error: edit_file requires a non-empty 'old_string' to locate the text "
            ~ "to replace. To insert text into a file, pass the surrounding context as "
            ~ "'old_string' and the context plus your new content as 'new_string'. To "
            ~ "create a new file or overwrite one entirely, use write_file instead.";

    ubyte[] raw;
    try
        raw = readBytes(resolved);
    catch (Exception e)
        return format("error: edit_file: cannot read %s: %s", filePath, e.msg);

    const(char)[] content;
    try
    {
        validate(cast(const(char)[]) raw);
        content = cast(const(char)[]) raw;
    }
    catch (Exception e)
        return format("error: edit_file: %s is not valid UTF-8 text; edit_file only "
                ~ "handles text files: %s", filePath, e.msg);

    const crlf = isPureCrlf(content);
    if (crlf)
        content = replace(content, "\r\n", "\n");

    string newContent;
    try
        newContent = replaceContent(content, oldString, newString, replaceAll,
            lineNumber, maxLineLength);
    catch (EditError e)
        return format("error: edit_file: %s (in %s)", e.msg, filePath);

    if (crlf)
        newContent = replace(replace(newContent, "\r\n", "\n"), "\n", "\r\n");
    try
        write(resolved, newContent);
    catch (Exception e)
        return format("error: edit_file: cannot write %s: %s", filePath, e.msg);
    return format("Edited %s\n[checksum=%s]", filePath,
        checksumOf(cast(const(ubyte)[]) newContent));
}

/// std.file.isSymlink throws when the path is missing; callers want false.
private bool isSymlinkSafe(const(string) path)
{
    try
        return isSymlink(path);
    catch (Exception)
        return false;
}

/// isDir that reports false instead of throwing on unreadable entries.
private bool isDirSafe(const(string) path)
{
    try
        return isDir(path);
    catch (Exception)
        return false;
}

/// Total size of all files under dir, without following symlink targets.
private ulong dirSize(const(string) dir)
{
    ulong total;
    try
    {
        foreach (e; dirEntries(dir, SpanMode.depth))
        {
            try
                total += e.size;
            catch (Exception)
            {
            }
        }
    }
    catch (Exception)
    {
    }
    return total;
}

/++
Enforce trash retention: entries older than a week go first, then the
oldest entries until the total fits the size cap. exclude names the entry
just added — its size still counts against the budget.
+/
private void cleanupTrash(const(string) baseDir, const(string) exclude = "")
{
    auto trashRoot = buildPath(baseDir, runtimeDirName, trashDirName);
    if (!isDirSafe(trashRoot))
        return;

    struct Entry
    {
        long mtime;
        ulong size;
        string path;
        string name;
    }

    const now = Clock.currTime().toUnixTime();
    Entry[] entries;
    foreach (e; dirEntries(trashRoot, SpanMode.shallow))
    {
        auto name = baseName(e.name);
        if (name == trashIndexName)
            continue;
        try
        {
            if (!e.isDir)
                continue;
            entries ~= Entry(e.timeLastModified.toUnixTime(), dirSize(e.name), e.name, name);
        }
        catch (Exception)
            continue;
    }

    Entry[] remaining;
    foreach (e; entries)
    {
        if (now - e.mtime > trashMaxAgeSeconds && e.name != exclude)
        {
            try
                rmdirRecurse(e.path);
            catch (Exception)
            {
            }
        }
        else
            remaining ~= e;
    }

    remaining.sort!((a, b) => a.mtime < b.mtime);
    ulong total;
    foreach (e; remaining)
        total += e.size;
    foreach (e; remaining)
    {
        if (total <= trashMaxBytes)
            break;
        if (e.name == exclude)
            continue;
        try
        {
            rmdirRecurse(e.path);
            total -= e.size;
        }
        catch (Exception)
        {
        }
    }
}

/++
Soft delete: move the file into .mbaete/trash/<id>/ and append an index
entry. Directories and protected config files are refused; symlinks move
as links, not as their targets.
+/
string deleteFile(const(string) filePath, const(ToolContext) ctx,
    const(string) toolCallId = "")
{
    string resolved;
    try
        resolved = safeResolve(filePath, ctx.baseDir, ctx.mode, null, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (isProtectedConfig(resolved))
        return format(
            "error: cannot delete %s — this file must never be modified by the agent "
                ~ "under any circumstances",
            baseName(resolved));

    auto original = lexicalPath(filePath, ctx.baseDir);
    if (!exists(original) && !isSymlinkSafe(original))
        return format("error: file not found: %s", filePath);
    if (!isSymlinkSafe(original) && isDirSafe(original))
        return format(
            "error: %s is a directory. delete_file only removes regular files and symlinks "
                ~ "(no recursive directory removal). List the directory with list_files, "
                ~ "then delete each file individually.",
            filePath);

    cleanupTrash(ctx.baseDir);

    import std.uuid : randomUUID;

    auto trashId = randomUUID().toString.replace("-", "");
    auto trashRoot = buildPath(ctx.baseDir, runtimeDirName, trashDirName);
    auto trashDir = buildPath(trashRoot, trashId);
    mkdirRecurse(trashDir);
    movePath(original, buildPath(trashDir, baseName(original)));
    // A symlink records nothing: that would hand write authority to its target.
    if (ctx.tracker !is null && !isSymlinkSafe(original))
        trackerOf(ctx).recordWrite(resolved);

    cleanupTrash(ctx.baseDir, trashId);

    auto now = Clock.currTime(UTC());
    auto timestamp = format("%04d-%02d-%02dT%02d:%02d:%02dZ",
        now.year, cast(int) now.month, now.day, now.hour, now.minute, now.second);
    JSONValue[string] record = [
        "trash_id": JSONValue(trashId),
        "original_path": JSONValue(filePath),
        "timestamp": JSONValue(timestamp),
        "tool_call_id": JSONValue(toolCallId),
    ];
    try
        append(buildPath(trashRoot, trashIndexName), JSONValue(record).toString() ~ "\n");
    catch (Exception)
    {
        // advisory index only: a failed append must not fail the delete
    }

    return format("Trashed %s -> %s/%s/%s", filePath, runtimeDirName, trashDirName, trashId);
}

/++
Recursively list files matching a glob, newest by mtime first. Results are
capped at maxListResults plus the shared output byte budget; the walk
itself stops after maxListWalkEntries visited files.
+/
string listFiles(const(string) pattern, const(string) path, const(ToolContext) ctx)
{
    string pat;
    try
        pat = expandTilde(pattern);
    catch (PathError e)
        return "error: " ~ e.msg;

    string searchPath = path;
    if (pat.startsWith("/"))
    {
        auto parts = splitAbsoluteGlob(pat);
        searchPath = parts[0];
        pat = parts[1];
    }
    else
    {
        auto err = checkPattern(pat);
        if (err.length)
            return err;
    }

    string root;
    try
        root = safeResolve(searchPath, ctx.baseDir, ctx.mode,
            ctx.extraReadRoots, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (!exists(root))
        return format("error: path does not exist: \"%s\"", searchPath);

    auto base = realPathOf(ctx.baseDir);

    if (isFile(root))
    {
        if (!isWithinRoots(root, ctx))
            return format("error: %s is outside allowed roots", searchPath);
        return within(root, base) ? relativePath(root, base) : root;
    }
    if (!isDirSafe(root))
        return format("error: path is not a directory: %s", searchPath);

    struct Match
    {
        long mtime;
        size_t order;
        string path;
    }

    Match[] matched;
    string[] stack = [root];
    size_t visited;
    bool walkTruncated;
    while (stack.length && !walkTruncated)
    {
        auto dir = stack[$ - 1];
        stack = stack[0 .. $ - 1];
        foreach (entry; dirEntries(dir, SpanMode.shallow))
        {
            bool entryIsDir;
            try
                entryIsDir = entry.isDir;
            catch (Exception)
                entryIsDir = false;
            if (entryIsDir)
            {
                if (baseName(entry.name) == ".git" || isSymlinkSafe(entry.name))
                    continue; // never descend into .git or symlinked dirs
                stack ~= entry.name;
                continue;
            }
            ++visited;
            if (visited > maxListWalkEntries)
            {
                walkTruncated = true;
                break;
            }
            auto rel = relativePath(entry.name, root);
            if (!fullGlobMatch(pat, rel))
                continue;
            if (!isWithinRoots(entry.name, ctx))
                continue;
            long mtime;
            try
                mtime = entry.timeLastModified.toUnixTime; // broken symlinks sort last
            catch (Exception)
                mtime = 0;
            matched ~= Match(mtime, matched.length, entry.name);
        }
    }

    if (!matched.length)
    {
        if (walkTruncated)
            return format(
                "No files matched the pattern in the first %s entries visited. "
                    ~ "Search stopped early — narrow the path or use a more specific pattern.",
                maxListWalkEntries);
        return "No files matched the pattern.";
    }

    // mtime desc, insertion order as the tie-breaker: same result as a
    // stable sort, which Phobos does not provide.
    matched.sort!((a, b) => a.mtime != b.mtime ? a.mtime > b.mtime : a.order < b.order);

    auto totalMatched = matched.length;
    const countTruncated = totalMatched > maxListResults;
    const take = countTruncated ? maxListResults : totalMatched;
    string[] emitted;
    size_t bytes;
    bool byteTruncated;
    foreach (i; 0 .. take)
    {
        auto rel = within(matched[i].path, base)
            ? relativePath(matched[i].path, base) : matched[i].path;
        const encoded = rel.length + 1;
        if (bytes + encoded > ctx.maxOutputBytes)
        {
            byteTruncated = true;
            break;
        }
        emitted ~= rel;
        bytes += encoded;
    }

    auto result = join(emitted, "\n");
    string[] notes;
    if (walkTruncated)
        notes ~= format(
            "Search stopped after visiting %s entries; results may be incomplete "
                ~ "and not globally sorted by mtime.",
            maxListWalkEntries);
    if (countTruncated || byteTruncated)
        notes ~= format("Showing first %s of %s matches (by mtime, newest first).",
            emitted.length, totalMatched);
    if (notes.length)
        result ~= "\n(" ~ join(notes, " ") ~ " Narrow the path or pattern.)";
    return result;
}

/// One retained grep line: number, display text (already clipped), and
/// whether it matched.
private struct GrepEntry
{
    size_t lineNo;
    string text;
    bool isMatch;
}

/// Merged window of matches plus their surrounding context.
private struct GrepBlock
{
    GrepEntry[] entries;
}

private struct GrepFileResult
{
    size_t count;
    GrepBlock[] blocks;
    bool skippedLongLine;
}

/++
Search one file line by line. Returns the total match count (even beyond
the retained window) and context blocks for the first keep matches only;
overlapping and adjacent windows merge into one block. Invalid UTF-8 or
unreadable files yield an empty result, a line over the cap sets
skippedLongLine and discards partial blocks.
+/
private GrepFileResult grepFile(const(string) path, const(Regex!char) re,
    size_t contextLines, size_t keep)
{
    GrepFileResult res;
    if (!keep)
        return res;

    GrepBlock[] blocks;
    GrepEntry[] before;
    size_t afterNeeded;
    size_t lineNo;

    try
    {
        auto f = File(path, "r");
        foreach (rawLine; f.byLine(KeepTerminator.no))
        {
            ++lineNo;
            auto line = rawLine;
            if (line.length && line[$ - 1] == '\r')
                line = line[0 .. $ - 1];
            if (line.length > maxGrepLineChars)
            {
                res.skippedLongLine = true;
                return GrepFileResult(0, null, true);
            }
            validate(line); // invalid UTF-8 skips the whole file

            const matched = !matchFirst(line, re).empty;
            if (matched)
                ++res.count;
            auto shown = clipLine(line);

            if (matched && res.count <= keep)
            {
                auto entry = GrepEntry(lineNo, shown, true);
                // signed math: lineNo - contextLines may go negative
                if (blocks.length
                    && cast(long) lineNo - cast(long) contextLines
                    <= cast(long)(
                        blocks[$ - 1].entries[$ - 1].lineNo + 1))
                {
                    const prevEnd = blocks[$ - 1].entries[$ - 1].lineNo;
                    foreach (ctxE; before)
                        if (ctxE.lineNo > prevEnd)
                            blocks[$ - 1].entries ~= ctxE;
                    blocks[$ - 1].entries ~= entry;
                }
                else
                {
                    auto seeded = before.dup;
                    seeded ~= entry;
                    blocks ~= GrepBlock(seeded);
                }
                afterNeeded = contextLines;
            }
            else if (afterNeeded > 0)
            {
                blocks[$ - 1].entries ~= GrepEntry(lineNo, shown, false);
                --afterNeeded;
            }

            if (res.count < keep)
            {
                before ~= GrepEntry(lineNo, shown, false);
                if (before.length > contextLines)
                    before = before[$ - contextLines .. $];
            }
        }
    }
    catch (Exception)
        return GrepFileResult(0, null, false); // unreadable or undecodable

    res.count = res.blocks is null ? res.count : res.count;
    res.blocks = blocks;
    return res;
}

/// Candidate for the newest-first search window: mtime desc, then path.
private struct FileCandidate
{
    long mtime;
    string path;
}

private bool betterCandidate(const(FileCandidate) a, const(FileCandidate) b)
{
    if (a.mtime != b.mtime)
        return a.mtime > b.mtime;
    return a.path < b.path;
}

/// Insert into a bounded newest-first window: memory stays capped at
/// maxGrepFiles paths whatever the workspace holds.
private void offerTop(ref FileCandidate[] top, FileCandidate c)
{
    if (top.length < maxGrepFiles)
    {
        top ~= c;
        const topLen = top.length;
        auto i = topLen - 1;
        while (i > 0 && betterCandidate(top[i], top[i - 1]))
        {
            top[i] = top[i - 1];
            --i;
        }
        top[i] = c;
        return;
    }
    if (!betterCandidate(c, top[$ - 1]))
        return;
    top[$ - 1] = c;
    const topLen = top.length;
    auto i = topLen - 1;
    while (i > 0 && betterCandidate(top[i], top[i - 1]))
    {
        const swap = top[i];
        top[i] = top[i - 1];
        top[i - 1] = swap;
        --i;
    }
}

/++
Search file contents with a regex. Files stream line by line; only the first
maxGrepMatches matches plus context are retained, and only the newest
maxGrepFiles eligible files are visited — results are newest-file first.
+/
string grep(const(string) pattern, const(string) path, const(ToolContext) ctx,
    const(string) include = "", bool caseInsensitive = false, long contextLinesRaw = 0)
{
    auto contextLines = contextLinesRaw < 0 ? 0 : contextLinesRaw > maxGrepContextLines ? maxGrepContextLines : cast(
        size_t) contextLinesRaw;

    if (include.length && ctx.mode != FilesMode.unrestricted)
    {
        auto err = checkPattern(include);
        if (err.length)
            return err;
    }

    Regex!char re;
    try
        re = caseInsensitive ? regex(pattern, "i") : regex(pattern);
    catch (Exception e)
        return format("error: invalid regex '%s': %s", pattern, e.msg);

    string root;
    try
        root = safeResolve(path, ctx.baseDir, ctx.mode,
            ctx.extraReadRoots, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (!exists(root))
        return format("error: path does not exist: \"%s\"", path);

    auto base = realPathOf(ctx.baseDir);
    FileCandidate[] candidates;
    size_t eligible;
    size_t skippedLongLines;

    if (isFile(root))
    {
        // single file: include is ignored, grep it directly
        if (!isWithinRoots(root, ctx))
            return format("error: %s is outside allowed roots", path);
        candidates = [FileCandidate(0, root)];
    }
    else if (!isDirSafe(root))
        return format("error: path is not a directory: %s", path);
    else
    {
        // '**/' keeps '*.py' matching at any depth, root included; an
        // empty include must not become '**/' (its empty trailing segment
        // matches no filename at all), so it maps to '**/*'.
        auto includePattern = !include.length ? "**/*" : include.startsWith("**/") ? include : "**/" ~ include;
        string[] stack = [root];
        while (stack.length)
        {
            auto dir = stack[$ - 1];
            stack = stack[0 .. $ - 1];
            foreach (entry; dirEntries(dir, SpanMode.shallow))
            {
                bool entryIsDir;
                try
                    entryIsDir = entry.isDir;
                catch (Exception)
                    entryIsDir = false;
                if (entryIsDir)
                {
                    if (baseName(entry.name) == ".git" || isSymlinkSafe(entry.name))
                        continue;
                    stack ~= entry.name;
                    continue;
                }
                auto rel = relativePath(entry.name, root);
                if (!fullGlobMatch(includePattern, rel))
                    continue;
                if (!isWithinRoots(entry.name, ctx))
                    continue;
                bool entryIsFile;
                long mtime;
                try
                {
                    entryIsFile = entry.isFile; // skips FIFOs, broken links
                    mtime = entry.timeLastModified.toUnixTime;
                }
                catch (Exception)
                    continue;
                if (!entryIsFile)
                    continue;
                ++eligible;
                offerTop(candidates, FileCandidate(mtime, entry.name));
            }
        }
    }

    struct Grouped
    {
        string path;
        GrepBlock[] blocks;
    }

    Grouped[] grouped;
    size_t totalFound;
    foreach (cand; candidates)
    {
        auto keep = totalFound < maxGrepMatches ? maxGrepMatches - totalFound : 0;
        auto res = grepFile(cand.path, re, contextLines, keep);
        if (res.skippedLongLine)
        {
            ++skippedLongLines;
            continue;
        }
        totalFound += res.count;
        if (res.blocks.length)
            grouped ~= Grouped(cand.path, res.blocks);
    }

    string[] notes;
    if (eligible > maxGrepFiles)
        notes ~= format(
            "Only the %s most recently modified of %s files were searched; results "
                ~ "may be incomplete. Narrow the path or include pattern.",
            maxGrepFiles, eligible);
    if (skippedLongLines)
        notes ~= format("Skipped %s file%s containing a line longer than %sMB.",
            skippedLongLines, skippedLongLines == 1 ? "" : "s",
            maxGrepLineChars / (1024 * 1024));

    if (!grouped.length)
    {
        auto result = "No matches found.";
        if (notes.length)
            result ~= "\n(" ~ join(notes, " ") ~ ")";
        return result;
    }

    string[] parts;
    size_t bytes;
    bool byteTruncated;
    auto header = format("Found %s match%s", totalFound, totalFound == 1 ? "" : "es");
    parts ~= header;
    bytes += header.length + 1;

    foreach (g; grouped)
    {
        const rel = within(g.path, base) ? relativePath(g.path, base) : g.path;
        auto fileHeader = "\n" ~ rel ~ ":";
        const encoded = fileHeader.length + 1;
        if (bytes + encoded > ctx.maxOutputBytes)
        {
            byteTruncated = true;
            break;
        }
        parts ~= fileHeader;
        bytes += encoded;

        foreach (bi, block; g.blocks)
        {
            if (bi > 0 && contextLines > 0)
            {
                if (bytes + "  --".length + 1 > ctx.maxOutputBytes)
                {
                    byteTruncated = true;
                    break;
                }
                parts ~= "  --";
                bytes += "  --".length + 1;
            }
            foreach (e; block.entries)
            {
                auto marker = contextLines > 0 && e.isMatch ? "  <<<" : "";
                auto entryLine = format("  Line %s: %s%s", e.lineNo, e.text, marker);
                const entryBytes = entryLine.length + 1;
                if (bytes + entryBytes > ctx.maxOutputBytes)
                {
                    byteTruncated = true;
                    break;
                }
                parts ~= entryLine;
                bytes += entryBytes;
            }
            if (byteTruncated)
                break;
        }
        if (byteTruncated)
            break;
    }

    auto result = join(parts, "\n");
    if (totalFound > maxGrepMatches || byteTruncated)
        notes = [
        format(
            "Results truncated: showing first %s matches. Use a more specific pattern or path.",
            maxGrepMatches)
    ] ~ notes;
    if (notes.length)
        result ~= "\n(" ~ join(notes, " ") ~ ")";
    return result;
}

// ---------- arguments ----------

/// Key lookup: null when the key is absent (or args is not an object).
const(JSONValue)* argOf(const(JSONValue) args, const(string) key)
{
    if (args.type != JSONType.object)
        return null;
    auto map = args.object;
    return key in map;
}

/++
Integer coercion with the reference semantics: integers pass, floats
truncate, numeric strings parse, booleans get their own complaint and
everything else is rejected by name. Returns null on success.
+/
private string coerceInt(const(JSONValue) v, const(string) name, ref long value)
{
    switch (v.type)
    {
    case JSONType.integer:
        value = v.integer;
        return null;
    case JSONType.uinteger:
        // A count past long.max behaves like any other unreachable line
        // number: clamp instead of wrapping to a negative offset.
        value = v.uinteger > long.max ? long.max : cast(long) v.uinteger;
        return null;
    case JSONType.float_:
        // The reference raises on int(2.5), so 2.5 must not become 2;
        // NaN and the infinities are not integers either and must not
        // reach the cast.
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

/// Optional integer argument; an absent key keeps value untouched, a
/// present one (null included) must coerce.
string coerceIntArg(const(JSONValue) args, const(string) key,
    const(string) name, ref long value)
{
    auto v = argOf(args, key);
    if (v is null)
        return null;
    return coerceInt(*v, name, value);
}

/++
One read request's integers, parsed the way read_file and every batch
entry parse them: offset/limit coerce, the first truthy of tail_lines
then tail wins, and an explicit offset meets tail_lines by refusing
(over 1 line) or dropping the tail. On failure the earlier values stay
at the stage they reached, so the caller can render the request line the
reference shows for that stage.
+/
private string parseReadRequest(const(JSONValue) args, const(ToolContext) ctx,
    out long offset, out long limit, out bool hasTail, out long tailLines)
{
    offset = 1;
    if (auto err = coerceIntArg(args, "offset", "offset", offset))
        return err;
    limit = ctx.maxReadLines;
    if (auto err = coerceIntArg(args, "limit", "limit", limit))
        return err;

    // tail = first truthy of tail_lines, then tail: the fallthrough
    // keeps a present-but-null tail out of play, like `x or y`.
    const(JSONValue)* tailVal;
    auto vt = argOf(args, "tail_lines");
    if (vt !is null && isTruthy(*vt))
        tailVal = vt;
    else
    {
        const va = argOf(args, "tail");
        if (va !is null && va.type != JSONType.null_)
            tailVal = va;
    }
    hasTail = tailVal !is null;
    tailLines = 0;
    if (hasTail)
    {
        if (tailVal.type == JSONType.true_ || tailVal.type == JSONType.false_)
            return "error: tail_lines must be an integer line count, not a boolean";
        if (coerceInt(*tailVal, "tail_lines", tailLines) !is null)
            return "error: tail_lines must be an integer line count";
    }
    if (hasTail && argOf(args, "offset") !is null)
    {
        if (tailLines > 1)
            return format(
                "error: cannot combine 'offset' and 'tail_lines'. "
                    ~ "To read the last %s lines, drop 'offset' and keep tail_lines=%s. "
                    ~ "To paginate forward from line %s, drop 'tail_lines' and keep offset=%s.",
                tailLines, tailLines, offset, offset);
        hasTail = false;
    }
    else if (hasTail)
        offset = 1;
    return null;
}

/// Text for a missing required argument: the KeyError the calling loop
/// would otherwise wrap, byte for byte.
string missingArg(const(string) name, const(string) key)
{
    return format("error: tool '%s' raised KeyError: '%s'", name, key);
}

/// Text for a required argument of the wrong JSON type.
string typeErr(const(string) name, const(string) key, const(string) expected)
{
    return format("error: tool '%s' raised TypeError: '%s' must be %s", name, key, expected);
}

/// Required string argument: null result means success.
private string requireStr(const(JSONValue) args, const(string) name,
    const(string) key, out string value)
{
    const v = argOf(args, key);
    if (v is null)
        return missingArg(name, key);
    if (v.type != JSONType.string)
        return typeErr(name, key, "a string");
    value = v.str;
    return null;
}

/// Optional string argument; anything unusable falls back to fallback.
private string optionalStr(const(JSONValue) args, const(string) key, const(string) fallback)
{
    auto v = argOf(args, key);
    if (v !is null && v.type == JSONType.string)
        return v.str;
    return fallback;
}

/// Exception class name the way python prints it: bare, no module prefix.
private string exTypeName(const(Exception) e)
{
    auto name = typeid(e).name;
    auto dot = lastIndexOf(name, '.');
    return dot < 0 ? name : name[dot + 1 .. $];
}

// ---------- schemas ----------

/// Sentinel: omit default/minimum from an integer property.
enum noBound = long.min;

private JSONValue strProp(const(string) description, const(string)[] allowed = null)
{
    JSONValue v;
    v["type"] = "string";
    v["description"] = description;
    if (allowed.length)
    {
        JSONValue[] items;
        foreach (item; allowed)
            items ~= JSONValue(item);
        JSONValue list;
        list.array = items;
        v["enum"] = list;
    }
    return v;
}

private JSONValue intProp(const(string) description, long def = noBound,
    long min = noBound, long max = noBound)
{
    JSONValue v;
    v["type"] = "integer";
    v["description"] = description;
    if (def != noBound)
        v["default"] = def;
    if (min != noBound)
        v["minimum"] = min;
    if (max != noBound)
        v["maximum"] = max;
    return v;
}

private JSONValue boolProp(const(string) description, bool def)
{
    JSONValue v;
    v["type"] = "boolean";
    v["description"] = description;
    v["default"] = def;
    return v;
}

private JSONValue params(JSONValue[string] properties, const(string)[] required)
{
    JSONValue v;
    v["type"] = "object";
    JSONValue props;
    props.object = properties;
    v["properties"] = props;
    // Always present, even when empty: every advertised schema carries
    // the key, so a consumer can read it without probing.
    JSONValue[] items;
    foreach (r; required)
        items ~= JSONValue(r);
    JSONValue req;
    req.array = items;
    v["required"] = req;
    return v;
}

/// The batch tool's `files` array: one object per read request, capped
/// at maxReadFiles entries.
private JSONValue batchFilesProp(long readLimit)
{
    JSONValue v;
    v["type"] = "array";
    v["description"] = "List of file read requests.";
    v["items"] = params([
        "file_path": strProp("Path to the file to read."),
        "offset": intProp("1-based line number to start from. Defaults to 1.", 1),
        "limit": intProp(format("Maximum number of lines to return. Defaults to %s.",
                readLimit), readLimit),
        "tail_lines": intProp(
            "Number of lines to return from the end of the file. Mutually exclusive "
                ~ "with offset; pass at most one of the two.", noBound, 1),
    ], ["file_path"]);
    v["maxItems"] = JSONValue(maxReadFiles);
    return v;
}

private JSONValue functionTool(const(string) name, const(string) description, JSONValue parameters)
{
    JSONValue fn;
    fn["name"] = name;
    fn["description"] = description;
    fn["parameters"] = parameters;
    JSONValue t;
    t["type"] = "function";
    t["function"] = fn;
    return t;
}

// The command tools' schema text, from the shared timeout and background
// descriptions the three of them quote.
private enum timeoutDescription = "Timeout in seconds (1-" ~ to!string(maxTimeout)
    ~ "). Defaults to " ~ to!string(defaultTimeout) ~ ".";
private enum commandTimeoutDescription = timeoutDescription ~ " The command is killed "
    ~ "when the timeout expires. For a long job that exits on its own, set a "
    ~ "timeout that covers it and wait in one call instead of polling.";
private enum backgroundDescription = "If true, launch the command detached and return "
    ~ "immediately with the PID and a log file path. stdout and stderr are "
    ~ "appended to the log; the tool does not wait for the process to exit. "
    ~ "Use this for servers, watchers, and other processes that do not exit "
    ~ "on their own.";
private enum shellCommandDescription = "Run a shell command string and return its "
    ~ "output. Supports pipes, redirects, &&, and other shell syntax.";
private enum shellCommandPropText = "Shell command string. Supports pipes, redirects, "
    ~ "&& chains, and other shell syntax.";
private enum pythonToolDescription = "Run a Python snippet and return its captured "
    ~ "output. The code is handed straight to a fresh `python -c` subprocess "
    ~ "running in the workspace directory, with no shell in between, so there "
    ~ "is nothing to quote or escape. Prefer this over invoking python through "
    ~ "run_command or run_shell_command when you just want to evaluate a "
    ~ "piece of Python.";
private enum pythonCodePropText = "Python source to execute. Passed verbatim to the "
    ~ "interpreter as the argument to `-c`.";

/// run_command's description follows the mode: the shell-on text points at
/// the shell tool, the shell-off text refuses shell syntax, and a whitelist
/// names the commands it allows.
private string runCommandDescription(bool unrestricted, bool shellAllowed,
    const(string[string]) resolvedCommands)
{
    if (unrestricted)
    {
        return shellAllowed
            ? "Run a command as an array of strings and return its output. "
                ~ "Use this for direct executable calls without shell syntax. "
                ~ "For pipes, redirects, or &&, use run_shell_command."
            : "Run a command as an array of strings and return its output. "
                ~ "Each argument must be a separate element in the array. "
                ~ "Shell syntax (pipes, redirects, &&) is not supported.";
    }
    string[] allowed;
    foreach (const name; resolvedCommands.keys)
        allowed ~= name;
    sort(allowed);
    return format(
        "Run a command and return its output. Allowed commands: %s.",
        join(allowed, ", "));
}

/// The argv shape run_command asks for: a string array, never a string.
private JSONValue argvCommandProp()
{
    JSONValue items;
    items["type"] = "string";
    JSONValue v;
    v["type"] = "array";
    v["items"] = items;
    v["description"] =
        "Command as an array of strings (NOT a single string). "
        ~ `Each argument is a separate element. Correct: ["ls", "-la", "src/"]. `
        ~ `Wrong: "ls -la src/". If the user gives an exact command, keep `
        ~ "the same argv; do not add flags, reorder arguments, or substitute "
        ~ "a different runner unless the exact command fails.";
    return v;
}

/// The command, timeout and background parameters the command tools share.
private JSONValue commandParams(JSONValue commandProp)
{
    return params([
        "command": commandProp,
        "timeout": intProp(commandTimeoutDescription, defaultTimeout, 1,
            maxTimeout),
        "background": boolProp(backgroundDescription, false),
    ], ["command"]);
}

/++
Function schemas for the advertised tools, in the shape every
OpenAI-compatible endpoint accepts. The loop attaches the result to its
request as `"tools": toolSchemas()`. `readLimit` mirrors the
configured read_file default so the advertised schema matches the cap.
`use_skill` joins the list only when a catalog was discovered, so a
run without skills never advertises a tool it cannot serve. The command
tools follow the mode: run_command when anything can run, the shell and
interpreter tools only in the unrestricted mode that can serve them.
+/
JSONValue toolSchemas(long readLimit = defaultMaxReadLines,
    const(SkillInfo[string]) catalog = null, bool commandsUnrestricted = false,
    bool shellAllowed = false, const(string[string]) resolvedCommands = null)
{
    JSONValue[] list;
    list ~= functionTool("read_file",
        "Read a file as numbered lines, or list a directory. Paginate with "
            ~ "offset/limit, or tail_lines=N for the file end; truncated output "
            ~ "shows the next offset. Appends a [checksum=...] trailer: pass it "
            ~ "to a later edit_file to catch changes between read and edit.",
        params([
        "file_path": strProp("Path to the file or directory to read."),
        "offset": intProp("1-based line number to start reading from.", 1),
        "limit": intProp("Maximum number of lines to return.", readLimit),
        "tail_lines": intProp(
            "Lines to return from the end of the file. Mutually exclusive with offset.",
            noBound, 1),
    ], ["file_path"]));
    list ~= functionTool("read_multiple_files",
        "Prefer this over multiple read_file calls when you know which "
            ~ "files you need. Reads a batch, each with optional "
            ~ "offset/limit/tail_lines. Per-file errors are inline; the batch "
            ~ "never fails as a whole.",
        params(["files": batchFilesProp(readLimit)], ["files"]));
    list ~= functionTool("write_file",
        "Create or overwrite a file with content, or atomically rename move_from "
            ~ "to file_path (never both). Parent directories are created. Returns "
            ~ "a [checksum=...] trailer for the bytes written or moved.",
        params([
        "file_path": strProp("Destination path."),
        "content": strProp("The content to write. Do not set with move_from."),
        "move_from": strProp(
            "Source path to atomically rename to file_path. Do not set with content."),
    ], ["file_path"]));
    list ~= functionTool("edit_file",
        "Replace old_string with new_string in an existing file. Prefer this over "
            ~ "write_file for changes. Returns a fresh [checksum=...] trailer, so "
            ~ "consecutive edits chain without re-reading.",
        params(
            [
            "file_path": strProp("Path to the file to edit."),
            "old_string": strProp(
            "Exact text to find and replace. When it appears more than once, "
            ~ "add line_number or widen it with more context."),
            "new_string": strProp("The replacement text."),
            "replace_all": boolProp("Replace every occurrence.", false),
            "line_number": intProp(
            "1-based line number from read_file: only replace the match touching this line."),
            "checksum": strProp(
            "Latest [checksum=...] reported for this path; the edit fails if the file no longer hashes to it."),
    ], ["file_path", "old_string", "new_string"]));
    list ~= functionTool("delete_file",
        "Delete a file by moving it to the trash. Directories are refused.",
        params(["file_path": strProp("Path to the file to delete.")], [
            "file_path"
    ]));
    list ~= functionTool("list_files",
        "Recursively list files matching a glob, newest first, relative to the "
            ~ "base directory.",
        params([
        "pattern": strProp("Glob pattern to match files, e.g. \"**/*.py\"."),
        "path": strProp("Directory or file to search in, relative to the base directory."),
    ], ["pattern"]));
    list ~= functionTool("grep",
        "Search file contents with a regular expression; matches are grouped by "
            ~ "file with line numbers, newest files first.",
        params([
        "pattern": strProp("Regular expression to search for."),
        "path": strProp("Directory or file to search in, relative to the base directory."),
        "include": strProp("Glob filter for filenames, e.g. \"*.py\"."),
        "case_insensitive": boolProp("Search case-insensitively.", false),
        "context_lines": intProp(
            "Surrounding lines to show before and after each match.", 0, 0),
    ], ["pattern"]));
    list ~= functionTool("think",
        "Private scratchpad for planning, debugging, or weighing alternatives. "
            ~ "Use before complex actions.",
        params([
        "thought": strProp("Your current thinking step. Max 10000 characters."),
        "thought_number": intProp(
            "Current step number (1-based). Optional — auto-increments if omitted.",
            noBound, 1),
        "total_thoughts": intProp(
            "Estimated total steps needed. Optional — defaults to 3 on first call, "
                ~ "then carries forward.", noBound, 1),
        "next_thought_needed": boolProp(
            "true if you need more thinking steps, false when done. "
                ~ "Optional — defaults to true.", true),
        "mode": strProp(
            "Type of thought. 'new' (default): normal thinking step. "
                ~ "'revision': correct a previous thought (set revises_thought). "
                ~ "'branch': explore an alternative (set branch_from_thought + branch_id).",
            ["new", "revision", "branch"]),
        "revises_thought": intProp(
            "Which thought number is being revised. Used with mode=\"revision\".",
            noBound, 1),
        "branch_from_thought": intProp(
            "Thought number to branch from. Used with mode=\"branch\", together "
                ~ "with branch_id.", noBound, 1),
        "branch_id": strProp(
            "Label for the branch (e.g. 'approach-b'). Used with mode=\"branch\", "
                ~ "together with branch_from_thought. Max 50 characters."),
    ], ["thought"]));
    list ~= functionTool("todo",
        "Persistent checklist for multi-step work. Add items as discovered, "
            ~ "mark done as completed. Survives context compaction.",
        params([
        "action": strProp(
            "add: Add a new task (duplicate tasks are ignored). "
                ~ "done: Mark a task as completed (no-op if already done). "
                ~ "remove: Remove a task entirely. "
                ~ "clear: Remove all tasks and start fresh. "
                ~ "list: Return the current list (no other params needed).",
            ["add", "clear", "done", "list", "remove"]),
        "tasks": tasksProp(),
    ], ["action"]));
    list ~= functionTool("outline",
        "Show classes, functions, and top-level declarations with line "
            ~ "numbers (no bodies). Survey code before reading specific sections. "
            ~ "Pass file_path for one file or directory, or files for a batch.",
        params([
        "file_path": strProp(
            "Path to a file or directory to outline. A directory produces a "
                ~ "shallow survey of its source files."),
        "depth": intProp(
            "Nesting depth: 1=top-level only, 2=classes+methods, "
                ~ "3=nested functions/classes. When omitted, defaults to 2 for "
                ~ "files and 1 for directory surveys. In batch mode, acts as the "
                ~ "default for entries without a per-entry depth.", noBound, 1, 3),
        "files": outlineFilesProp(),
    ], null));
    list ~= functionTool("fetch_url",
        "GET an HTTP/HTTPS URL, returned as markdown, text, or html.",
        params([
        "url": strProp("The URL to fetch (must start with http:// or https://)."),
        "format": strProp(
            "Output format. 'markdown' converts HTML to readable markdown (default). "
                ~ "'text' extracts plain text. 'html' returns raw HTML.",
            ["markdown", "text", "html"]),
        "timeout": intProp(
            "Request timeout in seconds (1-120, default 30).", noBound, 1, 120),
    ], ["url"]));
    list ~= functionTool("snapshot",
        "Collapse prior exploration turns into a compact summary to free "
            ~ "context. save sets a checkpoint; restore replaces the turns since "
            ~ "with your summary.",
        params([
        "action": strProp(
            "save: Set an explicit checkpoint (requires label). "
                ~ "restore: Collapse turns since checkpoint into summary. "
                ~ "cancel: Clear explicit checkpoint. "
                ~ "status: Report current state.",
            ["save", "restore", "cancel", "status"]),
        "label": strProp("Label for save checkpoint (max 100 chars). Required for save."),
        "summary": strProp(
            "Summary to replace the collapsed turns (max 4000 chars). "
                ~ "Required for restore. Include file paths, function names, "
                ~ "line numbers, and key decisions."),
        "force": boolProp(
            "Override dirty scope protection. Use when the scope contains writes/commands "
                ~ "and you're confident the summary captures them. Default false.", false),
    ], ["action"]));
    list ~= functionTool("view_image",
        "View an image file (PNG, JPEG, GIF, WebP, BMP).",
        params([
        "image_path": strProp("Path to the image file."),
        "question": strProp(
            "Optional question about the image. If omitted, describe what you see."),
    ], ["image_path"]));
    if (commandsUnrestricted || resolvedCommands.length != 0)
    {
        list ~= functionTool(runCommandToolName, runCommandDescription(
                commandsUnrestricted, shellAllowed, resolvedCommands),
            commandParams(argvCommandProp()));
        if (commandsUnrestricted && shellAllowed)
            list ~= functionTool(runShellToolName, shellCommandDescription,
                commandParams(strProp(shellCommandPropText)));
        if (commandsUnrestricted)
            list ~= functionTool(runPythonToolName, pythonToolDescription,
                params([
                "code": strProp(pythonCodePropText),
                "timeout": intProp(timeoutDescription, defaultTimeout, 1,
                    maxTimeout),
            ], ["code"]));
    }
    if (catalog !is null && catalog.length)
        list ~= useSkillTool(catalog);
    JSONValue result;
    result.array = list;
    return result;
}

/// The outline `files` property: one {file_path, depth?} object per entry.
private JSONValue outlineFilesProp()
{
    JSONValue v;
    v["type"] = "array";
    v["description"] = format(
        "List of files or directories to outline (batch mode, max %s).",
        maxOutlineFiles);
    v["items"] = params([
        "file_path": strProp("Path to a file or directory to outline."),
        "depth": intProp("Per-file nesting depth override.", noBound, 1, 3),
    ], ["file_path"]);
    v["maxItems"] = JSONValue(maxOutlineFiles);
    return v;
}

/// The todo `tasks` property: a single string or an array of strings.
private JSONValue tasksProp()
{
    JSONValue str;
    str["type"] = "string";
    JSONValue items;
    items["type"] = "string";
    JSONValue array;
    array["type"] = "array";
    array["items"] = items;
    JSONValue oneOf;
    oneOf.array = [str, array];
    JSONValue v;
    v["oneOf"] = oneOf;
    v["description"] = "For 'add': one or more task descriptions (each max 500 "
        ~ "chars). For 'done'/'remove': text matching existing tasks (prefix "
        ~ "match, case-insensitive). Not needed for 'list' or 'clear'. "
        ~ "Accepts a single string or a list of strings.";
    return v;
}

/++
The use_skill schema: the name enum is always set (the machine-readable
constraint), and the description names the skills when that list stays
short enough to read, else points at the enum.
+/
private JSONValue useSkillTool(const(SkillInfo[string]) catalog)
{
    auto names = skillNames(catalog);
    const joined = join(names, ", ");
    string description;
    if (joined.length <= 200)
        description = "Activate a skill to get detailed instructions. "
            ~ "Available skills: " ~ joined ~ ". "
            ~ "Use this instead of searching for SKILL.md files.";
    else
        description = "Activate a skill to get detailed instructions. "
            ~ format("%s skills available (see enum). ", names.length)
            ~ "Use this instead of searching for SKILL.md files.";
    return functionTool(useSkillToolName, description,
        params(["name": strProp("The skill name to activate.", names)], ["name"]));
}

// ---------- dispatch ----------

/// Why a command tool is not on the session: the two modes that hide it.
enum shellGateError = "error: run_shell_command is not available in this "
    ~ "session. Use run_command with an array of strings, or enable "
    ~ "--commands all.";
/// Why `run_python` is off the session: it needs unrestricted commands.
enum pythonGateError = "error: run_python tool is not available in this "
    ~ "session. Enable --commands all (or --yolo) to allow arbitrary code "
    ~ "execution.";

/// Tools every configuration serves, and the schemas always advertise.
enum string[] baseTools = [
    "read_file", "read_multiple_files", "write_file", "edit_file", "delete_file",
    "list_files", "grep", "think", "todo", "outline", "fetch_url",
    "snapshot", "view_image",
];

/++
Tool names the loop may receive; unknown names get this list back. The
command tools stay on it in every mode because dispatch gates them with
a "not available" answer rather than calling them unknown, and the shell
tool joins only where it can run.
+/
enum string[] availableTools = baseTools ~ ["run_command", "run_python"];

/// The name a schema advertises, or null when the entry is not shaped
/// like one. Optional keys are read through pointer lookups: a direct
/// index on a missing key throws.
private string schemaName(const JSONValue tool)
{
    const fn = argOf(tool, "function");
    if (fn is null)
        return null;
    const name = argOf(*fn, "name");
    return name !is null && name.type == JSONType.string ? name.str : null;
}

/// The schema a goal in flight advertises alongside the session's tools.
private JSONValue goalToolSchema()
{
    return functionTool(completeGoalTool,
        "Mark the active goal complete. ONLY call this after running a "
            ~ "completion audit that maps every explicit requirement in the "
            ~ "objective to real evidence in the workspace (files, command "
            ~ "output, test results). If you are blocked or need user input, "
            ~ "do NOT call this — return final text explaining the blocker "
            ~ "instead.",
        params(null, []));
}

/++
Put `complete_goal` on a live schema list, or take it off. The loop keeps
one list for the whole session, so a launch adds the tool once and a
teardown removes it when nothing is in flight.
+/
void setGoalTool(ref JSONValue schemas, const bool enabled)
{
    if (enabled)
    {
        foreach (const tool; schemas.array)
            if (schemaName(tool) == completeGoalTool)
                return;
        schemas.array ~= goalToolSchema();
    }
    else
    {
        JSONValue[] kept;
        foreach (tool; schemas.array)
            if (schemaName(tool) != completeGoalTool)
                kept ~= tool;
        schemas.array = kept;
    }
}

/// Alternate names models still emit, mapped to an available tool. They
/// produce a "did you mean" error rather than dispatching.
private string aliasTarget(const(string) name)
{
    switch (name)
    {
    case "search":
    case "search_files":
        return "grep";
    case "find_files":
        return "list_files";
    case "create_file":
    case "file_write":
        return "write_file";
    case "file_read":
        return "read_file";
    case "read_files":
        return "read_multiple_files";
    case "file_edit":
        return "edit_file";
    case "code_outline":
    case "file_outline":
        return "outline";
    case "execute_command":
    case "terminal":
        return "run_command";
    case "python":
    case "execute_python":
        return "run_python";
    case "execute_shell_command":
    case "shell_command":
    case "shell":
    case "bash":
        return runShellToolName;
    default:
        return null;
    }
}

private string unknownTool(const(string) name, bool shellAllowed)
{
    auto suggestion = aliasTarget(name);
    if (suggestion !is null)
    {
        // The shell tool is not advertised everywhere, so pointing at it
        // would send the model to a gate it cannot pass.
        if (suggestion == runShellToolName && !shellAllowed)
            suggestion = "run_command";
        return format(
            "error: tool '%s' raised KeyError: Unknown tool: '%s'. Did you mean '%s'?",
            name, name, suggestion);
    }
    string[] names = availableTools.dup;
    if (shellAllowed)
        names ~= runShellToolName;
    return format(
        "error: tool '%s' raised KeyError: Unknown tool: '%s'. Available tools: %s",
        name, name, join(names, ", "));
}

/++
Route one tool call to its implementation. Never throws: every failure
comes back as the `error: ...` string the loop shows the model, including
the exact text the loop would otherwise wrap around a raised exception
(unknown tool, missing argument, wrong type).
+/
string dispatch(const(string) name, const(JSONValue) args, const(ToolContext) ctx,
    const(string) toolCallId = "")
{
    try
        return dispatchCall(name, args, ctx, toolCallId);
    catch (Exception e)
        return format("error: tool '%s' raised %s: %s", name, exTypeName(e), e.msg);
}

private string dispatchCall(const(string) name, const(JSONValue) args,
    const(ToolContext) ctx, const(string) toolCallId)
{
    // Nothing can route around this gate: a goal out of its token budget
    // runs only the wrap-up tools.
    GoalState goal = goalOf(ctx);
    if (goal !is null && goal.budgetExhausted)
        if (auto err = budgetGateDecision(name, args))
            return err;

    if (args.type != JSONType.object)
        return format("error: tool '%s' raised TypeError: arguments must be a JSON object", name);

    if (name == completeGoalTool)
        return completeGoal(args, goal);

    // MCP tools route by namespace before the built-in switch.
    if (startsWith(name, mcpToolPrefix))
    {
        if (ctx.mcp is null)
            return format(
                "error: MCP tool '%s' called but no MCP manager is active", name);
        // MCP results size-guard themselves: spill at 20KB, not the
        // built-in inline cap, so maxOutputBytes does not apply here.
        return mcpClientOf(ctx).call(name, args);
    }

    switch (name)
    {
    case "read_file":
        // The reference coerces the integers before it touches file_path,
        // so a bad offset reports itself even when the path is missing.
        auto offset = 0L;
        auto limit = 0L;
        auto tailLines = 0L;
        auto hasTail = false;
        if (auto err = parseReadRequest(args, ctx, offset, limit, hasTail, tailLines))
            return err;
        string filePath;
        if (auto err = requireStr(args, name, "file_path", filePath))
            return err;
        return readFile(filePath, ctx, offset, limit, hasTail ? tailLines : -1);

    case "read_multiple_files":
        return readFiles(args, ctx);

    case "write_file":
        string filePath;
        if (auto err = requireStr(args, name, "file_path", filePath))
            return err;
        auto c = argOf(args, "content");
        auto hasContent = c !is null && c.type != JSONType.null_;
        const mv = argOf(args, "move_from");
        string moveFrom;
        if (mv !is null && mv.type != JSONType.null_)
        {
            if (mv.type != JSONType.string)
                return typeErr(name, "move_from", "a string");
            moveFrom = mv.str;
        }
        return writeFile(filePath, hasContent ? *c : JSONValue.init, hasContent, moveFrom, ctx);

    case "edit_file":
        string filePath, oldString, newString;
        if (auto err = requireStr(args, name, "file_path", filePath))
            return err;
        if (auto err = requireStr(args, name, "old_string", oldString))
            return err;
        if (auto err = requireStr(args, name, "new_string", newString))
            return err;
        auto ra = argOf(args, "replace_all");
        auto replaceAll = ra !is null && isTruthy(*ra);
        auto lineNumber = 0L;
        auto ln = argOf(args, "line_number");
        if (ln !is null && ln.type != JSONType.null_)
            if (auto err = coerceInt(*ln, "line_number", lineNumber))
                return err;
        string checksum;
        const cs = argOf(args, "checksum");
        if (cs !is null && cs.type == JSONType.string)
            checksum = cs.str;
        return editFile(filePath, oldString, newString, ctx, replaceAll, lineNumber, checksum);

    case "delete_file":
        string filePath;
        if (auto err = requireStr(args, name, "file_path", filePath))
            return err;
        return deleteFile(filePath, ctx, toolCallId);

    case "list_files":
        string pattern;
        if (auto err = requireStr(args, name, "pattern", pattern))
            return err;
        auto path = optionalStr(args, "path", defaultReadPath);
        return listFiles(pattern, path, ctx);

    case "grep":
        string pattern;
        if (auto err = requireStr(args, name, "pattern", pattern))
            return err;
        auto path = optionalStr(args, "path", defaultReadPath);
        auto include = optionalStr(args, "include", "");
        auto ci = argOf(args, "case_insensitive");
        auto caseInsensitive = ci !is null && isTruthy(*ci);
        auto contextLines = 0L;
        auto cl = argOf(args, "context_lines");
        if (cl !is null && cl.type != JSONType.null_)
            if (auto err = coerceInt(*cl, "context_lines", contextLines))
                return err;
        return grep(pattern, path, ctx, include, caseInsensitive, contextLines);

    case "think":
        if (ctx.thinking is null)
            return "error: think tool is not available";
        return thinkingOf(ctx).process(args);

    case "todo":
        if (ctx.todo is null)
            return "error: todo tool is not available";
        return todoOf(ctx).process(args);

    case "outline":
        return outlineTool(args, ctx);

    case "fetch_url":
        return fetchTool(args, ctx);

    case "view_image":
        if (ctx.images is null)
            return "error: view_image tool is not available";
        return viewImage(args, ctx);

    case "snapshot":
        if (ctx.snapshot is null)
            return "error: snapshot tool is not available";
        return snapshotOf(ctx).process(args, messagesBoxOf(ctx), toolCallId);

    case runCommandToolName:
    case runShellToolName:
        // The gate comes before the arguments, as in the reference: a
        // shell call is refused even when its command is missing.
        if (name == runShellToolName && !ctx.shellAllowed)
            return shellGateError;
        return runCommandCall(name, args, ctx);

    case "run_python":
        if (!ctx.commandsUnrestricted)
            return pythonGateError;
        return runPythonCall(args, ctx);

    case useSkillToolName:
        string skillName;
        if (auto err = requireStr(args, name, "name", skillName))
            return err;
        return activateSkill(skillName, ctx.skills);

    default:
        return unknownTool(name, ctx.shellAllowed);
    }
}

version (unittest)
{
    import std.uuid : randomUUID;

    import std.algorithm : canFind, map;
    import std.array : array;
    import std.file : tempDir;
    import std.json : parseJSON;

    /// Empty JSON object: the args value a dispatch call sees when the
    /// model sent no arguments at all.
    private JSONValue jobj()
    {
        return parseJSON("{}");
    }

    /// std.file.read returns void[]; test text through a trusted hop so
    /// -preview=safer allows the cast.
    private string readText(const(string) path) @trusted
    {
        return cast(string) read(path);
    }

    /// Fresh scratch workspace; caller cleans up with cleanupScratch.
    private string scratchDir()
    {
        auto dir = buildPath(tempDir(), "mbaete-tools-" ~ randomUUID().toString.replace("-", ""));
        mkdirRecurse(dir);
        return realPathOf(dir);
    }

    private void cleanupScratch(const(string) dir)
    {
        try
            rmdirRecurse(dir);
        catch (Exception)
        {
        }
    }

    @("a restricted loop refuses a tool outside its allowlist")
    unittest
    {
        const msg = toolDenied("write_file", ["grep", "read_file"]);
        assert(msg == "error: tool 'write_file' is not available in this "
            ~ "isolated run; available tools: grep, read_file");
        // the names come out sorted even when the list was not
        const sorted = toolDenied("x", ["todo", "grep"]);
        assert(sorted.canFind("grep, todo"));
    }

    @("schemas advertise the built-in tools")
    unittest
    {
        auto json = parseJSON(toolSchemas().toJSON());
        assert(json.type == JSONType.array);
        // The default build discovers no skills and runs no command mode,
        // so only the unconditional tools are advertised.
        assert(json.array.length == baseTools.length);
        string[] names;
        foreach (tool; json.array)
        {
            auto fn = tool["function"];
            names ~= fn["name"].str;
            auto parameters = fn["parameters"];
            assert(parameters["type"].str == "object");
            foreach (req; parameters["required"].array)
                assert(req.str in parameters["properties"].object);
        }
        foreach (n; baseTools)
            assert(names.canFind(n));
        foreach (n; names)
            assert(availableTools.canFind(n));
    }

    @("command tools follow the command mode")
    unittest
    {
        string[] namesOf(const(JSONValue) json)
        {
            string[] names;
            foreach (tool; json.array)
                names ~= tool["function"]["name"].str;
            return names;
        }

        // Whitelist: run_command only, and the description names the list.
        string[string] allowed = ["git": "/usr/bin/git", "ls": "/bin/ls"];
        auto white = parseJSON(toolSchemas(defaultMaxReadLines, null, false,
                false, allowed).toJSON());
        assert(namesOf(white) == baseTools ~ ["run_command"]);
        foreach (tool; white.array)
            if (tool["function"]["name"].str == "run_command")
                assert(tool["function"]["description"].str ==
                    "Run a command and return its output. "
                    ~ "Allowed commands: git, ls.");

        // Full mode: the argv tool points at the shell tool, which joins it,
        // and so does the interpreter.
        auto full = parseJSON(toolSchemas(defaultMaxReadLines, null, true, true)
                .toJSON());
        auto fullNames = namesOf(full);
        assert(fullNames.canFind("run_command"));
        assert(fullNames.canFind("run_shell_command"));
        assert(fullNames.canFind("run_python"));
        foreach (tool; full.array)
            if (tool["function"]["name"].str == "run_command")
                assert(tool["function"]["description"].str
                    .canFind("use run_shell_command"));

        // Disabled: none of the three is advertised.
        auto off = namesOf(parseJSON(toolSchemas().toJSON()));
        foreach (n; ["run_command", "run_shell_command", "run_python"])
            assert(!off.canFind(n));
    }

    @("use_skill appears only with a catalog and names the skills")
    unittest
    {
        auto base = parseJSON(toolSchemas().toJSON());
        foreach (tool; base.array)
            assert(tool["function"]["name"].str != "use_skill");

        SkillInfo[string] catalog;
        catalog["ship"] = SkillInfo("ship", "Ship it", "/s/ship", false);
        catalog["audit"] = SkillInfo("audit", "Check it", "/s/audit", false);
        auto withSkills = parseJSON(toolSchemas(defaultMaxReadLines, catalog).toJSON());
        assert(withSkills.array.length == base.array.length + 1);
        JSONValue skillTool;
        foreach (tool; withSkills.array)
            if (tool["function"]["name"].str == "use_skill")
                skillTool = tool;
        assert(skillTool.type == JSONType.object);
        auto fn = skillTool["function"];
        assert(fn["description"].str.canFind("Available skills: audit, ship"));
        auto nameProp = fn["parameters"]["properties"]["name"];
        assert(nameProp["enum"].array.map!(v => v.str).array == [
            "audit", "ship"
        ]);
        assert(fn["parameters"]["required"].array[0].str == "name");

        // A long catalog falls back to a count instead of a name list.
        SkillInfo[string] many;
        foreach (i; 0 .. 40)
        {
            const n = format("skill-%s-long-suffix", i);
            many[n] = SkillInfo(n, "", "/s/" ~ n, false);
        }
        auto big = parseJSON(toolSchemas(defaultMaxReadLines, many).toJSON());
        foreach (tool; big.array)
            if (tool["function"]["name"].str == "use_skill")
                assert(tool["function"]["description"].str.canFind("40 skills available"));
    }

    @("use_skill activates a catalog entry and refuses an unknown one")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        mkdirRecurse(buildPath(dir, "skills", "deploy"));
        write(buildPath(dir, "skills", "deploy", "SKILL.md"),
            "---\nname: deploy\ndescription: Ship it\n---\n\nShip it now.\n");
        ctx.skills = [
            "deploy": SkillInfo("deploy", "Ship it",
                buildPath(dir, "skills", "deploy"), true)
        ];

        JSONValue a;
        a["name"] = JSONValue("deploy");
        const hit = dispatch("use_skill", a, ctx);
        assert(hit.canFind("[Skill: deploy activated]"));
        assert(hit.canFind("Ship it now."));

        JSONValue bad;
        bad["name"] = JSONValue("nope");
        assert(dispatch("use_skill", bad, ctx) == "error: unknown skill: 'nope'");
        assert(dispatch("use_skill", jobj(), ctx)
                == "error: tool 'use_skill' raised KeyError: 'name'");
        // No skills at all: the tool is not advertised and dispatch says so.
        auto empty = ToolContext(dir);
        assert(dispatch("use_skill", a, empty) == "error: unknown skill: 'deploy'");
    }

    @("think and todo need their session state")
    unittest
    {
        auto bare = ToolContext(tempDir());
        assert(dispatch("think", jobj(), bare)
                == "error: think tool is not available");
        assert(dispatch("todo", jobj(), bare)
                == "error: todo tool is not available");

        auto ctx = ToolContext(tempDir());
        ctx.thinking = new ThinkingState;
        ctx.todo = new TodoState;
        auto thought = parseJSON(`{"thought":"plan"}`);
        auto recorded = dispatch("think", thought, ctx);
        assert(recorded.canFind("history_length"));
        auto listed = dispatch("todo", parseJSON(`{"action":"list"}`), ctx);
        assert(listed.canFind("total"));
        // both advertise in the schema and the unknown-tool list
        auto names = parseJSON(toolSchemas().toJSON());
        string[] advertised;
        foreach (tool; names.array)
            advertised ~= tool["function"]["name"].str;
        assert(advertised.canFind("think") && advertised.canFind("todo"));
        assert(unknownTool("thinkx", false).canFind("think"));
        // a shell alias points at the shell tool only where it can run
        assert(unknownTool("bash", false).canFind("Did you mean 'run_command'"));
        assert(unknownTool("bash", true)
            .canFind("Did you mean 'run_shell_command'"));
    }

    @("read_file numbers lines, paginates and appends a checksum")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        write(buildPath(dir, "f.txt"), "one\ntwo\nthree\n");

        JSONValue a;
        a["file_path"] = JSONValue("f.txt");
        auto full = dispatch("read_file", a, ctx);
        assert(full.canFind("1: one"));
        assert(full.canFind("3: three"));
        assert(full.canFind("[checksum=" ~ checksumOf(cast(const(ubyte)[]) "one\ntwo\nthree\n")));

        a["offset"] = JSONValue(2);
        auto rest = dispatch("read_file", a, ctx);
        assert(!rest.canFind("1: one"));
        assert(rest.canFind("2: two"));

        JSONValue b;
        b["file_path"] = JSONValue("f.txt");
        b["limit"] = JSONValue(1);
        auto windowed = dispatch("read_file", b, ctx);
        assert(windowed.canFind("[2 more lines, use offset=2 to continue]"));

        JSONValue t;
        t["file_path"] = JSONValue("f.txt");
        t["tail_lines"] = JSONValue(2);
        auto tail = dispatch("read_file", t, ctx);
        assert(tail.canFind("2: two") && tail.canFind("3: three"));
        assert(!tail.canFind("1: one"));
    }

    @("read_file argument guards")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        write(buildPath(dir, "f.txt"), "x\n");

        const noPath = dispatch("read_file", jobj(), ctx);
        assert(noPath == "error: tool 'read_file' raised KeyError: 'file_path'");

        JSONValue a;
        a["file_path"] = JSONValue("f.txt");
        a["offset"] = JSONValue(true);
        assert(dispatch("read_file", a, ctx) == "error: offset must be an integer, not a boolean");

        JSONValue c;
        c["file_path"] = JSONValue("f.txt");
        c["tail_lines"] = JSONValue(true);
        assert(dispatch("read_file", c, ctx)
                == "error: tail_lines must be an integer line count, not a boolean");

        JSONValue d;
        d["file_path"] = JSONValue("f.txt");
        d["offset"] = JSONValue(2);
        d["tail_lines"] = JSONValue(3);
        assert(dispatch("read_file", d, ctx).canFind("cannot combine 'offset' and 'tail_lines'"));

        JSONValue m;
        m["file_path"] = JSONValue("missing.txt");
        assert(dispatch("read_file", m, ctx).canFind("path does not exist"));
    }

    @("read_multiple_files batches reads with inline errors")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        write(buildPath(dir, "a.txt"), "one\ntwo\nthree\n");
        write(buildPath(dir, "b.txt"), "beta\n");

        JSONValue a;
        a["file_path"] = JSONValue("a.txt");
        a["limit"] = JSONValue(2);
        JSONValue b;
        b["file_path"] = JSONValue("b.txt");
        JSONValue missing;
        missing["file_path"] = JSONValue("gone.txt");
        JSONValue files;
        files.array = [a, b, missing];
        JSONValue args;
        args["files"] = files;

        auto out_ = dispatch("read_multiple_files", args, ctx);
        assert(out_.canFind("files_succeeded: 2"));
        assert(out_.canFind("files_with_errors: 1"));
        assert(out_.canFind("batch_truncated: false"));
        assert(out_.canFind("=== FILE: a.txt ==="));
        assert(out_.canFind("request: offset=1 limit=2"));
        assert(out_.canFind("content_truncated: true"));
        assert(out_.canFind("2: two"));
        assert(!out_.canFind("3: three"));
        assert(out_.canFind("[next_offset=3]"));
        assert(out_.canFind("checksum: "
                ~ checksumOf(cast(const(ubyte)[]) "one\ntwo\nthree\n")));
        assert(!out_.canFind("[checksum=")); // extracted into its own line
        assert(out_.canFind("=== FILE: b.txt ==="));
        assert(out_.canFind("=== FILE: gone.txt ==="));
        assert(out_.canFind("status: error"));
        assert(out_.canFind("error: path does not exist"));

        // A bare path string wraps into a one-entry batch.
        JSONValue bare;
        bare["files"] = JSONValue("b.txt");
        auto one = dispatch("read_multiple_files", bare, ctx);
        assert(one.canFind("=== FILE: b.txt ===") && one.canFind("1: beta"));
        assert(one.canFind("files_succeeded: 1"));
    }

    @("read_multiple_files guards malformed batches")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        mkdirRecurse(buildPath(dir, "sub"));
        write(buildPath(dir, "f.txt"), "x\n");

        JSONValue empty;
        empty.array = [];
        JSONValue a;
        a["files"] = empty;
        assert(dispatch("read_multiple_files", a, ctx)
                .canFind("requires a non-empty 'files' array"));

        JSONValue notArray;
        notArray["files"] = JSONValue(1);
        assert(dispatch("read_multiple_files", notArray, ctx)
                == "error: 'files' must be an array");

        JSONValue[] arr;
        foreach (i; 0 .. maxReadFiles + 1)
        {
            JSONValue item;
            item["file_path"] = JSONValue("f.txt");
            arr ~= item;
        }
        JSONValue many;
        many.array = arr;
        JSONValue over;
        over["files"] = many;
        assert(dispatch("read_multiple_files", over, ctx)
                .canFind("maximum is 20"));

        JSONValue[] single;
        JSONValue number;
        number["file_path"] = JSONValue(5);
        single ~= number;
        JSONValue badType;
        badType.array = single;
        JSONValue badArgs;
        badArgs["files"] = badType;
        auto wrongType = dispatch("read_multiple_files", badArgs, ctx);
        assert(wrongType.canFind("raised TypeError: 'file_path' must be a string"));
        assert(wrongType.canFind("files_with_errors: 1"));

        JSONValue[] mixed;
        mixed ~= JSONValue(7);
        JSONValue mixedArr;
        mixedArr.array = mixed;
        JSONValue mixedArgs;
        mixedArgs["files"] = mixedArr;
        auto badEntry = dispatch("read_multiple_files", mixedArgs, ctx);
        assert(badEntry.canFind("expected object or string, got int"));

        JSONValue[] dirs;
        JSONValue dirEntry;
        dirEntry["file_path"] = JSONValue("sub");
        dirs ~= dirEntry;
        JSONValue dirArr;
        dirArr.array = dirs;
        JSONValue dirArgs;
        dirArgs["files"] = dirArr;
        assert(dispatch("read_multiple_files", dirArgs, ctx)
                .canFind("is a directory, use read_file to list directories"));

        // tail_lines with an explicit offset refuses, like read_file.
        JSONValue[] tails;
        JSONValue t;
        t["file_path"] = JSONValue("f.txt");
        t["offset"] = JSONValue(1);
        t["tail_lines"] = JSONValue(3);
        tails ~= t;
        JSONValue tailArr;
        tailArr.array = tails;
        JSONValue tailArgs;
        tailArgs["files"] = tailArr;
        assert(dispatch("read_multiple_files", tailArgs, ctx)
                .canFind("cannot combine 'offset' and 'tail_lines'"));
    }

    @("batch reads stage the guard until a section is emitted")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        ctx.tracker = new FileAccessTracker;
        ctx.maxOutputBytes = 200;
        write(buildPath(dir, "a.txt"), "x\n");
        write(buildPath(dir, "b.txt"), "y\n");

        JSONValue a;
        a["file_path"] = JSONValue("a.txt");
        JSONValue b;
        b["file_path"] = JSONValue("b.txt");
        JSONValue files;
        files.array = [a, b];
        JSONValue args;
        args["files"] = files;

        auto out_ = dispatch("read_multiple_files", args, ctx);
        assert(out_.canFind("=== FILE: a.txt ==="));
        assert(!out_.canFind("=== FILE: b.txt ==="));
        assert(out_.canFind("batch_truncated: true"));
        assert(out_.canFind("[batch_truncated: 1 file(s) skipped due to size limit]"));

        // The emitted section counts as a read; the dropped one does not.
        JSONValue w;
        w["file_path"] = JSONValue("a.txt");
        w["content"] = JSONValue("new");
        assert(dispatch("write_file", w, ctx).canFind("Wrote 3 bytes to a.txt"));
        w["file_path"] = JSONValue("b.txt");
        assert(dispatch("write_file", w, ctx).canFind("hasn't been read first"));
        assert(readText(buildPath(dir, "b.txt")) == "y\n");
    }

    @("the batch schema caps files and requires file_path")
    unittest
    {
        auto json = parseJSON(toolSchemas().toJSON());
        foreach (tool; json.array)
            if (tool["function"]["name"].str == "read_multiple_files")
            {
                auto files = tool["function"]["parameters"]["properties"]["files"];
                assert(files["type"].str == "array");
                assert(files["maxItems"].integer == maxReadFiles);
                auto item = files["items"].object;
                assert(item["required"].array[0].str == "file_path");
                assert(item["properties"]["offset"].object["default"].integer == 1);
                assert(item["properties"]["tail_lines"].object["minimum"].integer == 1);
                return;
            }
        assert(false, "read_multiple_files schema missing");
    }

    @("write_file writes, moves and refuses contradictory modes")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);

        JSONValue a;
        a["file_path"] = JSONValue("out.txt");
        a["content"] = JSONValue("hello");
        auto wrote = dispatch("write_file", a, ctx);
        assert(wrote.canFind("Wrote 5 bytes to out.txt"));
        assert(readText(buildPath(dir, "out.txt")) == "hello");

        JSONValue both;
        both["file_path"] = JSONValue("out.txt");
        both["content"] = JSONValue("x");
        both["move_from"] = JSONValue("other.txt");
        assert(dispatch("write_file", both, ctx).canFind("mutually exclusive"));

        JSONValue neither;
        neither["file_path"] = JSONValue("out.txt");
        assert(dispatch("write_file", neither, ctx).canFind("requires exactly one"));

        write(buildPath(dir, "from.txt"), "payload");
        JSONValue mv;
        mv["file_path"] = JSONValue("to.txt");
        mv["move_from"] = JSONValue("from.txt");
        auto moved = dispatch("write_file", mv, ctx);
        assert(moved.canFind("Moved from.txt -> to.txt"));
        assert(!exists(buildPath(dir, "from.txt")));
        assert(readText(buildPath(dir, "to.txt")) == "payload");
    }

    @("edit_file replaces, verifies checksums and protects the project config")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        write(buildPath(dir, "e.txt"), "hello world\n");
        auto bytes = cast(const(ubyte)[]) "hello world\n";

        JSONValue a;
        a["file_path"] = JSONValue("e.txt");
        a["old_string"] = JSONValue("world");
        a["new_string"] = JSONValue("there");
        a["checksum"] = JSONValue(checksumOf(bytes));
        auto edited = dispatch("edit_file", a, ctx);
        assert(edited.canFind("Edited e.txt"));
        assert(readText(buildPath(dir, "e.txt")) == "hello there\n");

        JSONValue bad;
        bad["file_path"] = JSONValue("e.txt");
        bad["old_string"] = JSONValue("there");
        bad["new_string"] = JSONValue("gone");
        bad["checksum"] = JSONValue("deadbeef");
        assert(dispatch("edit_file", bad, ctx).canFind("checksum mismatch"));

        JSONValue miss;
        miss["file_path"] = JSONValue("e.txt");
        miss["old_string"] = JSONValue("absent text");
        miss["new_string"] = JSONValue("x");
        auto notFound = dispatch("edit_file", miss, ctx);
        assert(notFound.canFind("error: edit_file:"));
        assert(notFound.canFind("old_string not found"));

        write(buildPath(dir, projectConfigFileName), "x = 1\n");
        JSONValue prot;
        prot["file_path"] = JSONValue(projectConfigFileName);
        prot["old_string"] = JSONValue("x = 1");
        prot["new_string"] = JSONValue("x = 2");
        assert(dispatch("edit_file", prot, ctx).canFind("must never be modified"));
    }

    @("delete_file trashes files and refuses directories")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        write(buildPath(dir, "gone.txt"), "bye");
        mkdirRecurse(buildPath(dir, "sub"));

        JSONValue a;
        a["file_path"] = JSONValue("gone.txt");
        auto trashed = dispatch("delete_file", a, ctx, "call-42");
        assert(trashed.canFind("Trashed gone.txt -> .mbaete/trash/"));
        assert(!exists(buildPath(dir, "gone.txt")));
        auto index = readText(buildPath(dir, runtimeDirName, trashDirName, trashIndexName));
        assert(index.canFind("call-42"));
        assert(index.canFind("gone.txt"));

        JSONValue d;
        d["file_path"] = JSONValue("sub");
        assert(dispatch("delete_file", d, ctx).canFind("is a directory"));
    }

    @("the read-before-write guard holds until the file is read")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        ctx.tracker = new FileAccessTracker;
        write(buildPath(dir, "note.txt"), "original\n");

        JSONValue w;
        w["file_path"] = JSONValue("note.txt");
        w["content"] = JSONValue("clobbered");
        assert(dispatch("write_file", w, ctx).canFind("hasn't been read first"));
        assert(readText(buildPath(dir, "note.txt")) == "original\n");

        JSONValue e;
        e["file_path"] = JSONValue("note.txt");
        e["old_string"] = JSONValue("original");
        e["new_string"] = JSONValue("changed");
        assert(dispatch("edit_file", e, ctx).canFind("hasn't been read first"));

        JSONValue r;
        r["file_path"] = JSONValue("note.txt");
        assert(dispatch("read_file", r, ctx).canFind("original"));
        assert(dispatch("edit_file", e, ctx).canFind("Edited note.txt"));
        assert(readText(buildPath(dir, "note.txt")) == "changed\n");

        // A file the model wrote itself, and a brand new one, need no read.
        JSONValue n;
        n["file_path"] = JSONValue("fresh.txt");
        n["content"] = JSONValue("new");
        assert(dispatch("write_file", n, ctx).canFind("Wrote 3 bytes to fresh.txt"));
        n["content"] = JSONValue("again");
        assert(dispatch("write_file", n, ctx).canFind("Wrote 5 bytes to fresh.txt"));

        // delete_file records the write, so recreating the path is allowed.
        JSONValue d;
        d["file_path"] = JSONValue("fresh.txt");
        assert(dispatch("delete_file", d, ctx).canFind("Trashed fresh.txt"));
        n["content"] = JSONValue("back");
        assert(dispatch("write_file", n, ctx).canFind("Wrote 4 bytes to fresh.txt"));

        // A disabled tracker guards nothing.
        auto off = ToolContext(dir);
        write(buildPath(dir, "other.txt"), "x");
        JSONValue o;
        o["file_path"] = JSONValue("other.txt");
        o["content"] = JSONValue("y");
        assert(dispatch("write_file", o, off).canFind("Wrote 1 bytes to other.txt"));
    }

    @("list_files matches globs and rejects unsafe patterns")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        mkdirRecurse(buildPath(dir, "src"));
        write(buildPath(dir, "src", "a.d"), "void a() {}\n");
        write(buildPath(dir, "src", "b.txt"), "note\n");
        write(buildPath(dir, "root.md"), "# root\n");

        JSONValue a;
        a["pattern"] = JSONValue("**/*.d");
        auto listed = dispatch("list_files", a, ctx);
        assert(listed.canFind("src/a.d"));
        assert(!listed.canFind("b.txt"));

        JSONValue up;
        up["pattern"] = JSONValue("../x");
        assert(dispatch("list_files", up, ctx).canFind("contains '..'"));

        // absolute glob: split into root + pattern, then the sandbox refuses it
        JSONValue abs;
        abs["pattern"] = JSONValue("/etc/*.conf");
        assert(dispatch("list_files", abs, ctx).canFind("outside base directory"));
    }

    @("grep filters by include, folds case and marks context")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        write(buildPath(dir, "code.d"), "first needle\nplain line\nsecond needle\n");
        write(buildPath(dir, "notes.txt"), "needle in txt\n");

        JSONValue a;
        a["pattern"] = JSONValue("needle");
        a["include"] = JSONValue("*.d");
        auto found = dispatch("grep", a, ctx);
        assert(found.canFind("Found 2 matches"));
        assert(found.canFind("code.d"));
        assert(!found.canFind("notes.txt"));

        // no include here: case folding hits both files, 2 + 1 lines
        JSONValue ci;
        ci["pattern"] = JSONValue("NEEDLE");
        ci["case_insensitive"] = JSONValue(true);
        assert(dispatch("grep", ci, ctx).canFind("Found 3 matches"));

        JSONValue plain;
        plain["pattern"] = JSONValue("NEEDLE");
        assert(dispatch("grep", plain, ctx).canFind("No matches found."));

        JSONValue ctxLines;
        ctxLines["pattern"] = JSONValue("needle");
        ctxLines["include"] = JSONValue("*.d");
        ctxLines["context_lines"] = JSONValue(1);
        auto withCtx = dispatch("grep", ctxLines, ctx);
        assert(withCtx.canFind("<<<"));
        assert(withCtx.canFind("plain line"));

        JSONValue absInc;
        absInc["pattern"] = JSONValue("needle");
        absInc["include"] = JSONValue("/etc/*");
        assert(dispatch("grep", absInc, ctx).canFind("must be relative"));

        JSONValue bad;
        bad["pattern"] = JSONValue("a(");
        assert(dispatch("grep", bad, ctx).canFind("error: invalid regex"));
    }

    @("dispatch reports unknown tools and bad argument shapes")
    unittest
    {
        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        auto ctx = ToolContext(dir);

        auto aliased = dispatch("search", jobj(), ctx);
        assert(aliased.canFind("Did you mean 'grep'?"));

        auto bogus = dispatch("frobnicate", jobj(), ctx);
        assert(bogus.canFind("Available tools: read_file"));

        auto shape = dispatch("grep", JSONValue("not an object"), ctx);
        assert(shape.canFind("arguments must be a JSON object"));

        const missing = dispatch("list_files", jobj(), ctx);
        assert(missing == "error: tool 'list_files' raised KeyError: 'pattern'");
    }

    @("path and glob helpers")
    unittest
    {
        assert(fullGlobMatch("**/*.py", "a/b/c.py"));
        assert(!fullGlobMatch("*.py", "a/b.py"));
        assert(fullGlobMatch("src/**/*.ts", "src/x.ts"));
        assert(fullGlobMatch("*", "top"));
        assert(!fullGlobMatch("*", "a/b"));

        auto dir = scratchDir();
        scope (exit)
            cleanupScratch(dir);
        try
        {
            safeResolve("../escape.txt", dir, FilesMode.sandbox);
            assert(false, "expected PathError");
        }
        catch (PathError e)
            assert(e.msg.canFind("outside base directory"));

        assert(expandTilde("plain.txt") == "plain.txt");
        assert(expandTilde("~") == environment.get(homeEnv));
        try
        {
            expandTilde("~somebody/x");
            assert(false, "expected PathError");
        }
        catch (PathError e)
            assert(e.msg.canFind("~user"));
    }

    @("clipLine counts omitted characters")
    unittest
    {
        string longLine;
        foreach (i; 0 .. 2100)
            longLine ~= 'a';
        auto clipped = clipLine(longLine);
        assert(clipped.length < longLine.length);
        assert(clipped.canFind("[+100 chars]"));
        assert(clipLine("short") == "short");
    }

    @("mcp tools need a connected client")
    unittest
    {
        import std.json : parseJSON;

        auto ctx = ToolContext.init;
        const reply = dispatch("mcp__s__t", parseJSON("{}"), ctx);
        assert(reply == "error: MCP tool 'mcp__s__t' called but no MCP manager is active");
    }

    @("view_image stashes an image and refuses everything else")
    unittest
    {
        auto dir = scratchDir();
        scope (exit) cleanupScratch(dir);
        auto ctx = ToolContext(dir);
        ctx.images = new ImageStash;

        // Header bytes with a NUL in them, which is what read_file trips on.
        write(buildPath(dir, "shot.png"), "\x89PNG\x00\x01\x02");
        const hit = dispatch("view_image",
            parseJSON(`{"image_path":"shot.png","question":"what colour?"}`), ctx);
        assert(hit.startsWith("Image loaded: shot.png"), hit);
        assert(ctx.images.items.length == 1);
        assert(ctx.images.items[0].dataUrl.startsWith("data:image/png;base64,"));
        assert(ctx.images.items[0].question == "what colour?");

        // The same file on the read route points at this tool instead.
        assert(dispatch("read_file", parseJSON(`{"file_path":"shot.png"}`), ctx)
                == "error: shot.png is an image file. Use view_image to analyze it.");

        assert(dispatch("view_image", parseJSON(`{"image_path":"missing.png"}`), ctx)
                == "error: file not found: missing.png");
        mkdirRecurse(buildPath(dir, "sub.png"));
        assert(dispatch("view_image", parseJSON(`{"image_path":"sub.png"}`), ctx)
                == "error: sub.png is a directory, not an image file");
        write(buildPath(dir, "notes.txt"), "plain text");
        const wrongExt = dispatch("view_image",
            parseJSON(`{"image_path":"notes.txt"}`), ctx);
        assert(wrongExt.startsWith("error: unsupported image format (.txt)"), wrongExt);
        write(buildPath(dir, "empty.gif"), "");
        assert(dispatch("view_image", parseJSON(`{"image_path":"empty.gif"}`), ctx)
                == "error: image file is empty");
        const noPath = dispatch("view_image", jobj(), ctx);
        assert(noPath.startsWith("error:") && noPath.canFind("image_path"), noPath);
        // A context that never created the stash answers like think/todo.
        assert(dispatch("view_image", parseJSON(`{"image_path":"shot.png"}`),
                ToolContext(dir)) == "error: view_image tool is not available");
    }

    @("the condensable turns match this module's synthetic prefixes")
    unittest
    {
        import mbaete.context : droppableUserPrefixes;
        import mbaete.goal : goalBudgetLimitPrefix, goalContinuationPrefix,
            goalFinalAttemptPrefix, goalRecapPrefix, goalStartPrefix;

        // context.d cannot import this module (config sits between them),
        // so the two spellings of every synthetic turn are tied here.
        assert(droppableUserPrefixes.canFind(imageSyntheticPrefix));
        foreach (prefix; [goalRecapPrefix, goalContinuationPrefix,
                goalBudgetLimitPrefix, goalStartPrefix, goalFinalAttemptPrefix])
            assert(droppableUserPrefixes.canFind(prefix));
    }

    @("a budget-limited goal refuses mutating calls through dispatch")
    unittest
    {
        import mbaete.goal : GoalState, GoalStatus, budgetLimitedReject;

        auto dir = scratchDir();
        scope(exit) rmdirRecurse(dir);
        write(buildPath(dir, "notes.txt"), "plain text");

        auto ctx = ToolContext(dir);
        ctx.goal = new GoalState;
        ctx.goal.create("spend it");
        ctx.goal.current.tokenBudget = 10;
        ctx.goal.turnStarted();
        assert(ctx.goal.account(10, 0));
        assert(ctx.goal.budgetExhausted);

        assert(dispatch("write_file",
            parseJSON(`{"file_path":"out.txt","content":"x"}`), ctx)
            == budgetLimitedReject);
        assert(dispatch("edit_file",
            parseJSON(`{"file_path":"notes.txt","old_string":"a","new_string":"b"}`), ctx)
            == budgetLimitedReject);
        const readable = dispatch("read_file",
            parseJSON(`{"file_path":"notes.txt"}`), ctx);
        assert(readable.canFind("plain text"));
        // The budget gate lets a read-only wrap-up tool through.
        const listed = dispatch("todo", parseJSON(`{"action":"list"}`), ctx);
        assert(!listed.startsWith("error: goal token budget"));

        const done = parseJSON(dispatch("complete_goal", jobj(), ctx));
        assert(done["goal"]["status"].str == GoalStatus.complete);
        assert(done["completion_budget_report"].str.canFind("tokens in"));
        // A context with no goal state says so instead of dispatching.
        assert(dispatch("complete_goal", jobj(), ToolContext(dir))
            == "error: goal tools are not available in this session");

        JSONValue schemas = toolSchemas();
        const before = schemas.array.length;
        setGoalTool(schemas, true);
        assert(schemas.array.length == before + 1);
        setGoalTool(schemas, true);
        assert(schemas.array.length == before + 1);
        setGoalTool(schemas, false);
        assert(schemas.array.length == before);
        foreach (const tool; schemas.array)
            assert(argOf(tool, "function").object["name"].str != completeGoalTool);
    }
}
