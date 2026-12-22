/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.outline;

import std.algorithm : any, canFind, endsWith, min, sort;
import std.array : join, replicate;
import std.file : FileException, SpanMode, dirEntries, exists, isDir, read;
import std.format : format;
import std.json : JSONType, JSONValue;
import std.path : baseName, extension, isAbsolute, relativePath;
import std.regex : ctRegex, matchFirst;
import std.string : startsWith, strip, stripLeft, stripRight, toLower;
import std.utf : toUTF8, validate;
import mbaete.edit : splitTextLines;
import mbaete.session : cutValid;
import mbaete.tools : ToolContext, PathError, argOf, binaryCheckBytes,
    coerceIntArg, realPathOf, safeResolve;

/++
The outline tool: declarations with line numbers and no bodies, so a
model can survey a file or a directory before reading it. Every file
takes the language-agnostic pass, which recognises the common
declaration keywords, C-style function headers and top-level bindings —
the pass the reference applies to every language it does not parse
natively. Batch sections share read_multiple_files' envelope and byte
budget.
+/

/// One call may outline at most this many files.
enum maxOutlineFiles = 20;
/// Narrowest nesting the depth argument allows.
enum minOutlineDepth = 1;
/// Widest nesting the depth argument allows.
enum maxOutlineDepth = 3;
/// Nesting a plain file outline uses when depth is omitted.
enum defaultFileDepth = 2;
/// Nesting a directory survey uses when depth is omitted.
enum defaultDirectoryDepth = 1;
/// Rendered declaration lines longer than this are cut with an ellipsis.
enum maxDisplayLine = 120;
/// Characters kept before that ellipsis.
enum maxDisplayPrefix = 117;

/// Comment openers the heuristic pass skips.
private static immutable commentOpeners = ["#", "//", "/*", "*", "<!--"];

/// File suffixes a directory survey picks up.
private static immutable directorySuffixes = [
    ".py", ".js", ".ts", ".tsx", ".jsx", ".go", ".rs", ".c", ".h", ".cpp",
    ".java", ".rb", ".zig", ".swift", ".kt", ".md", ".toml", ".sh", ".yaml",
    ".yml",
];
/// Extensionless files a directory survey picks up.
private static immutable directoryNames = [
    "Makefile", "Dockerfile", "README", "pyproject.toml", "Cargo.toml",
    "package.json",
];
/// Generated files a directory survey never outlines.
private static immutable directoryExclude = [
    "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Cargo.lock",
    "uv.lock",
];
/// Directories a directory survey never descends into.
private static immutable directorySkipDirs = [
    "__pycache__", "node_modules", ".git", "target", "dist", "build", ".venv",
];
/// Files listed first when a directory survey orders its selection.
private static immutable directoryPriority = [
    "__init__.py", "mod.rs", "lib.rs", "readme.md", "pyproject.toml",
    "cargo.toml", "package.json",
];

/// One outline request: a path and the nesting to render it with.
private struct Spec
{
    string path;
    bool hasDepth;
    long depth;
}

/// A request after its arguments were read; `error` replaces the outline.
private struct ParsedSpec
{
    string title;
    Spec spec;
    string error;
}

/// Declaration keywords the heuristic pass recognises.
private enum structDecl = ctRegex!(`^(?:export\s+)?(?:default\s+)?`
        ~ `(?:pub(?:\s*\([^)]*\))?\s+)?`
        ~ `(?:abstract\s+)?(?:static\s+)?(?:async\s+)?`
        ~ `(?:inline\s+)?(?:comptime\s+)?`
        ~ `(?:public\s+|private\s+|protected\s+|internal\s+|fileprivate\s+)?`
        ~ `(?:static\s+)?(?:override\s+)?`
        ~ `(?:def|class|function|fn|func|type|typedef|struct|impl|interface|`
        ~ `module|package|namespace|protocol|`
        ~ `enum|trait|union|test|mod)\b`);

/// Top-level const/var/let bindings.
private enum valueDecl = ctRegex!(`^(?:export\s+)?(?:pub\s+)?(?:const|var|let)\b`);

/// C-style function headers, used when no declaration keyword matched.
private enum cFuncDecl = ctRegex!(`^(?:static\s+)?(?:inline\s+)?(?:extern\s+)?`
        ~ `(?:(?:unsigned|signed|long|short|const|volatile|struct|enum)\s+)*`
        ~ `(?:void|int|char|float|double|bool|size_t|ssize_t|u?int\d+_t`
        ~ `|[A-Z_]\w*(?:\s*\*)*)\s+`
        ~ `\*?(\w+)\s*\(`);

/++
Handle one outline call: a single path, a directory survey, or a batch
of either. Argument-shape errors come back as `error: ...` strings like
every other tool.
+/
string outlineTool(const(JSONValue) args, const(ToolContext) ctx)
{
    long depth;
    bool explicitDepth;
    auto dvp = argOf(args, "depth");
    if (dvp !is null && (*dvp).type != JSONType.null_)
    {
        if (auto err = coerceIntArg(args, "depth", "depth", depth))
            return err;
        explicitDepth = true;
        if (depth < minOutlineDepth)
            depth = minOutlineDepth;
        else if (depth > maxOutlineDepth)
            depth = maxOutlineDepth;
    }

    auto fpv = argOf(args, "file_path");
    auto flv = argOf(args, "files");
    const hasPath = fpv !is null && truthy(*fpv);
    const hasFiles = flv !is null && truthy(*flv);

    if (hasFiles && hasPath)
        return "error: outline received both 'file_path' and 'files'. These are mutually "
            ~ "exclusive: pass 'file_path' (a single path string) to outline one file, OR "
            ~ "pass 'files' (an array of {file_path, depth?} objects) to outline several "
            ~ "in one call. Drop whichever one does not apply and retry.";

    if (hasFiles)
    {
        if ((*flv).type == JSONType.string)
        {
            ParsedSpec only;
            only.title = (*flv).str;
            only.spec.path = (*flv).str;
            only.spec.hasDepth = explicitDepth;
            only.spec.depth = depth;
            return outlineBatch([only], ctx);
        }
        if ((*flv).type != JSONType.array)
            return "error: outline 'files' must be an array of objects like "
                ~ `[{"file_path": "...", "depth": 2}, ...]. To outline a single file, `
                ~ "use 'file_path' instead of 'files'.";
        ParsedSpec[] specs;
        foreach (i, entry; (*flv).array)
            specs ~= parseSpec(entry, i, explicitDepth, depth);
        return outlineBatch(specs, ctx);
    }

    if (!hasPath)
        return "error: outline requires either 'file_path' (a single path) or 'files' "
            ~ "(an array of {file_path, depth?} objects). Retry with one of these arguments.";
    if ((*fpv).type != JSONType.string)
        return "error: outline 'file_path' must be a string path";
    return outlinePath((*fpv).str, ctx, explicitDepth, depth);
}

/++
One path: a file becomes a declaration listing, a directory a shallow
survey of its own source files.
+/
private string outlinePath(const(string) filePath, const(ToolContext) ctx,
    bool hasDepth, long depth)
{
    string resolved;
    try
        resolved = safeResolve(filePath, ctx.baseDir, ctx.mode,
            ctx.extraReadRoots, ctx.extraWriteRoots);
    catch (PathError e)
        return "error: " ~ e.msg;

    if (!exists(resolved))
        return format("error: file not found: %s", filePath);

    if (isDir(resolved))
        return outlineDirectory(resolved, filePath, ctx, hasDepth, depth);

    ubyte[] raw;
    try
        raw = readRaw(resolved);
    catch (Exception e)
        return format("error: %s", e.msg);

    if (raw[0 .. raw.length < binaryCheckBytes ? raw.length : binaryCheckBytes]
        .any!(b => b == 0))
        return "error: binary file";

    const text = decodeBytes(raw);
    if (!strip(text).length)
        return "empty file";

    return heuristicOutline(text, hasDepth ? depth : defaultFileDepth);
}

/++
Survey a directory: its subdirectories, then an outline of up to
maxOutlineFiles source files ordered so the entry points come first.
+/
private string outlineDirectory(const(string) resolved, const(string) requested,
    const(ToolContext) ctx, bool hasDepth, long depth)
{
    const dirDepth = hasDepth ? depth : defaultDirectoryDepth;

    string[] subdirs, sources;
    try
    {
        foreach (child; dirEntries(resolved, SpanMode.shallow))
        {
            const name = baseName(child.name);
            if (child.isDir)
            {
                if (!name.startsWith(".") && !directorySkipDirs.canFind(name))
                    subdirs ~= name;
            }
            else if (child.isFile && isOutlineSource(name))
                sources ~= name;
        }
    }
    catch (FileException e)
        return format("error: %s", e.msg);

    subdirs.sort;
    sources.sort!((a, b) => outlineNameBefore(a, b));

    string dirLabel;
    try
    {
        const base = realPathOf(ctx.baseDir);
        const rel = relativePath(resolved, base);
        if (rel == ".")
            dirLabel = ".";
        else if (rel.startsWith("..") || isAbsolute(rel))
            dirLabel = labelFallback(requested);
        else
            dirLabel = rel;
    }
    catch (Exception)
        dirLabel = labelFallback(requested);

    const prefix = dirLabel == "." ? "" : dirLabel ~ "/";
    const dirDisplay = prefix.length ? prefix : ".";
    string[] subdirShown;
    foreach (name; subdirs)
        subdirShown ~= name ~ "/";
    const subdirLine = "subdirectories: " ~ join(subdirShown, " ");

    if (!sources.length)
    {
        if (subdirs.length)
            return join([
                format("directory: %s", dirDisplay),
                format("source_files: 0 selected, %s subdirectories", subdirs.length),
                subdirLine,
            ], "\n");
        return format("directory: %s\nempty directory", dirDisplay);
    }

    ParsedSpec[] selected;
    foreach (name; sources[0 .. min(sources.length, cast(size_t) maxOutlineFiles)])
    {
        ParsedSpec s;
        s.title = prefix ~ name;
        s.spec.path = prefix ~ name;
        s.spec.hasDepth = true;
        s.spec.depth = dirDepth;
        selected ~= s;
    }

    string[] header = [
        format("directory: %s", dirDisplay),
        format("source_files: %s selected%s%s",
            selected.length,
            sources.length > selected.length
                ? format(", %s omitted (over %s-file cap)",
                    sources.length - selected.length, maxOutlineFiles) : "",
            subdirs.length ? format(", %s subdirectories", subdirs.length) : ""),
    ];
    if (subdirs.length)
        header ~= subdirLine;
    if (sources.length > selected.length)
    {
        string[] omitted;
        foreach (name; sources[selected.length .. $])
            omitted ~= name;
        header ~= "omitted_over_cap: " ~ join(omitted, " ");
    }

    return join(header, "\n") ~ "\n\n" ~ outlineBatch(selected, ctx);
}

/++
Batch outline: one `=== FILE: ===` section per entry with its errors
inline, tallies in the header, and a size budget that drops whole
trailing sections. The batch never fails as a whole.
+/
private string outlineBatch(const(ParsedSpec[]) specs, const(ToolContext) ctx)
{
    if (!specs.length)
        return "error: files list is empty";
    if (specs.length > maxOutlineFiles)
        return format("error: too many files requested (%s), maximum is %s",
            specs.length, maxOutlineFiles);

    string[] sections;
    long succeeded, failed;
    size_t skipped, totalBytes;
    foreach (i, parsed; specs)
    {
        const body = parsed.error.length ? parsed.error
            : outlinePath(parsed.spec.path, ctx, parsed.spec.hasDepth, parsed.spec.depth);
        const ok = !body.startsWith("error:");
        const section = format("=== FILE: %s ===\nstatus: %s\n%s",
            parsed.title, ok ? "ok" : "error", body);
        const sectionBytes = section.length + 2;
        if (totalBytes + sectionBytes > ctx.maxOutputBytes && sections.length)
        {
            skipped = specs.length - i;
            break;
        }
        sections ~= section;
        totalBytes += sectionBytes;
        if (ok)
            ++succeeded;
        else
            ++failed;
    }

    auto output = format(
        "files_succeeded: %s\nfiles_with_errors: %s\nbatch_truncated: %s",
        succeeded, failed, skipped ? "true" : "false");
    if (sections.length)
        output ~= "\n\n" ~ join(sections, "\n\n");
    if (skipped)
        output ~= format("\n\n[batch_truncated: %s file(s) skipped due to size limit]",
            skipped);
    return output;
}

/// One `files` entry: a path string or an object with file_path and depth.
private ParsedSpec parseSpec(const(JSONValue) entry, size_t index,
    const bool hasDefaultDepth, const long defaultDepth)
{
    ParsedSpec parsed;
    parsed.spec.hasDepth = hasDefaultDepth;
    parsed.spec.depth = defaultDepth;
    parsed.title = format("file %s", index + 1);

    if (entry.type == JSONType.string)
    {
        parsed.title = entry.str;
        parsed.spec.path = entry.str;
        return parsed;
    }
    if (entry.type != JSONType.object)
    {
        parsed.error = format("error: expected object or string, got %s",
            typeName(entry.type));
        return parsed;
    }

    auto fpv = argOf(entry, "file_path");
    if (fpv is null || (*fpv).type != JSONType.string || !(*fpv).str.length)
    {
        parsed.error = "error: missing file_path";
        return parsed;
    }
    parsed.title = (*fpv).str;
    parsed.spec.path = (*fpv).str;

    auto dvp = argOf(entry, "depth");
    if (dvp !is null && (*dvp).type != JSONType.null_)
    {
        long depth;
        if (auto err = coerceIntArg(entry, "depth", "depth", depth))
        {
            parsed.error = err;
            return parsed;
        }
        if (depth < minOutlineDepth)
            depth = minOutlineDepth;
        else if (depth > maxOutlineDepth)
            depth = maxOutlineDepth;
        parsed.spec.hasDepth = true;
        parsed.spec.depth = depth;
    }
    return parsed;
}

/++
The declaration listing: every line that opens a declaration at a
nesting shallower than depth, numbered as read_file numbers them.
+/
private string heuristicOutline(const(string) source, const long depth)
{
    string[] rendered;
    long lineno;
    foreach (rawLine; splitTextLines(source))
    {
        ++lineno;
        const stripped = stripLeft(rawLine);
        if (!stripped.length)
            continue;
        bool comment;
        foreach (opener; commentOpeners)
            if (stripped.startsWith(opener))
            {
                comment = true;
                break;
            }
        if (comment)
            continue;

        const long indentChars = cast(long)(rawLine.length - stripped.length);
        const long level = indentChars / 4 ? indentChars / 4
            : (indentChars ? indentChars / 2 : 0);
        if (level >= depth)
            continue;

        const structural = !matchFirst(stripped, structDecl).empty;
        const cFunc = !structural && !matchFirst(stripped, cFuncDecl).empty;
        const value = !structural && !cFunc && !matchFirst(stripped, valueDecl).empty;
        if (value && level > 0)
            continue;
        if (!structural && !cFunc && !value)
            continue;

        string display = stripRight(stripped);
        if (display.length > maxDisplayLine)
            display = cutValid(display, maxDisplayPrefix) ~ "...";
        rendered ~= format("%-5s%s%s", lineno,
            replicate("    ", cast(size_t) level), display);
    }
    return rendered.length ? join(rendered, "\n") : "no declarations found";
}

/// Whether a directory survey outlines this file name.
private bool isOutlineSource(const(string) name)
{
    if (name.startsWith("."))
        return false;
    if (directoryExclude.canFind(name))
        return false;
    if (name.endsWith(".min.js") || name.endsWith(".bundle.js"))
        return false;
    if (directoryNames.canFind(name))
        return true;
    return directorySuffixes.canFind(extension(name).toLower);
}

/// Survey order: entry points first, then case-insensitive name order.
private bool outlineNameBefore(const(string) a, const(string) b)
{
    const ra = priorityRank(a);
    const rb = priorityRank(b);
    if (ra != rb)
        return ra < rb;
    return a.toLower < b.toLower;
}

/// Rank 0 for the files a reader looks for first, 1 for the rest.
private int priorityRank(const(string) name)
{
    const low = name.toLower;
    return directoryPriority.canFind(low) || low.startsWith("main.")
        || low.startsWith("index.") ? 0 : 1;
}

/// Label for a directory outside the base directory: the path asked for.
private string labelFallback(const(string) requested)
{
    const cut = stripRight(requested, "/");
    return cut.length ? cut : ".";
}

/++
Read a file as bytes. The cast is the point of the function, so it
carries the trusted boundary the safer preview asks for.
+/
private ubyte[] readRaw(const(string) path) @trusted
{
    return cast(ubyte[]) read(path);
}

/++
Bytes to text: valid UTF-8 passes through, anything else is read as
latin-1, so a page in a legacy single-byte encoding still outlines.
+/
private string decodeBytes(ubyte[] raw) @trusted
{
    try
    {
        validate(cast(const(char)[]) raw);
        return cast(string) raw;
    }
    catch (Exception)
    {
        auto wide = new wchar[](raw.length);
        foreach (i, b; raw)
            wide[i] = b;
        return toUTF8(wide);
    }
}

/// Python's truthiness, so an empty files list is not "both arguments".
private bool truthy(const(JSONValue) v)
{
    final switch (v.type)
    {
    case JSONType.null_:
    case JSONType.false_:
        return false;
    case JSONType.true_:
        return true;
    case JSONType.string:
        return v.str.length > 0;
    case JSONType.array:
        return v.array.length > 0;
    case JSONType.object:
        return v.object.length > 0;
    case JSONType.integer:
        return v.integer != 0;
    case JSONType.uinteger:
        return v.uinteger != 0;
    case JSONType.float_:
        return v.floating != 0;
    }
}

/// The Python type name an entry error reports for a malformed spec.
private string typeName(const(JSONType) type)
{
    final switch (type)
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
    }
}

version (unittest)
{
    import std.algorithm : canFind;
    import std.string : indexOf;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.uuid : randomUUID;

    /// Fresh scratch dir per test: tests share tempDir() and unittests run
    /// in reverse declaration order, so fixed paths collide across tests.
    private string scratchDir()
    {
        auto dir = buildPath(tempDir(), "mbaete-" ~ randomUUID().toString);
        mkdirRecurse(dir);
        return dir;
    }

    @("outline lists declarations with line numbers and honours depth")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        write(buildPath(tmp, "sample.d"),
            "module x;\n\nvoid top() {}\n    void nested() {}\nstruct S\n{\n}\n"
            ~ "// void commented() {}\n");
        auto ctx = ToolContext(tmp);

        const flat = outlineTool(parseJSON(`{"file_path":"sample.d"}`), ctx);
        assert(flat.canFind("1    module x;"), flat);
        assert(flat.canFind("3    void top() {}"), flat);
        assert(flat.canFind("4        void nested() {}"), flat);
        assert(flat.canFind("5    struct S"), flat);
        assert(!flat.canFind("commented"), flat);

        const shallow = outlineTool(parseJSON(`{"file_path":"sample.d","depth":1}`), ctx);
        assert(!shallow.canFind("nested"), shallow);
        assert(shallow.canFind("struct S"), shallow);

        // depth clamps to the advertised range instead of refusing
        const deep = outlineTool(parseJSON(`{"file_path":"sample.d","depth":9}`), ctx);
        assert(deep.canFind("nested"), deep);

        assert(outlineTool(parseJSON(`{"file_path":"sample.d","depth":"wide"}`), ctx)
                == "error: depth must be an integer");
    }

    @("outline surveys a directory with entry points first")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        mkdirRecurse(buildPath(tmp, "src", "lib"));
        mkdirRecurse(buildPath(tmp, "src", "node_modules"));
        write(buildPath(tmp, "src", "zeta.rs"), "fn z() {}\n");
        write(buildPath(tmp, "src", "main.rs"), "fn main() {}\n");
        write(buildPath(tmp, "src", "package-lock.json"), "{}\n");
        write(buildPath(tmp, "src", ".hidden.rs"), "fn h() {}\n");
        write(buildPath(tmp, "src", "node_modules", "junk.js"), "function j() {}\n");
        auto ctx = ToolContext(tmp);

        const surveyed = outlineTool(parseJSON(`{"file_path":"src"}`), ctx);
        assert(surveyed.startsWith(
                "directory: src/\nsource_files: 2 selected, 1 subdirectories\n"
                ~ "subdirectories: lib/"), surveyed);
        assert(surveyed.canFind("=== FILE: src/main.rs ==="), surveyed);
        assert(surveyed.canFind("=== FILE: src/zeta.rs ==="), surveyed);
        // entry point first, lockfile and dotfile and node_modules never listed
        assert(surveyed.indexOf("fn main") < surveyed.indexOf("fn z"), surveyed);
        assert(!surveyed.canFind("package-lock"), surveyed);
        assert(!surveyed.canFind("hidden"), surveyed);
        assert(!surveyed.canFind("junk"), surveyed);

        const empty = outlineTool(parseJSON(`{"file_path":"."}`), ctx);
        assert(empty.startsWith("directory: .\n"), empty);
    }

    @("outline batches files with inline errors")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        write(buildPath(tmp, "a.d"), "void a() {}\n");
        auto ctx = ToolContext(tmp);

        assert(outlineTool(parseJSON(`{"file_path":"a.d","files":["a.d"]}`), ctx)
                .startsWith("error: outline received both"));

        const batch = outlineTool(
            parseJSON(`{"files":[{"depth":1},{"file_path":"a.d"}]}`), ctx);
        assert(batch.startsWith(
                "files_succeeded: 1\nfiles_with_errors: 1\nbatch_truncated: false"), batch);
        assert(batch.canFind("=== FILE: file 1 ==="), batch);
        assert(batch.canFind("status: error"), batch);
        assert(batch.canFind("error: missing file_path"), batch);
        assert(batch.canFind("status: ok"), batch);

        assert(outlineTool(parseJSON(`{"files":5}`), ctx)
                .canFind("must be an array of objects"));
        assert(outlineTool(parseJSON(`{}`), ctx)
                .startsWith("error: outline requires either"));

        string[] many;
        foreach (i; 0 .. maxOutlineFiles + 1)
            many ~= `{"file_path":"a.d"}`;
        assert(outlineTool(parseJSON(`{"files":[` ~ join(many, ",") ~ `]}`), ctx)
                .canFind("too many files requested"));
    }

    @("outline refuses binaries and reports empty or missing files")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        write(buildPath(tmp, "bin.dat"), "abc\0def");
        write(buildPath(tmp, "blank.txt"), "   \n");
        auto ctx = ToolContext(tmp);

        assert(outlineTool(parseJSON(`{"file_path":"bin.dat"}`), ctx)
                == "error: binary file");
        assert(outlineTool(parseJSON(`{"file_path":"blank.txt"}`), ctx)
                == "empty file");
        assert(outlineTool(parseJSON(`{"file_path":"missing.txt"}`), ctx)
                == "error: file not found: missing.txt");
    }
}
