/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.skills;

import std.algorithm : canFind, sort, startsWith;
import std.array : join, replace, split;
import std.ascii : isAlphaNum;
import std.file : dirEntries, exists, getcwd, isDir, isFile, readText, SpanMode;
import std.format : format;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath;
import std.process : environment;
import std.string : indexOf, lastIndexOf, strip;
import std.uuid : randomUUID;

import mir.algebraic : optionalMatch;
import openai : ChatMessage, ChatMessageContent, ChatMessageFunctionCall,
    ChatMessageToolCall, toolChatMessage;
import mbaete.config : globalConfigDir, homeEnv, runtimeDirName;

/++
Skill discovery and activation for SKILL.md instruction packages: a
compact catalog rides in the system prompt, `use_skill` loads one body
on demand, and a `$name` mention in the newest user message activates
its skill before the model's turn. The installer that fills these
directories is `mbaete.skills_cli`; metaskills are deferred, so a skill
here is always a static document.
+/

/// Body, description and name caps: a skill stays a catalog line plus a
/// bounded body, never an unbounded prompt.
enum size_t maxSkillBodyChars = 20_000;
/// Catalog line cap for a skill description.
enum size_t maxSkillDescriptionChars = 1024;
/// Name cap for a skill directory.
enum size_t maxSkillNameChars = 64;
/// Supporting files listed when a skill activates.
enum size_t maxSkillFiles = 50;
/// Levels scanned under an extra or global directory before giving up.
enum uint maxSkillScanDepth = 3;

/// File name a skill directory must carry.
enum skillFileName = "SKILL.md";
/// Directory name holding the discovered skills.
enum skillsDirName = "skills";
/// Directory name of the extra skill source.
enum agentsDirName = ".agents";
/// The staging area under the config dir; never discovered.
enum libraryDirName = "library";
/// Tool name of the skill activation tool.
enum useSkillToolName = "use_skill";
/// Marker that opens a `$name` skill mention.
enum skillMentionMarker = '$';

/// One discovered skill: what the catalog shows and where the body lives.
struct SkillInfo
{
    string name;        /// frontmatter name, validated against its directory
    string description; /// catalog line, comments stripped and capped
    string path;        /// skill directory, absolute and normalized
    bool isLocal;       /// under the base directory: no read root needed
}

/// Parsed SKILL.md frontmatter; `error` is empty when it is usable.
struct Frontmatter
{
    /// Frontmatter `name` value.
    string name;
    /// Frontmatter `description` value.
    string description;
    /// Skill body after the frontmatter block.
    string body;
    /// Parse failure message; empty when usable.
    string error;
}

/// Remove HTML/markdown comments (<!-- ... -->) from text.
string stripMarkdownComments(const(string) text)
{
    const(char)[] rest = text;
    string kept;
    while (true)
    {
        const open = indexOf(rest, "<!--");
        if (open < 0)
        {
            kept ~= rest;
            return kept;
        }
        const close = indexOf(rest[open + 4 .. $], "-->");
        if (close < 0)
        {
            kept ~= rest;
            return kept;
        }
        kept ~= rest[0 .. open];
        rest = rest[open + 4 + close + 3 .. $];
    }
}

/++
Parse the YAML frontmatter of a SKILL.md: plain, quoted and block
scalars for `name` and `description`, then the instruction body.
Unknown keys are skipped with their continuation lines. Returns the
error text the reference reports when the frontmatter is unusable.
+/
Frontmatter parseFrontmatter(string text)
{
    Frontmatter result;
    auto lines = text.split("\n");
    if (!lines.length || lines[0].strip != "---")
    {
        result.error = "missing opening '---' delimiter";
        return result;
    }
    ptrdiff_t endIdx = -1;
    foreach (i; 1 .. lines.length)
        if (lines[i].strip == "---")
        {
            endIdx = i;
            break;
        }
    if (endIdx < 0)
    {
        result.error = "missing closing '---' delimiter";
        return result;
    }
    const fmLines = lines[1 .. endIdx];
    result.body = join(lines[endIdx + 1 .. $], "\n").strip;

    string[string] fields;
    size_t i = 0;
    while (i < fmLines.length)
    {
        const line = fmLines[i];
        if (!line.strip.length)
        {
            i++;
            continue;
        }
        if (line[0] == ' ' || line[0] == '\t')
        {
            i++; // an indented line outside a key context
            continue;
        }
        const colon = line.indexOf(':');
        if (colon < 0)
        {
            i++;
            continue;
        }
        const key = line[0 .. colon].strip;
        auto rawValue = line[colon + 1 .. $].strip;
        if (key != "name" && key != "description")
        {
            i++; // unknown key: skip it and its continuation lines
            while (i < fmLines.length && fmLines[i].length
                    && (fmLines[i][0] == ' ' || fmLines[i][0] == '\t'))
                i++;
            continue;
        }
        if (rawValue == "|" || rawValue == "|-" || rawValue == ">" || rawValue == ">-")
        {
            string[] block;
            i++;
            while (i < fmLines.length && fmLines[i].length
                    && (fmLines[i][0] == ' ' || fmLines[i][0] == '\t'))
            {
                block ~= fmLines[i].strip;
                i++;
            }
            fields[key] = rawValue[0] == '|' ? join(block, "\n") : join(block, " ");
            continue;
        }
        if (rawValue.length && (rawValue[0] == '"' || rawValue[0] == '\''))
        {
            const quote = rawValue[0];
            const inner = rawValue[1 .. $];
            size_t closeIdx = size_t.max;
            for (size_t p = 0; p < inner.length;)
            {
                if (inner[p] == '\\' && p + 1 < inner.length)
                {
                    p += 2;
                    continue;
                }
                if (inner[p] == quote)
                {
                    closeIdx = p;
                    break;
                }
                p++;
            }
            if (closeIdx == size_t.max)
            {
                result.error = format("missing closing %s for %s", quote, key);
                return result;
            }
            if (closeIdx + 1 != inner.length)
            {
                result.error = format("trailing content after closing %s for %s", quote, key);
                return result;
            }
            auto value = inner[0 .. closeIdx];
            if (quote == '"')
                value = value.replace(`\"`, `"`);
            else
                value = value.replace(`\'`, `'`);
            fields[key] = value;
            i++;
            continue;
        }
        auto value = rawValue; // plain scalar, continuations folded with a space
        i++;
        while (i < fmLines.length && fmLines[i].length
                && (fmLines[i][0] == ' ' || fmLines[i][0] == '\t'))
        {
            value ~= " " ~ fmLines[i].strip;
            i++;
        }
        fields[key] = value;
    }

    if ("name" !in fields)
    {
        result.error = "missing 'name' field";
        return result;
    }
    if ("description" !in fields)
    {
        result.error = "missing 'description' field";
        return result;
    }
    if (!fields["name"].length)
    {
        result.error = "name is empty";
        return result;
    }
    if (!fields["description"].length)
    {
        result.error = "description is empty";
        return result;
    }
    result.name = fields["name"];
    result.description = fields["description"];
    return result;
}

/// The name shape a skill directory may carry: lowercase alphanumerics
/// with hyphens, first and last character alphanumeric.
private bool nameShape(const(string) name)
{
    if (!name.length)
        return false;
    foreach (i, c; name)
    {
        const alnum = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
        if (c == '-')
        {
            if (i == 0 || i + 1 == name.length)
                return false;
            continue;
        }
        if (!alnum)
            return false;
    }
    return true;
}

/// Reference validation: a usable name that matches its directory.
/// Returns null when valid, else the message a skipped skill reports.
string validateSkillName(const(string) name, const(string) dirName)
{
    if (!name.length)
        return "name is empty";
    if (name.length > maxSkillNameChars)
        return format("name exceeds %s characters", maxSkillNameChars);
    if (!nameShape(name))
        return format(
            "name '%s' must be lowercase alphanumeric with hyphens, "
            ~ "no leading/trailing/consecutive hyphens", name);
    if (name.canFind("--"))
        return format("name '%s' contains consecutive hyphens", name);
    if (name != dirName)
        return format("name '%s' does not match directory name '%s'", name, dirName);
    return null;
}

/// True for an existing regular file; a directory or a missing path is not.
private bool isRegularFile(const(string) path)
{
    try
        return exists(path) && isFile(path);
    catch (Exception)
        return false;
}

/// True for an existing directory.
private bool isDirPath(const(string) path)
{
    try
        return exists(path) && isDir(path);
    catch (Exception)
        return false;
}

/++
Absolute and normalized, without following symlinks: a project skill
cannot name a directory outside the sandbox as its own, so a repo
shipped symlink never widens the read roots.
+/
private string resolvePath(const(string) path)
{
    if (!path.length)
        return getcwd();
    return buildNormalizedPath(absolutePath(path));
}

/// Containment at a component boundary: "/baseball" is not in "/base".
private bool isUnder(const(string) path, const(string) root)
{
    if (path == root)
        return true;
    if (root == "/")
        return path.startsWith("/");
    return path.startsWith(root ~ "/");
}

/++
Load one skill directory into the catalog: parse, validate, record.
The first directory to offer a name keeps it; anything unusable is
skipped without a message, the reference's quiet default.
+/
private void tryLoadSkill(const(string) entry, const(string) baseResolved,
    ref SkillInfo[string] catalog)
{
    const skillMd = buildPath(entry, skillFileName);
    if (!isRegularFile(skillMd))
        return;
    string content;
    try
        content = readText(skillMd);
    catch (Exception)
        return;
    auto parsed = parseFrontmatter(content);
    if (parsed.error.length)
        return;
    const name = parsed.name;
    if (validateSkillName(name, baseName(entry)).length)
        return;
    const description = stripMarkdownComments(parsed.description).strip;
    if (!description.length || description.length > maxSkillDescriptionChars)
        return;
    if (name in catalog)
        return;
    const resolved = resolvePath(entry);
    catalog[name] = SkillInfo(name, description, resolved,
        isUnder(resolved, baseResolved));
}

/// Immediate subdirectories only: a project skills dir holds skills flat.
private void scanImmediate(const(string) directory, const(string) baseResolved,
    ref SkillInfo[string] catalog)
{
    string[] dirs;
    try
        foreach (entry; dirEntries(directory, SpanMode.shallow))
            if (entry.isDir)
                dirs ~= entry.name;
    catch (Exception)
        return;
    dirs.sort();
    foreach (dir; dirs)
        tryLoadSkill(dir, baseResolved, catalog);
}

/++
Scan a directory tree for skills, `maxSkillScanDepth` levels deep: a
subdirectory holding SKILL.md is a skill, otherwise it is scanned for
nested ones, which is how a plugin tree carries its own skills.
+/
private void scanSkillsDir(const(string) directory, const(string) baseResolved,
    ref SkillInfo[string] catalog, uint depth = 0)
{
    if (depth >= maxSkillScanDepth)
        return;
    string[] dirs;
    try
        foreach (entry; dirEntries(directory, SpanMode.shallow))
            if (entry.isDir && !baseName(entry.name).startsWith("."))
                dirs ~= entry.name;
    catch (Exception)
        return;
    dirs.sort();
    foreach (dir; dirs)
    {
        if (exists(buildPath(dir, skillFileName)))
            tryLoadSkill(dir, baseResolved, catalog);
        else
            scanSkillsDir(dir, baseResolved, catalog, depth + 1);
    }
}

/// Active project skill directory: `<base>/.mbaete/skills/`.
string projectSkillsDir(const(string) base)
{
    return buildPath(base, runtimeDirName, skillsDirName);
}

/// Active global skill directory: `<config>/skills/`.
string globalSkillsDir()
{
    return buildPath(globalConfigDir(), skillsDirName);
}

/++
Staging library for collections pulled from a URL:
`<config>/library/skills/`, two levels deep. Discovery never scans it --
it holds what was fetched until individual skills are installed into an
active directory.
+/
string skillsLibraryDir()
{
    return buildPath(globalConfigDir(), libraryDirName, skillsDirName);
}

/++
Discover skills by precedence: the project's runtime-dir skills, then
the project's `.agents/skills`, then each `--skills-dir` (first wins),
then the global config and `~/.agents/skills` directories (lowest). A
name keeps the first directory that offered it. Each extra directory is
either one skill directory or a tree of them; the globals scan nested.
+/
SkillInfo[string] discoverSkills(const(string) baseDir, const(string[]) extraDirs = [])
{
    SkillInfo[string] catalog;
    const baseResolved = resolvePath(baseDir);
    string[] scanned;

    // The repo's own skills outrank everything, flat under each root.
    foreach (dir; [buildPath(baseResolved, runtimeDirName, skillsDirName),
            buildPath(baseResolved, agentsDirName, skillsDirName)])
    {
        if (!isDirPath(dir))
            continue;
        scanImmediate(dir, baseResolved, catalog);
        scanned ~= resolvePath(dir);
    }

    // Extra directories: one skill dir directly, or a tree of them.
    foreach (extra; extraDirs)
    {
        const dir = resolvePath(extra);
        if (!isDirPath(dir) || scanned.canFind(dir))
            continue;
        scanned ~= dir;
        if (exists(buildPath(dir, skillFileName)))
            tryLoadSkill(dir, baseResolved, catalog);
        else
            scanSkillsDir(dir, baseResolved, catalog);
    }

    // Globals last, so a project or extra dir of the same name wins.
    string[] globals = [buildPath(globalConfigDir(), skillsDirName)];
    const home = environment.get(homeEnv);
    if (home.length)
        globals ~= buildPath(home, agentsDirName, skillsDirName);
    foreach (dir; globals)
    {
        const resolved = resolvePath(dir);
        if (!isDirPath(resolved) || scanned.canFind(resolved))
            continue;
        scanned ~= resolved;
        scanSkillsDir(resolved, baseResolved, catalog);
    }

    return catalog;
}

/// Catalog names in sorted order: the prompt and the use_skill enum
/// both list them this way.
string[] skillNames(const(SkillInfo[string]) catalog)
{
    auto names = catalog.keys;
    names.sort();
    return names;
}

/++
The catalog block the system prompt carries: names, descriptions, file
paths for local skills, and how to activate them. Empty when there are
no skills, so a prompt without skills gains nothing.
+/
string formatSkillCatalog(const(SkillInfo[string]) catalog)
{
    if (!catalog.length)
        return "";
    bool hasLocal, hasNonLocal;
    foreach (const skill; catalog)
    {
        if (skill.isLocal)
            hasLocal = true;
        else
            hasNonLocal = true;
    }
    string[] lines = [
        "## Skills",
        "A skill is a set of local instructions stored in a `SKILL.md` file.",
        "### Available skills",
        "",
    ];
    foreach (name; skillNames(catalog))
    {
        const skill = catalog[name];
        if (skill.isLocal)
            lines ~= format("- %s: %s (file: %s)", name, skill.description,
                buildPath(skill.path, skillFileName));
        else
            lines ~= format("- %s: %s", name, skill.description);
    }
    lines ~= "";
    lines ~= "### How to use skills";
    string[] bullets = [
        "- Call the `use_skill` tool with the skill name to activate it and "
            ~ "receive detailed instructions."
    ];
    if (hasLocal)
        bullets ~= "- For local skills (those showing a file path above), you "
            ~ "may also read the SKILL.md file directly.";
    if (hasNonLocal)
        bullets ~= "- For skills without a path shown, `use_skill` is the only "
            ~ "way to access them \u2014 do not search for their files, they are "
            ~ "outside the project directory.";
    bullets ~= "- If the user mentions a skill with `$skill-name`, it is "
        ~ "activated automatically.";
    lines ~= join(bullets, "\n");
    return join(lines, "\n");
}

/// Slice at a byte cap without splitting a codepoint.
private string cutBytes(const(string) text, size_t limit)
{
    if (text.length <= limit)
        return text;
    auto cut = limit;
    while (cut > 0 && (text[cut] & 0xC0) == 0x80)
        cut--;
    return text[0 .. cut];
}

/// Files under a skill directory: sorted, dot entries skipped, the
/// top-level SKILL.md itself left out, capped at maxSkillFiles.
private string[] listSkillFiles(const(string) skillPath)
{
    string[] files;
    void walk(const(string) dir, bool topLevel)
    {
        if (files.length >= maxSkillFiles)
            return;
        string[] subdirs, names;
        try
            foreach (entry; dirEntries(dir, SpanMode.shallow))
            {
                const name = baseName(entry.name);
                if (name.startsWith("."))
                    continue;
                if (topLevel && name == skillFileName)
                    continue;
                if (entry.isDir)
                    subdirs ~= entry.name;
                else
                    names ~= entry.name;
            }
        catch (Exception)
            return;
        names.sort();
        subdirs.sort();
        foreach (file; names)
        {
            files ~= file;
            if (files.length >= maxSkillFiles)
                return;
        }
        foreach (sub; subdirs)
            walk(sub, false);
    }
    walk(skillPath, true);
    return files;
}

/++
Load a skill's full instructions: the body inside tags (cut and marked
when it runs past the cap), the directory it lives in, and the files it
ships so the model knows what it may read. Returns the reference's
error text when the skill is unknown or unreadable.
+/
string activateSkill(const(string) name, const(SkillInfo[string]) catalog)
{
    if (name !in catalog)
        return format("error: unknown skill: '%s'", name);
    const skill = catalog[name];
    const skillMd = buildPath(skill.path, skillFileName);
    string content;
    try
        content = readText(skillMd);
    catch (Exception e)
        return format("error: failed to read %s: %s", skillMd, e.msg);
    auto parsed = parseFrontmatter(content);
    if (parsed.error.length)
        return format("error: failed to parse SKILL.md: %s", parsed.error);

    auto body = stripMarkdownComments(parsed.body);
    bool truncated;
    if (body.length > maxSkillBodyChars)
    {
        body = cutBytes(body, maxSkillBodyChars);
        truncated = true;
    }

    string[] parts = [
        format("[Skill: %s activated]", name),
        "",
        "<skill-instructions>",
        body,
    ];
    if (truncated)
        parts ~= format("\n[truncated at %s characters]", maxSkillBodyChars);
    parts ~= "</skill-instructions>";
    parts ~= "";
    parts ~= format("Skill directory: %s", skill.path);
    const files = listSkillFiles(skill.path);
    if (files.length)
    {
        parts ~= "";
        parts ~= "Supporting files in this skill directory:";
        foreach (file; files)
            parts ~= "  " ~ file;
        parts ~= "";
        parts ~= "To read these files, use read_file with the absolute paths "
            ~ "shown above.";
    }
    else
        parts ~= format("To access supporting files, use read_file with absolute "
                ~ "paths under this directory (e.g. \"%s/scripts/example.py\").",
                skill.path);
    return join(parts, "\n");
}

/// The name starts at *pos* and runs while [a-z0-9-] continues, ending
/// on an alphanumeric; pos when no name starts there.
private size_t mentionEnd(const(string) text, size_t pos)
{
    if (pos >= text.length || !isNameStart(text[pos]))
        return pos;
    if (pos + 1 >= text.length || !isNameChar(text[pos + 1]))
        return pos + 1;
    size_t end = pos;
    while (end < text.length && isNameChar(text[end]))
        end++;
    while (end > pos && text[end - 1] == '-')
        end--;
    return end;
}

private bool isNameStart(const char c)
{
    return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
}

private bool isNameChar(const char c)
{
    return isNameStart(c) || c == '-';
}

/// Message text; empty for null or non-text content.
private string textOf(const ref ChatMessage msg)
{
    string text;
    msg.content.optionalMatch!((const(string) s) { text = s.idup; });
    return text;
}

/// A byte that ends a word for mention boundaries: ASCII alphanumerics
/// plus every multi-byte start, so a non-ASCII neighbour never triggers
/// an activation on its own. The `@file` marker holds the same line.
bool isWordByte(const char c)
{
    return c >= 0x80 || isAlphaNum(c);
}

/++
Names of catalog skills the text mentions as `$name`, in first
appearance order, deduplicated. Only names that exist in the catalog
come back; the marker must sit on a word boundary on both sides.
+/
string[] extractSkillMentions(const(string) text, const(SkillInfo[string]) catalog)
{
    if (!catalog.length || !text.canFind(skillMentionMarker))
        return [];
    string[] mentioned;
    size_t i = 0;
    while (i < text.length)
    {
        if (text[i] != skillMentionMarker)
        {
            i++;
            continue;
        }
        if (i > 0 && isWordByte(text[i - 1]))
        {
            i++; // the marker sits inside a word
            continue;
        }
        const end = mentionEnd(text, i + 1);
        if (end == i + 1)
        {
            i++; // no name follows the marker
            continue;
        }
        if (end < text.length && (isWordByte(text[end]) || text[end] == '-'))
        {
            i++; // the name runs into a word boundary
            continue;
        }
        const name = text[i + 1 .. end];
        if (name in catalog && !mentioned.canFind(name))
            mentioned ~= name;
        i = end;
    }
    return mentioned;
}

/++
The partial skill name being typed at the end of `text`, under the
same boundary rules `extractSkillMentions` applies: the marker sits on
a word boundary and the name is `[a-z0-9-]`, never opening on a dash.
Null when the cursor is not in a mention, an empty string when only
the marker is typed, which offers the whole catalog.
+/
string findSkillPrefix(const(string) text)
{
    const dollar = text.lastIndexOf(skillMentionMarker);
    if (dollar < 0)
        return null;
    if (dollar > 0 && isWordByte(text[dollar - 1]))
        return null;
    const partial = text[dollar + 1 .. $];
    if (!partial.length)
        return "";
    if (!isNameStart(partial[0]))
        return null;
    foreach (const c; partial)
        if (!isNameChar(c))
            return null;
    return partial;
}

@("a $skill mention at the end is the partial name")
unittest
{
    assert(findSkillPrefix("$se") == "se");
    assert(findSkillPrefix("$") == "");
    assert(findSkillPrefix("") is null);
    assert(findSkillPrefix("a$se") is null); // the marker sits in a word
    assert(findSkillPrefix("use $-x") is null); // never opens on a dash
    assert(findSkillPrefix("$se-") == "se-"); // a trailing dash is typed
    assert(findSkillPrefix("$SE") is null); // names are lowercase
    assert(findSkillPrefix("load $se now") is null); // it runs past the end
}

/++
`$skill-name` mentions in the newest user message activate their skills
as one synthetic assistant tool-call turn plus a tool result each: the
body lands in history as tool output, which compaction may trim like
any other tool output. Nothing is injected for any other message shape.
+/
void injectSkillMentions(ref ChatMessage[] messages, const(SkillInfo[string]) catalog)
{
    if (!catalog.length || !messages.length || messages[$ - 1].role != "user")
        return;
    const text = textOf(messages[$ - 1]);
    if (!text.canFind(skillMentionMarker))
        return;
    const names = extractSkillMentions(text, catalog);
    if (!names.length)
        return;
    const uid = randomUUID().toString[0 .. 8];
    ChatMessage assistant;
    assistant.role = "assistant";
    assistant.content = ChatMessageContent(null);
    foreach (name; names)
        assistant.toolCalls ~= ChatMessageToolCall("auto_skill_" ~ name ~ "_" ~ uid,
            ChatMessageFunctionCall(useSkillToolName, `{"name":"` ~ name ~ `"}`));
    messages ~= assistant;
    foreach (name; names)
        messages ~= toolChatMessage(useSkillToolName,
            activateSkill(name, catalog), "auto_skill_" ~ name ~ "_" ~ uid);
}

version (unittest)
{
    import std.array : replicate;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import openai : systemChatMessage, userChatMessage;
    import mbaete.config : xdgConfigEnv;

    private string scratchDir()
    {
        auto dir = buildPath(tempDir(), "mbaete-skills-" ~ randomUUID().toString);
        mkdirRecurse(dir);
        return dir;
    }

    /// One SKILL.md in *dir*, frontmatter and body as the reference expects.
    private void putSkill(const(string) dir, const(string) name,
        const(string) description, const(string) body = "Do the thing.")
    {
        mkdirRecurse(dir);
        write(buildPath(dir, skillFileName),
            "---\nname: " ~ name ~ "\ndescription: " ~ description
            ~ "\n---\n\n" ~ body ~ "\n");
    }

    @("frontmatter parses plain, quoted and block values")
    unittest
    {
        auto fm = parseFrontmatter("---\nname: deploy\n"
                ~ "description: Ship it\n---\n\nRun the script.\n");
        assert(!fm.error.length && fm.name == "deploy" && fm.description == "Ship it");
        assert(fm.body == "Run the script.");

        fm = parseFrontmatter("---\nname: 'a-b'\ndescription: \"hi\"\n---\nx");
        assert(!fm.error.length && fm.name == "a-b" && fm.description == "hi");

        fm = parseFrontmatter("---\nname: n\ndescription: |\n  one\n  two\n---\n");
        assert(!fm.error.length && fm.description == "one\ntwo");

        fm = parseFrontmatter("---\nname: n\ndescription: first\n  second\n---\n");
        assert(!fm.error.length && fm.description == "first second");

        fm = parseFrontmatter("name: n\n---\n");
        assert(fm.error == "missing opening '---' delimiter");
        fm = parseFrontmatter("---\nname: n\n");
        assert(fm.error == "missing closing '---' delimiter");
        fm = parseFrontmatter("---\ndescription: d\n---\n");
        assert(fm.error == "missing 'name' field");
        fm = parseFrontmatter("---\nname: n\n---\n");
        assert(fm.error == "missing 'description' field");
        fm = parseFrontmatter("---\nname: \"n\ndescription: d\n---\n");
        assert(fm.error == "missing closing \" for name");
        fm = parseFrontmatter("---\nname: \"n\" x\ndescription: d\n---\n");
        assert(fm.error.canFind("trailing content"));
    }

    @("skill names validate against their directory")
    unittest
    {
        assert(validateSkillName("deploy", "deploy") is null);
        assert(validateSkillName("deploy-ship", "deploy-ship") is null);
        assert(validateSkillName("a", "a") is null);
        assert(validateSkillName("Deploy", "Deploy") !is null);
        assert(validateSkillName("-lead", "-lead") !is null);
        assert(validateSkillName("trail-", "trail-") !is null);
        assert(validateSkillName("a--b", "a--b") !is null);
        assert(validateSkillName("under_score", "under_score") !is null);
        assert(validateSkillName("deploy", "ship") !is null);
        assert(validateSkillName("", "") !is null);
        const tooLong = "a".replicate(maxSkillNameChars + 1);
        assert(validateSkillName(tooLong, tooLong).canFind("exceeds 64"));
    }

    @("discovery keeps the first directory that offers a name")
    unittest
    {
        auto tmp = scratchDir();
        const savedXdg = environment.get(xdgConfigEnv);
        const savedHome = environment.get(homeEnv);
        scope (exit)
        {
            rmdirRecurse(tmp);
            if (savedXdg.length)
                environment[xdgConfigEnv] = savedXdg;
            else
                environment.remove(xdgConfigEnv);
            if (savedHome.length)
                environment[homeEnv] = savedHome;
            else
                environment.remove(homeEnv);
        }
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");
        environment[homeEnv] = buildPath(tmp, "home");
        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        mkdirRecurse(buildPath(tmp, "home"));

        const proj = buildPath(tmp, "proj");
        putSkill(buildPath(proj, runtimeDirName, skillsDirName, "deploy"),
            "deploy", "project deploy");
        putSkill(buildPath(proj, agentsDirName, skillsDirName, "deploy"),
            "deploy", "agents deploy");
        putSkill(buildPath(proj, agentsDirName, skillsDirName, "review"),
            "review", "agents review");
        putSkill(buildPath(tmp, "extra", "ship"), "ship", "extra ship");
        putSkill(buildPath(tmp, "extra", "a", "b", "nested"), "nested", "deep nested");
        putSkill(buildPath(tmp, "extra", "a", "b", "c", "deep"), "deep", "too deep");
        putSkill(buildPath(tmp, "xdg", "mbaete", skillsDirName, "ship"),
            "ship", "global ship");
        putSkill(buildPath(tmp, "home", agentsDirName, skillsDirName, "ship"),
            "ship", "home ship");

        auto catalog = discoverSkills(proj, [buildPath(tmp, "extra")]);
        assert(catalog["deploy"].description == "project deploy");
        assert(catalog["review"].description == "agents review");
        assert(catalog["ship"].description == "extra ship");
        assert(catalog["deploy"].isLocal);
        assert(!catalog["ship"].isLocal);
        assert("nested" in catalog);
        assert("deep" !in catalog); // past the scan depth
        assert(skillNames(catalog) == ["deploy", "nested", "review", "ship"]);
    }

    @("catalog lists file paths only for local skills")
    unittest
    {
        SkillInfo[string] catalog;
        catalog["deploy"] = SkillInfo("deploy", "Ship it", "/p/skills/deploy", true);
        catalog["review"] = SkillInfo("review", "Check the diff", "/u/skills/review", false);
        const text = formatSkillCatalog(catalog);
        assert(text.canFind("## Skills"));
        assert(text.canFind("- deploy: Ship it (file: /p/skills/deploy/SKILL.md)"));
        assert(text.canFind("- review: Check the diff"));
        assert(!text.canFind("review (file:"));
        assert(text.canFind("use_skill"));
        assert(text.canFind("$skill-name"));
        assert(formatSkillCatalog(null) == "");
    }

    @("activate loads the body and lists supporting files")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const dir = buildPath(tmp, "deploy");
        putSkill(dir, "deploy", "Ship it", "Run scripts/deploy.sh.");
        mkdirRecurse(buildPath(dir, "scripts"));
        write(buildPath(dir, "scripts", "deploy.sh"), "#!/bin/sh\n");
        SkillInfo[string] catalog;
        catalog["deploy"] = SkillInfo("deploy", "Ship it", dir, true);

        const text = activateSkill("deploy", catalog);
        assert(text.canFind("[Skill: deploy activated]"));
        assert(text.canFind("<skill-instructions>"));
        assert(text.canFind("Run scripts/deploy.sh."));
        assert(text.canFind("Skill directory: " ~ dir));
        assert(text.canFind(buildPath(dir, "scripts", "deploy.sh")));
        assert(activateSkill("nope", catalog) == "error: unknown skill: 'nope'");

        const bigDir = buildPath(tmp, "big");
        putSkill(bigDir, "big", "Big body", "x".replicate(maxSkillBodyChars + 10));
        SkillInfo[string] bigs;
        bigs["big"] = SkillInfo("big", "Big body", bigDir, true);
        assert(activateSkill("big", bigs).canFind(
                format("[truncated at %s characters]", maxSkillBodyChars)));
    }

    @("mentions extract catalog names after a dollar sign")
    unittest
    {
        SkillInfo[string] catalog;
        foreach (name; ["deploy", "review", "a"])
            catalog[name] = SkillInfo(name, "", "/s/" ~ name, true);

        assert(extractSkillMentions("please $deploy now", catalog) == ["deploy"]);
        assert(extractSkillMentions("$deploy then $review", catalog) == ["deploy", "review"]);
        assert(extractSkillMentions("$deploy again $deploy", catalog) == ["deploy"]);
        assert(extractSkillMentions("$a", catalog) == ["a"]);
        assert(extractSkillMentions("x$deploy", catalog).length == 0);
        assert(extractSkillMentions("cost$5", catalog).length == 0);
        assert(extractSkillMentions("$deploy-x", catalog).length == 0);
        assert(extractSkillMentions("$unknown", catalog).length == 0);
        assert(extractSkillMentions("$", catalog).length == 0);
        assert(extractSkillMentions("no marker here", catalog).length == 0);
        assert(extractSkillMentions("$deploy", null).length == 0);
    }

    @("a $mention lands as an assistant tool call and its result")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        putSkill(buildPath(tmp, "deploy"), "deploy", "Ship it", "Body.");
        SkillInfo[string] catalog;
        catalog["deploy"] = SkillInfo("deploy", "Ship it", buildPath(tmp, "deploy"), true);

        ChatMessage[] messages = [systemChatMessage("sys"), userChatMessage("use $deploy")];
        injectSkillMentions(messages, catalog);
        assert(messages.length == 4);
        assert(messages[2].role == "assistant");
        assert(messages[2].toolCalls.length == 1);
        assert(messages[2].toolCalls[0].id.startsWith("auto_skill_deploy_"));
        assert(messages[2].toolCalls[0].function_.name == useSkillToolName);
        assert(messages[3].role == "tool");
        assert(messages[3].toolCallId == messages[2].toolCalls[0].id);
        assert(messages[3].content.get!string().canFind("[Skill: deploy activated]"));

        ChatMessage[] plain = [userChatMessage("just a question")];
        injectSkillMentions(plain, catalog);
        assert(plain.length == 1);

        ChatMessage[] notUser = [systemChatMessage("sys")];
        injectSkillMentions(notUser, catalog);
        assert(notUser.length == 1);
    }
}
