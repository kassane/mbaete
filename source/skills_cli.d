/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.skills_cli;

import std.algorithm : canFind, endsWith, sort, startsWith;
import std.array : array, join, replace, split;
import std.datetime : Clock, UTC;
import std.file : copy, dirEntries, DirEntry, exists, getcwd, isDir, isFile,
    isSymlink, mkdirRecurse, read, readText, remove, rename, rmdirRecurse,
    SpanMode, tempDir, write;
import std.format : format;
import std.getopt : getopt, GetOptException, GetoptResult;
import std.path : baseName, buildPath, dirName, pathSplitter;
import std.process : Config, environment, kill, Pid, ProcessException,
    spawnProcess, thisProcessID, tryWait, wait;
import std.stdio : File, stderr, stdin, stdout;
import std.conv : octal;
import std.string : indexOf, lastIndexOf, strip, toStringz;
import std.uuid : randomUUID;

import core.sys.posix.signal : SIGKILL;
import core.thread : Thread;
import core.time : MonoTime, dur;

import toml;

import mbaete.config : findProjectRoot, runtimeDirName;
import mbaete.fetch : checkUrlSafety;
import mbaete.sanitize : stripControls;
import mbaete.skills : globalSkillsDir, parseFrontmatter, projectSkillsDir,
    skillFileName, skillsDirName, skillsLibraryDir, validateSkillName;
import mbaete.ui : colorFor, errorBlock, warningBlock;

/++
`mbaete skills` -- add, delete and list agent skills. The management
command is dispatched before the task parser, so a skill operation is
never mistaken for a task.

Skills live in three places: the project's runtime-dir skills, the
global config's skills, and a staging library two levels deep that
discovery never scans. `add <URL>` shallow-clones a repository and either
installs what it finds or stages the whole collection in the library;
`add <name>` installs from the library; `delete` and `list` address the
same three directories.
+/

/// The management command, recognised before any task reaches the model.
enum skillsCliCommand = "skills";
private enum addCommand = "add";
private enum deleteCommand = "delete";
private enum listCommand = "list";
private static immutable string[] helpFlags = ["-h", "--help"];

private enum gitBinary = "git";
private enum gitMissingMsg =
    "git is required to fetch skills from a URL — install git and retry";
private enum gitTimeoutSeconds = 120;
private enum gitPollMillis = 50;
private enum gitPromptEnv = "GIT_TERMINAL_PROMPT";
private enum gitProtocolEnv = "GIT_ALLOW_PROTOCOL";
private enum gitAllowedProtocols = "https:ssh:git";
private enum gitNoRedirect = "http.followRedirects=false";
private enum gitNoCredentialHelper = "credential.helper=";
private enum gitStdoutFile = "git.out";
private enum gitStderrFile = "git.err";
private enum gitDirName = ".git";
private enum fetchHeadRef = "FETCH_HEAD";

private enum tempPrefix = "mbaete-skills-";
/// Scratch holds a clone that may be private: owner-only, not the
/// umask's 0755, since /tmp is shared with every local account.
private enum uint scratchMode = octal!700;
private enum cloneDirName = "repo";
private enum originFileName = ".origin.toml";
private enum metaskillFileName = "SKILL.star";
private enum collectionSep = '/';
private enum refMarker = '#';
private enum errorPrefix = "error: ";
private static immutable string[] urlSchemes =
    ["http://", "https://", "ssh://", "git://"];
private enum sshPrefix = "git@";
private enum httpsPrefix = "https://";

private enum descriptionChars = 70;
private enum descriptionShortChars = 67;
private enum messageCapChars = 2000;

private enum installedStatus = "installed";
private enum replacedStatus = "replaced";
private enum skippedStatus = "skipped";

private enum skillsCliUsage = `usage: mbaete skills add [--global] [--force] [--ref REF] [--as NAME] <name-or-URL>
       mbaete skills delete [--global|--library] <name>
       mbaete skills list [--library]

Add, delete, and list agent skills.

Commands:
  add        install a skill from a git URL or the skills library
  delete     remove an installed or staged skill
  list       list installed or staged skills

Options:
  --global   with a URL, stage the collection in the library instead of
             activating it; with a name, install into the global skills
             directory instead of this project
  --force    replace an existing skill instead of skipping it
  --ref REF  git branch, tag, or commit to fetch (default: default branch)
  --as NAME  override the library collection name (only with --global <URL>)
  --library  list or delete staged library entries instead of active skills
`;

/// libc chmod, imported for the scratch directory's mode.
version (Posix) extern (C) int chmod(scope const(char)* path, uint mode);

/// A user-facing failure: printed once, and the command exits non-zero.
class SkillsCliError : Exception
{
    /// A message the command prints on its own, then exits non-zero.
    this(string msg)
    {
        super(msg);
    }
}

/// A validated skill directory and the name it installs under.
private struct Candidate
{
    string name;
    string path;
}

/// One candidate's verdict: a name, or the reason it has none.
private struct Validation
{
    string name;
    string err;
}

/// A skill as `list` reports it: its name and a flattened description.
private struct ListedSkill
{
    string name;
    string desc;
}

/// A collection holding a skill of the requested name.
private struct LibraryMatch
{
    string coll;
    string path;
}

/// One git run: exit status plus both streams, read back from capture
/// files so a chatty clone can never fill a pipe and deadlock us.
private struct GitRun
{
    int status;
    string outText;
    string errText;
}

/// `mbaete skills ...`: run the management CLI, return its exit code.
int runSkillsCli(string[] args)
{
    return runSkillsCliIn(findProjectRoot(getcwd()), args);
}

/++
The same, with the project root handed in so the project-active
directory can be pointed at a scratch tree instead of the real one.
+/
int runSkillsCliIn(const(string) projectBase, string[] args)
{
    if (!args.length)
    {
        stderr.writeln(skillsCliUsage);
        return 1;
    }
    if (helpFlags.canFind(args[0]))
    {
        stdout.writeln(skillsCliUsage);
        return 0;
    }
    try
    {
        if (args[0] == addCommand)
            return cmdAdd(projectBase, args[1 .. $]);
        if (args[0] == deleteCommand)
            return cmdDelete(projectBase, args[1 .. $]);
        if (args[0] == listCommand)
            return cmdList(projectBase, args[1 .. $]);
    }
    catch (SkillsCliError e)
    {
        stderr.writeln(errorBlock(e.msg, colorFor(stderr)));
        return 1;
    }
    stderr.writeln(skillsCliUsage);
    return 1;
}

// ---------- add ----------

private int cmdAdd(const(string) projectBase, string[] args)
{
    bool isGlobal, force;
    string refSpec, asName;
    // getopt treats the head as the program name and parses from there,
    // so the subcommand we already consumed is replaced by a placeholder.
    string[] argv = [skillsCliCommand ~ " " ~ addCommand] ~ args;
    GetoptResult parsed;
    try
        parsed = getopt(argv, "global", &isGlobal, "as", &asName, "ref", &refSpec,
            "force", &force);
    catch (GetOptException e)
        throw new SkillsCliError(e.msg);
    if (parsed.helpWanted)
    {
        stdout.writeln(skillsCliUsage);
        return 0;
    }
    const rest = argv[1 .. $];
    if (rest.length != 1)
        throw new SkillsCliError(
            "add takes exactly one target; run 'mbaete skills' for usage");

    const target = rest[0];
    const isUrl = looksLikeUrl(target);
    string urlTarget = target;
    // `add <url>#<ref>` names the ref in the URL itself.
    if (isUrl && !refSpec.length)
    {
        const hash = urlTarget.lastIndexOf(refMarker);
        if (hash > 0)
        {
            refSpec = urlTarget[hash + 1 .. $];
            urlTarget = urlTarget[0 .. hash];
        }
    }
    if (asName.length && !(isUrl && isGlobal))
        throw new SkillsCliError(
            "--as is only valid with 'skills add --global <URL>' (it names the library collection)");

    if (isUrl)
        return addFromUrl(projectBase, urlTarget, refSpec, isGlobal, force, asName);
    if (refSpec.length)
        throw new SkillsCliError("--ref is only valid when adding from a URL");
    return addFromName(projectBase, target, isGlobal, force);
}

private int addFromUrl(const(string) projectBase, const(string) url,
    const(string) refSpec, const bool isGlobal, const bool force, const(string) asName)
{
    const norm = normalizeUrl(url);
    checkHttpSafety(norm);

    const collection = asName.length ? asName : collectionNameFromUrl(norm);
    requireSafeComponent(collection, "collection name (use --as to override)");

    const tmpRoot = makeTempDir();
    scope (exit) removeQuietly(tmpRoot);
    const cloneDir = buildPath(tmpRoot, cloneDirName);
    const commit = cloneRepo(norm, refSpec, cloneDir, tmpRoot);
    const candidates = collectUrlCandidates(cloneDir);
    if (!candidates.length)
        throw new SkillsCliError(format("no valid skills found in %s", url));
    if (isGlobal)
        return stageCollection(collection, candidates, norm, refSpec, commit, force);
    return installCandidates(candidates, projectSkillsDir(projectBase), force,
        "this project");
}

private int addFromName(const(string) projectBase, const(string) name,
    const bool isGlobal, const bool force)
{
    const lib = skillsLibraryDir();
    if (!isDirPath(lib))
        throw new SkillsCliError(format(
            "the skills library is empty (%s); stage a collection first with 'mbaete skills add --global <URL>'",
            lib));
    const candidates = resolveLibrarySkills(name, lib);
    const dest = isGlobal ? globalSkillsDir() : projectSkillsDir(projectBase);
    return installCandidates(candidates, dest, force,
        isGlobal ? "global skills" : "this project");
}

/// Everything a library name can mean: one skill, one collection, or a
/// skill addressed inside one.
private Candidate[] resolveLibrarySkills(const(string) name, const(string) lib)
{
    if (name.canFind(collectionSep))
    {
        const slash = name.indexOf(collectionSep);
        const coll = name[0 .. slash];
        const skill = name[slash + 1 .. $];
        requireSafeComponent(coll, "collection");
        requireSafeComponent(skill, "skill name");
        const src = buildPath(lib, coll, skill);
        if (!isSkillDir(src))
            throw new SkillsCliError(format(
                "skill '%s' not found in library collection '%s'", skill, coll));
        const verdict = validateCandidate(src, skill);
        if (verdict.err.length)
            throw new SkillsCliError(format("invalid skill '%s': %s", name, verdict.err));
        return [Candidate(verdict.name, src)];
    }

    requireSafeComponent(name, "name");
    const collDir = buildPath(lib, name);
    if (isDirPath(collDir))
    {
        Candidate[] result;
        foreach (entry; sortedEntries(collDir))
        {
            if (!isSkillDir(entry.name))
                continue;
            const entryName = baseName(entry.name);
            const verdict = validateCandidate(entry.name, entryName);
            if (verdict.err.length)
            {
                warnSkipped(entryName, verdict.err);
                continue;
            }
            result ~= Candidate(verdict.name, entry.name);
        }
        if (!result.length)
            throw new SkillsCliError(format(
                "collection '%s' contains no valid skills", name));
        return result;
    }

    const matches = findSkillAcrossCollections(name, lib);
    if (!matches.length)
        throw new SkillsCliError(format(
            "'%s' not found in the skills library (neither a collection nor a skill)",
            name));
    if (matches.length > 1)
    {
        string[] locs;
        foreach (const m; matches)
            locs ~= m.coll ~ collectionSep ~ name;
        throw new SkillsCliError(format(
            "skill '%s' is ambiguous across collections: %s; disambiguate with 'collection/skill'",
            name, locs.join(", ")));
    }
    const verdict = validateCandidate(matches[0].path, name);
    if (verdict.err.length)
        throw new SkillsCliError(format("invalid skill '%s': %s", name, verdict.err));
    return [Candidate(verdict.name, matches[0].path)];
}

/// Every collection in the library holding a skill of this name.
private LibraryMatch[] findSkillAcrossCollections(const(string) name, const(string) lib)
{
    LibraryMatch[] matches;
    if (!isDirPath(lib))
        return matches;
    foreach (entry; sortedEntries(lib))
    {
        if (!isDirPath(entry.name) || baseName(entry.name).startsWith("."))
            continue;
        const candidate = buildPath(entry.name, name);
        if (isSkillDir(candidate))
            matches ~= LibraryMatch(baseName(entry.name), candidate);
    }
    return matches;
}

// ---------- delete ----------

private int cmdDelete(const(string) projectBase, string[] args)
{
    bool isGlobal, useLibrary;
    string[] argv = [skillsCliCommand ~ " " ~ deleteCommand] ~ args;
    try
        getopt(argv, "global", &isGlobal, "library", &useLibrary);
    catch (GetOptException e)
        throw new SkillsCliError(e.msg);
    const rest = argv[1 .. $];
    if (rest.length != 1)
        throw new SkillsCliError(
            "delete takes exactly one name; run 'mbaete skills' for usage");

    const name = rest[0];
    if (useLibrary)
        return deleteLibrary(name);
    if (name.canFind(collectionSep))
        throw new SkillsCliError(
            "'collection/skill' paths require --library; active skills are addressed by name only");
    requireSafeComponent(name, "skill name");
    const root = isGlobal ? globalSkillsDir() : projectSkillsDir(projectBase);
    safeDelete(buildPath(root, name), root);
    stdout.writeln(format("Removed skill '%s' from %s", name, root));
    return 0;
}

private int deleteLibrary(const(string) name)
{
    const lib = skillsLibraryDir();
    if (name.canFind(collectionSep))
    {
        const slash = name.indexOf(collectionSep);
        const coll = name[0 .. slash];
        const skill = name[slash + 1 .. $];
        requireSafeComponent(coll, "collection");
        requireSafeComponent(skill, "skill name");
        safeDelete(buildPath(lib, coll, skill), lib);
        stdout.writeln(format("Removed skill %s/%s from the library", coll, skill));
        return 0;
    }

    requireSafeComponent(name, "name");
    const collDir = buildPath(lib, name);
    if (isDirPath(collDir))
    {
        safeDelete(collDir, lib);
        stdout.writeln(format("Removed collection '%s' from the library", name));
        return 0;
    }

    const matches = findSkillAcrossCollections(name, lib);
    if (!matches.length)
        throw new SkillsCliError(format("'%s' not found in the skills library", name));
    if (matches.length > 1)
    {
        string[] locs;
        foreach (const m; matches)
            locs ~= m.coll ~ collectionSep ~ name;
        throw new SkillsCliError(format(
            "skill '%s' is ambiguous across collections: %s; disambiguate with 'collection/skill'",
            name, locs.join(", ")));
    }
    safeDelete(matches[0].path, lib);
    stdout.writeln(format("Removed skill %s/%s from the library", matches[0].coll, name));
    return 0;
}

private void safeDelete(const(string) target, const(string) root)
{
    if (isSymlinkPath(target))
        throw new SkillsCliError(format("refusing to delete symlink %s", target));
    if (!isDirPath(target))
        throw new SkillsCliError(format("not found: %s", target));
    // Nothing below root may be a link: a link planted in the library
    // would otherwise aim the removal outside it.
    if (!target.startsWith(root ~ "/") || symlinkInChain(root, target))
        throw new SkillsCliError(format("refusing to delete %s (outside %s)",
            target, root));
    rmdirRecurse(target);
}

private bool symlinkInChain(const(string) root, const(string) target)
{
    if (target.length <= root.length)
        return false;
    string current = root;
    foreach (component; target[root.length .. $].pathSplitter)
    {
        current = buildPath(current, component);
        if (isSymlinkPath(current))
            return true;
    }
    return false;
}

// ---------- list ----------

private int cmdList(const(string) projectBase, string[] args)
{
    bool useLibrary;
    string[] argv = [skillsCliCommand ~ " " ~ listCommand] ~ args;
    try
        getopt(argv, "library", &useLibrary);
    catch (GetOptException e)
        throw new SkillsCliError(e.msg);
    if (argv.length > 1)
        throw new SkillsCliError(
            "list takes no positional arguments; run 'mbaete skills' for usage");
    if (useLibrary)
        return listLibrary();
    printActive("project skills", projectSkillsDir(projectBase));
    printActive("global skills", globalSkillsDir());
    return 0;
}

private void printActive(const(string) label, const(string) root)
{
    stdout.writeln(format("%s (%s):", label, root));
    const items = scanActive(root);
    if (!items.length)
    {
        stdout.writeln("  (none)");
        return;
    }
    foreach (const item; items)
        stdout.writeln(format("  %s — %s", item.name, item.desc));
}

private ListedSkill[] scanActive(const(string) root)
{
    ListedSkill[] result;
    if (!isDirPath(root))
        return result;
    foreach (entry; sortedEntries(root))
    {
        if (!isSkillDir(entry.name))
            continue;
        string content;
        try
            content = readText(buildPath(entry.name, skillFileName));
        catch (Exception)
            continue;
        const parsed = parseFrontmatter(content);
        if (parsed.error.length)
            result ~= ListedSkill(stripControls(baseName(entry.name)),
                "(invalid SKILL.md)");
        else
            result ~= ListedSkill(stripControls(parsed.name),
                shortDescription(parsed.description));
    }
    return result;
}

private int listLibrary()
{
    const lib = skillsLibraryDir();
    stdout.writeln(format("skills library (%s):", lib));
    if (!isDirPath(lib))
    {
        stdout.writeln("  (empty)");
        return 0;
    }
    string[] collections;
    foreach (entry; sortedEntries(lib))
        if (isDirPath(entry.name) && !baseName(entry.name).startsWith("."))
            collections ~= entry.name;
    if (!collections.length)
    {
        stdout.writeln("  (empty)");
        return 0;
    }
    foreach (const coll; collections)
    {
        const origin = readOrigin(coll);
        stdout.writeln(format("  %s%s", stripControls(baseName(coll)),
            origin.length ? "  [" ~ stripControls(origin) ~ "]" : ""));
        foreach (entry; sortedEntries(coll))
            if (isSkillDir(entry.name))
                stdout.writeln(format("    %s", stripControls(baseName(entry.name))));
    }
    return 0;
}

/// One description line: whitespace flattened, capped at a readable width.
private string shortDescription(const(string) desc)
{
    const flat = stripControls(desc).split.join(" ");
    if (flat.length <= descriptionChars)
        return flat;
    return flat[0 .. descriptionShortChars] ~ "...";
}
// ---------- installing ----------

/// Copy every candidate into destRoot, reporting what landed. Nothing
/// installed with everything already present is still a success; a
/// failure, or no candidates at all, is not.
private int installCandidates(const(Candidate)[] candidates, const(string) destRoot,
    const bool force, const(string) where)
{
    string[] installed, skipped, failed;
    foreach (const cand; candidates)
    {
        string status;
        try
            status = atomicInstall(cand.path, destRoot, cand.name, force);
        catch (Exception e)
        {
            warnGeneric(format("failed to install '%s': %s", cand.name, e.msg));
            failed ~= cand.name;
            continue;
        }
        if (status == skippedStatus)
        {
            warnGeneric(format("skill '%s' already exists in %s; use --force to replace",
                cand.name, destRoot));
            skipped ~= cand.name;
            continue;
        }
        installed ~= cand.name;
        const note = metaskillNote(destRoot, cand.name);
        if (note.length)
            stdout.writeln(note);
    }

    if (installed.length)
    {
        stdout.writeln(format("Installed %s skill(s) into %s (%s): %s",
            installed.length, where, destRoot, installed.join(", ")));
        return 0;
    }
    if (skipped.length && !failed.length)
        return 0;
    return 1;
}

/// One skill dir into destRoot/name, staged beside it and moved in.
private string atomicInstall(const(string) src, const(string) destRoot,
    const(string) name, const bool force)
{
    const dest = buildPath(destRoot, name);
    if (exists(dest) && !force)
        return skippedStatus;
    mkdirRecurse(destRoot);
    const tmp = buildPath(destRoot, tmpName(name));
    removeQuietly(tmp);
    scope (exit) removeQuietly(tmp);
    copyTree(src, tmp);
    return atomicReplace(tmp, dest) ? replacedStatus : installedStatus;
}

/++
Move tmp into place at dest, atomically replacing any existing dest.
Returns true when something was replaced. If the second move fails
after the old dest was set aside, the old dest goes back, so dest is
never left missing.
+/
private bool atomicReplace(const(string) tmp, const(string) dest)
{
    if (!exists(dest))
    {
        rename(tmp, dest);
        return false;
    }
    const aside = buildPath(dirName(dest), asideName(dest));
    removeQuietly(aside);
    rename(dest, aside);
    try
        rename(tmp, dest);
    catch (Exception e)
    {
        if (exists(aside) && !exists(dest))
            rename(aside, dest);
        throw e;
    }
    removeQuietly(aside);
    return true;
}

/++
A recursive copy that skips `.git` at any depth and never follows a
symlink: validation rejects links before we get here, so a link found
now means the source changed underneath us and the safe answer is to
leave it behind rather than read through it.
+/
private void copyTree(const(string) src, const(string) dst)
{
    mkdirRecurse(dst);
    foreach (entry; dirEntries(src, SpanMode.shallow, false))
    {
        const name = baseName(entry.name);
        if (name == gitDirName || entry.isSymlink)
            continue;
        if (entry.isDir)
            copyTree(entry.name, buildPath(dst, name));
        else if (entry.isFile)
            copy(entry.name, buildPath(dst, name));
    }
}

/// Copy a whole collection into the library, with where it came from.
private int stageCollection(const(string) collection, const(Candidate)[] candidates,
    const(string) url, const(string) refSpec, const(string) commit, const bool force)
{
    const lib = skillsLibraryDir();
    const destColl = buildPath(lib, collection);
    if (exists(destColl) && !force)
        throw new SkillsCliError(format(
            "collection '%s' is already staged in the library; use --force to replace it",
            collection));
    mkdirRecurse(lib);
    const tmpColl = buildPath(lib, tmpName(collection));
    removeQuietly(tmpColl);
    scope (exit) removeQuietly(tmpColl);
    mkdirRecurse(tmpColl);
    foreach (const cand; candidates)
        copyTree(cand.path, buildPath(tmpColl, cand.name));
    writeOrigin(tmpColl, url, refSpec, commit);
    cast(void) atomicReplace(tmpColl, destColl);

    string[] names;
    foreach (const cand; candidates)
        names ~= cand.name;
    stdout.writeln(format("Staged %s skill(s) into the library (%s):",
        candidates.length, destColl));
    stdout.writeln("  " ~ names.join(", "));
    stdout.writeln(format(
        "Run 'mbaete skills add %s' to install them into this project,", collection));
    stdout.writeln(format(
        "or 'mbaete skills add --global %s' to install them globally.", collection));
    return 0;
}

/// The note a shipped metaskill earns; empty when none is shipped.
private string metaskillNote(const(string) destRoot, const(string) name)
{
    if (!isRegularFile(buildPath(destRoot, name, metaskillFileName)))
        return "";
    return format(
        "note: skill '%s' ships a %s metaskill (executable code); it will not run unless you enable metaskills",
        name, metaskillFileName);
}

private void warnGeneric(const(string) msg)
{
    stderr.writeln(warningBlock(msg, colorFor(stderr)));
}

private void warnSkipped(const(string) name, const(string) err)
{
    warnGeneric(format("skipping skill '%s': %s", name, err));
}

// ---------- provenance ----------

private void writeOrigin(const(string) collDir, const(string) url,
    const(string) refSpec, const(string) commit)
{
    string[] lines;
    lines ~= "url = " ~ tomlString(url);
    if (refSpec.length)
        lines ~= "ref = " ~ tomlString(refSpec);
    if (commit.length)
        lines ~= "commit = " ~ tomlString(commit);
    lines ~= "fetched_at = " ~ tomlString(Clock.currTime(UTC()).toISOExtString());
    write(buildPath(collDir, originFileName), lines.join("\n") ~ "\n");
}

/// The origin a staged collection still remembers, or none.
private string readOrigin(const(string) coll)
{
    const path = buildPath(coll, originFileName);
    if (!isRegularFile(path))
        return null;
    try
    {
        auto table = parseTOML(readText(path)).table;
        if ("url" !in table)
            return null;
        const url = textOf(table["url"]);
        if (!url.length)
            return null;
        if ("ref" in table)
        {
            const refSpec = textOf(table["ref"]);
            if (refSpec.length)
                return url ~ " @ " ~ refSpec;
        }
        return url;
    }
    catch (Exception)
        return null;
}

private string textOf(const TOMLValue value)
{
    return value.type == TOML_TYPE.STRING ? value.str.idup : null;
}

private string tomlString(const(string) s)
{
    return "\"" ~ s.replace("\\", `\\`).replace("\"", `\"`) ~ "\"";
}

// ---------- fetching ----------

/++
Shallow-clone url (optionally at refSpec) into dest and return the commit
it landed on. Everything git prints goes to capture files under
captureDir: a clone can be chatty enough to fill a pipe, and blocking on
a full pipe while waiting for the exit would hang the command.
+/
private string cloneRepo(const(string) url, const(string) refSpec,
    const(string) dest, const(string) captureDir)
{
    string[] argv = [gitBinary, "-c", gitNoRedirect, "-c", gitNoCredentialHelper,
        "clone", "--depth", "1", "--no-tags"];
    if (refSpec.length)
        argv ~= ["--branch", refSpec];
    argv ~= ["--", url, dest];

    const cloned = runGit(argv, captureDir, null, url);
    if (cloned.status != 0)
    {
        if (!refSpec.length)
            throw new SkillsCliError(format("git clone failed: %s", gitMessage(cloned)));
        // --branch refuses a commit SHA: start empty, fetch it, check it out.
        if (isDirPath(dest))
            clearDir(dest);
        mkdirRecurse(dest);
        void step(string[] stepArgv)
        {
            const r = runGit(stepArgv, captureDir, dest, url);
            if (r.status != 0)
                throw new SkillsCliError(format("git could not fetch ref '%s': %s",
                    refSpec, gitMessage(r)));
        }
        step([gitBinary, "init", "-q", dest]);
        step([gitBinary, "remote", "add", "origin", url]);
        step([gitBinary, "fetch", "--depth", "1", "origin", "--", refSpec]);
        step([gitBinary, "checkout", "-q", fetchHeadRef]);
    }

    const head = runGit([gitBinary, "rev-parse", "HEAD"], captureDir, dest, url);
    return head.status == 0 ? head.outText.strip : "";
}

/++
One git run under a deadline. The deadline matters because a stalled
fetch would otherwise hold the command open forever, and the capture
files matter because they keep git's output from ever blocking on a pipe.
+/
private GitRun runGit(string[] argv, const(string) captureDir,
    const(string) workDir, const(string) url)
{
    const outPath = buildPath(captureDir, gitStdoutFile);
    const errPath = buildPath(captureDir, gitStderrFile);
    File outHandle, errHandle;
    try
    {
        outHandle = File(outPath, "w");
        errHandle = File(errPath, "w");
    }
    catch (Exception e)
        throw new SkillsCliError("cannot capture git output: " ~ e.msg);

    string[string] env = environment.toAA();
    env[gitPromptEnv] = "0";
    env[gitProtocolEnv] = gitAllowedProtocols;

    Pid child;
    try
    {
        child = spawnProcess(argv, stdin, outHandle, errHandle, env, Config.none,
            workDir);
    }
    catch (ProcessException)
        throw new SkillsCliError(gitMissingMsg);

    const deadline = MonoTime.currTime + dur!"seconds"(gitTimeoutSeconds);
    int status;
    while (true)
    {
        const attempt = tryWait(child);
        if (attempt.terminated)
        {
            status = attempt.status;
            break;
        }
        if (MonoTime.currTime >= deadline)
        {
            kill(child, SIGKILL);
            wait(child);
            throw new SkillsCliError(format("git timed out fetching %s", url));
        }
        Thread.sleep(dur!"msecs"(gitPollMillis));
    }
    return GitRun(status, readCapture(outPath), readCapture(errPath));
}

private string readCapture(const(string) path) @trusted
{
    try
        return cast(string) read(path);
    catch (Exception)
        return "";
}

/// What a failed run said: stderr when it has an opinion, stdout when
/// it does not, flattened and capped so a wall of git output cannot
/// flood the terminal.
private string gitMessage(const GitRun run)
{
    const raw = run.errText.strip.length ? run.errText.strip : run.outText.strip;
    const text = stripControls(raw);
    if (text.length <= messageCapChars)
        return text;
    auto cut = messageCapChars;
    while (cut > 0 && (text[cut] & 0xC0) == 0x80)
        cut--;
    return text[0 .. cut] ~ "...";
}

private void clearDir(const(string) path)
{
    foreach (entry; dirEntries(path, SpanMode.shallow, false))
    {
        try
        {
            if (entry.isDir && !entry.isSymlink)
                rmdirRecurse(entry.name);
            else
                remove(entry.name);
        }
        catch (Exception)
        {
        }
    }
}

// ---------- url handling ----------

/// Conservatively decide whether an argument is a URL rather than a name.
private bool looksLikeUrl(const(string) s)
{
    foreach (const scheme; urlSchemes)
        if (startsWith(s, scheme))
            return true;
    if (s.canFind("://"))
        return true;
    // git@host:owner/repo
    const at = s.indexOf('@');
    if (at > 0)
    {
        const colon = s.indexOf(':', at + 1);
        if (colon > at + 1 && !s[0 .. at].canFind('/')
                && !s[at + 1 .. colon].canFind('/')
                && !s[at + 1 .. colon].canFind(':'))
            return true;
    }
    // host/owner/repo shorthand: a URL only when the first component
    // looks like a host, so "collection/skill" stays a name.
    const slash = s.indexOf('/');
    if (slash >= 0 && !s.canFind(' '))
        return s[0 .. slash].canFind('.');
    return false;
}

private string normalizeUrl(const(string) url)
{
    foreach (const scheme; urlSchemes)
        if (startsWith(url, scheme))
            return url;
    if (startsWith(url, sshPrefix))
        return url;
    return httpsPrefix ~ url;
}

/// The collection a URL becomes: its last path component, sans `.git`.
private string collectionNameFromUrl(const(string) url)
{
    string rest;
    if (startsWith(url, sshPrefix))
    {
        const colon = url.indexOf(':');
        rest = colon < 0 ? url : url[colon + 1 .. $];
    }
    else
    {
        const scheme = url.indexOf("://");
        rest = scheme < 0 ? url : url[scheme + 3 .. $];
    }
    foreach (i, const c; rest)
        if (c == '?' || c == refMarker)
        {
            rest = rest[0 .. i];
            break;
        }
    while (rest.endsWith("/"))
        rest = rest[0 .. $ - 1];
    const slash = lastIndexOf(rest, '/');
    const base = slash < 0 ? rest : rest[slash + 1 .. $];
    return base.endsWith(".git") ? base[0 .. $ - 4] : base;
}

/// Reject an http(s) URL resolving to a private or internal address.
private void checkHttpSafety(const(string) url)
{
    if (!startsWith(url, "http://") && !startsWith(url, "https://"))
        return;
    const err = checkUrlSafety(url);
    if (!err.length)
        return;
    throw new SkillsCliError(
        startsWith(err, errorPrefix) ? err[errorPrefix.length .. $] : err);
}

// ---------- candidates and validation ----------

/++
What a cloned repository offers: everything under `skills/`, or the
repository itself when its SKILL.md sits at the root. A symlinked
`skills/` would resolve outside the clone, so it is refused outright.
+/
private Candidate[] collectUrlCandidates(const(string) clone)
{
    Candidate[] result;
    const skillsRoot = buildPath(clone, skillsDirName);
    if (isSymlinkPath(skillsRoot))
        throw new SkillsCliError(
            "repository 'skills' is a symlink, which is not allowed");
    if (isDirPath(skillsRoot))
    {
        foreach (entry; sortedEntries(skillsRoot))
        {
            if (entry.isSymlink || !isSkillDir(entry.name))
                continue;
            const entryName = baseName(entry.name);
            const verdict = validateCandidate(entry.name, entryName);
            if (verdict.err.length)
            {
                warnSkipped(entryName, verdict.err);
                continue;
            }
            result ~= Candidate(verdict.name, entry.name);
        }
    }
    else if (isRegularFile(buildPath(clone, skillFileName)))
    {
        const verdict = validateCandidate(clone, null);
        if (verdict.err.length)
            throw new SkillsCliError(format(
                "invalid skill at repository root: %s", verdict.err));
        result ~= Candidate(verdict.name, clone);
    }
    else
        throw new SkillsCliError(
            "no 'skills/' directory or SKILL.md found in the repository");
    return result;
}

/++
A candidate skill directory: no link anywhere inside it, a SKILL.md we
can read and parse, and a frontmatter name that matches the directory it
will live in. The link check comes first so a symlinked SKILL.md is
never read before it is refused.
+/
private Validation validateCandidate(const(string) src, const(string) expectedDirName)
{
    if (treeHasSymlink(src))
        return Validation(null, "contains a symlink, which is not allowed in a skill");
    const skillMd = buildPath(src, skillFileName);
    if (!isRegularFile(skillMd))
        return Validation(null, "cannot read SKILL.md: not a regular file");
    string content;
    try
        content = readText(skillMd);
    catch (Exception e)
        return Validation(null, "cannot read SKILL.md: " ~ e.msg);
    const parsed = parseFrontmatter(content);
    if (parsed.error.length)
        return Validation(null, "invalid SKILL.md frontmatter: " ~ parsed.error);
    const expected = expectedDirName.length ? expectedDirName : parsed.name;
    const err = validateSkillName(parsed.name, expected);
    if (err.length)
        return Validation(null, err);
    return Validation(parsed.name, null);
}

/++
True when the skill directory itself, or anything inside it, is a
symlink. A cloned repository's `.git` is pruned so the links a clone
ships for its own purposes never trip the check.
+/
private bool treeHasSymlink(const(string) root)
{
    if (isSymlinkPath(root))
        return true;
    if (!isDirPath(root))
        return false;
    foreach (entry; dirEntries(root, SpanMode.shallow, false))
    {
        const name = baseName(entry.name);
        if (name == gitDirName && entry.isDir)
            continue;
        if (entry.isSymlink)
            return true;
        if (entry.isDir && treeHasSymlink(entry.name))
            return true;
    }
    return false;
}

/++
A path component that cannot escape its parent: no separators, no
traversal, and only the characters a name may carry.
+/
private void requireSafeComponent(const(string) name, const(string) what)
{
    if (!name.length || name == "." || name == ".." || !safeComponentShape(name))
        throw new SkillsCliError(format("invalid %s: '%s'", what, name));
}

private bool safeComponentShape(const(string) name)
{
    foreach (const c; name)
        if (!(c == '.' || c == '_' || c == '-'
                || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                || (c >= '0' && c <= '9')))
            return false;
    return true;
}

// ---------- filesystem helpers ----------

private string makeTempDir()
{
    const dir = buildPath(tempDir(),
        tempPrefix ~ randomUUID().toString.replace("-", ""));
    mkdirRecurse(dir);
    if (chmod(dir.toStringz, scratchMode) != 0)
    {
        removeQuietly(dir);
        throw new SkillsCliError("cannot lock down the scratch directory: " ~ dir);
    }
    return dir;
}

private void removeQuietly(const(string) path)
{
    try
    {
        if (isSymlinkPath(path) || isRegularFile(path))
            remove(path);
        else if (isDirPath(path))
            rmdirRecurse(path);
    }
    catch (Exception)
    {
    }
}

private bool isDirPath(const(string) path)
{
    try
        return exists(path) && isDir(path);
    catch (Exception)
        return false;
}

private bool isRegularFile(const(string) path)
{
    try
        return exists(path) && isFile(path);
    catch (Exception)
        return false;
}

private bool isSymlinkPath(const(string) path)
{
    try
        return isSymlink(path);
    catch (Exception)
        return false;
}

/// A skill directory: a real directory carrying a SKILL.md.
private bool isSkillDir(const(string) path)
{
    return isDirPath(path) && isRegularFile(buildPath(path, skillFileName));
}

/// The directory's children, sorted, links not followed.
private DirEntry[] sortedEntries(const(string) path)
{
    auto entries = dirEntries(path, SpanMode.shallow, false).array;
    entries.sort!((a, b) => a.name < b.name);
    return entries;
}

private string tmpName(const(string) kind)
{
    return format(".%s.tmp-%s", kind, thisProcessID);
}

private string asideName(const(string) dest)
{
    return format(".%s.old-%s", baseName(dest), thisProcessID);
}

version (unittest)
{
    import std.file : symlink;
    import std.process : environment;

    import mbaete.config : xdgConfigEnv;

    private string scratchDir()
    {
        auto dir = buildPath(tempDir(),
            "mbaete-skills-cli-" ~ randomUUID().toString.replace("-", ""));
        mkdirRecurse(dir);
        return dir;
    }

    private void removeScratch(const(string) dir)
    {
        try
            rmdirRecurse(dir);
        catch (Exception)
        {
        }
    }

    /// A minimal but valid skill directory.
    private void writeSkill(const(string) dir, const(string) name,
        const(string) description)
    {
        mkdirRecurse(dir);
        write(buildPath(dir, skillFileName),
            "---\nname: " ~ name ~ "\ndescription: " ~ description
            ~ "\n---\n\nBody of " ~ name ~ ".\n");
    }

    /// Point XDG_CONFIG_HOME at a scratch tree and hand back what it
    /// was, for restoreConfigHome at the end of the test.
    private string useConfigHome(const(string) xdg)
    {
        const saved = environment.get(xdgConfigEnv);
        environment[xdgConfigEnv] = xdg;
        return saved;
    }

    /// Put XDG_CONFIG_HOME back however the test ended.
    private void restoreConfigHome(const(string) saved)
    {
        if (saved.length)
            environment[xdgConfigEnv] = saved;
        else
            cast(void) environment.remove(xdgConfigEnv);
    }

    /// The library a by-name install reads from, plus the project it
    /// installs into.
    private struct Fixture
    {
        string root;
        string project;
        string xdg;
    }

    private Fixture makeFixture()
    {
        Fixture f;
        f.root = scratchDir();
        f.project = buildPath(f.root, "repo");
        f.xdg = buildPath(f.root, "xdg");
        mkdirRecurse(f.project);
        writeSkill(buildPath(f.xdg, "mbaete", "library", "skills", "demo",
            "demo-skill"), "demo-skill", "a demo skill");
        return f;
    }

    private void dropFixture(const ref Fixture f)
    {
        removeScratch(f.root);
    }

    @("skills spots a url and leaves a name alone")
    unittest
    {
        assert(looksLikeUrl("https://github.com/o/r"));
        assert(looksLikeUrl("http://example.com/o/r"));
        assert(looksLikeUrl("ssh://host/owner/repo"));
        assert(looksLikeUrl("git://host/owner/repo"));
        assert(looksLikeUrl("git@host:owner/repo"));
        assert(looksLikeUrl("github.com/o/r"));
        assert(looksLikeUrl("host.tld/o/r"));
        assert(!looksLikeUrl("demo-skill"));
        assert(!looksLikeUrl("collection/skill"));
        assert(!looksLikeUrl("/tmp/repo"));
        assert(!looksLikeUrl("o/r"));
        assert(!looksLikeUrl("mail@example.com"));
    }

    @("skills names the library collection after the repository")
    unittest
    {
        assert(collectionNameFromUrl("https://github.com/o/r") == "r");
        assert(collectionNameFromUrl("https://github.com/o/r.git") == "r");
        assert(collectionNameFromUrl("https://github.com/o/r/") == "r");
        assert(collectionNameFromUrl("git@host:owner/repo") == "repo");
        assert(normalizeUrl("github.com/o/r") == "https://github.com/o/r");
        assert(normalizeUrl("ssh://host/r") == "ssh://host/r");
    }

    @("skills only accepts a safe path component")
    unittest
    {
        bool refused;
        try
            requireSafeComponent("../etc", "name");
        catch (SkillsCliError)
            refused = true;
        assert(refused);

        refused = false;
        try
            requireSafeComponent("a b", "name");
        catch (SkillsCliError)
            refused = true;
        assert(refused);

        refused = false;
        try
            requireSafeComponent("", "name");
        catch (SkillsCliError)
            refused = true;
        assert(refused);

        requireSafeComponent("a-b_C.1", "name"); // must not throw
    }

    @("skills add installs a library skill into the project")
    unittest
    {
        auto f = makeFixture();
        scope (exit) dropFixture(f);
        const savedXdg = useConfigHome(f.xdg);
        scope (exit) restoreConfigHome(savedXdg);

        assert(runSkillsCliIn(f.project, ["add", "demo-skill"]) == 0);
        assert(isFile(buildPath(f.project, runtimeDirName, skillsDirName,
            "demo-skill", skillFileName)));
    }

    @("skills add replaces nothing without --force")
    unittest
    {
        auto f = makeFixture();
        scope (exit) dropFixture(f);
        const savedXdg = useConfigHome(f.xdg);
        scope (exit) restoreConfigHome(savedXdg);

        const installed = buildPath(f.project, runtimeDirName, skillsDirName,
            "demo-skill", skillFileName);
        assert(runSkillsCliIn(f.project, ["add", "demo-skill"]) == 0);
        write(installed, "MARKER");

        // already present: skipped, and skipping is still a success
        assert(runSkillsCliIn(f.project, ["add", "demo-skill"]) == 0);
        assert(readText(installed) == "MARKER");

        // --force puts the library copy back
        assert(runSkillsCliIn(f.project, ["add", "--force", "demo-skill"]) == 0);
        assert(readText(installed).canFind("a demo skill"));
    }

    @("skills add --global installs into the global directory")
    unittest
    {
        auto f = makeFixture();
        scope (exit) dropFixture(f);
        const savedXdg = useConfigHome(f.xdg);
        scope (exit) restoreConfigHome(savedXdg);

        assert(runSkillsCliIn(f.project, ["add", "--global", "demo-skill"]) == 0);
        assert(isFile(buildPath(f.xdg, "mbaete", skillsDirName, "demo-skill",
            skillFileName)));
    }

    @("skills add refuses a name that escapes the library")
    unittest
    {
        auto f = makeFixture();
        scope (exit) dropFixture(f);
        const savedXdg = useConfigHome(f.xdg);
        scope (exit) restoreConfigHome(savedXdg);

        assert(runSkillsCliIn(f.project, ["add", "../../etc"]) == 1);
        assert(runSkillsCliIn(f.project, ["add", "--ref", "main", "demo-skill"]) == 1);
        assert(runSkillsCliIn(f.project, ["add", "missing-skill"]) == 1);
    }

    @("skills list reports what is installed and parses the frontmatter")
    unittest
    {
        auto f = makeFixture();
        scope (exit) dropFixture(f);
        const savedXdg = useConfigHome(f.xdg);
        scope (exit) restoreConfigHome(savedXdg);

        assert(runSkillsCliIn(f.project, ["add", "demo-skill"]) == 0);
        assert(runSkillsCliIn(f.project, ["list"]) == 0);
        assert(runSkillsCliIn(f.project, ["list", "--library"]) == 0);

        const items = scanActive(buildPath(f.project, runtimeDirName, skillsDirName));
        assert(items.length == 1);
        assert(items[0].name == "demo-skill");
        assert(items[0].desc == "a demo skill");
    }

    @("skills delete removes a skill, a link and a traversal name safely")
    unittest
    {
        auto f = makeFixture();
        scope (exit) dropFixture(f);
        const savedXdg = useConfigHome(f.xdg);
        scope (exit) restoreConfigHome(savedXdg);
        const skillsRoot = buildPath(f.project, runtimeDirName, skillsDirName);

        assert(runSkillsCliIn(f.project, ["add", "demo-skill"]) == 0);
        assert(runSkillsCliIn(f.project, ["delete", "demo-skill"]) == 0);
        assert(!exists(buildPath(skillsRoot, "demo-skill")));
        assert(runSkillsCliIn(f.project, ["delete", "demo-skill"]) == 1);

        // a link is refused, never followed out of the skills directory
        mkdirRecurse(skillsRoot);
        const elsewhere = buildPath(f.root, "elsewhere");
        mkdirRecurse(elsewhere);
        symlink(elsewhere, buildPath(skillsRoot, "link"));
        assert(runSkillsCliIn(f.project, ["delete", "link"]) == 1);
        assert(isSymlink(buildPath(skillsRoot, "link")));

        assert(runSkillsCliIn(f.project, ["delete", ".."]) == 1);
        assert(runSkillsCliIn(f.project, ["delete", "a/b"]) == 1);
    }

    @("skills collects a skills directory and refuses a symlinked one")
    unittest
    {
        const root = scratchDir();
        scope (exit) removeScratch(root);

        // one valid skill, one without frontmatter: the bad one is skipped
        const clone = buildPath(root, "clone");
        writeSkill(buildPath(clone, skillsDirName, "good-skill"),
            "good-skill", "fine");
        mkdirRecurse(buildPath(clone, skillsDirName, "bad-skill"));
        write(buildPath(clone, skillsDirName, "bad-skill", skillFileName),
            "no frontmatter here");
        const found = collectUrlCandidates(clone);
        assert(found.length == 1);
        assert(found[0].name == "good-skill");

        // a repository root carrying SKILL.md is a single skill
        const single = buildPath(root, "single");
        writeSkill(single, "root-skill", "at the root");
        const one = collectUrlCandidates(single);
        assert(one.length == 1);
        assert(one[0].name == "root-skill");

        // neither layout: refused
        const empty = buildPath(root, "empty");
        mkdirRecurse(empty);
        bool refused;
        try
            cast(void) collectUrlCandidates(empty);
        catch (SkillsCliError e)
        {
            refused = true;
            assert(e.msg.canFind("no 'skills/' directory"));
        }
        assert(refused);

        // a symlinked skills/ would resolve outside the clone
        const linked = buildPath(root, "linked");
        mkdirRecurse(linked);
        symlink(clone, buildPath(linked, skillsDirName));
        refused = false;
        try
            cast(void) collectUrlCandidates(linked);
        catch (SkillsCliError e)
        {
            refused = true;
            assert(e.msg.canFind("symlink"));
        }
        assert(refused);
    }

    @("skills validation refuses a link inside the skill tree")
    unittest
    {
        const root = scratchDir();
        scope (exit) removeScratch(root);
        const skill = buildPath(root, "sk");
        writeSkill(skill, "sk", "a description");

        const clean = validateCandidate(skill, "sk");
        assert(!clean.err.length);
        assert(clean.name == "sk");

        symlink("/etc/hosts", buildPath(skill, "leak"));
        const linked = validateCandidate(skill, "sk");
        assert(linked.err.length);
        assert(linked.err.canFind("symlink"));
    }

    @("skills staging writes the origin it fetched from")
    unittest
    {
        const root = scratchDir();
        scope (exit) removeScratch(root);
        const xdg = buildPath(root, "xdg");
        const savedXdg = useConfigHome(xdg);
        scope (exit) restoreConfigHome(savedXdg);

        const src = buildPath(root, "src");
        writeSkill(buildPath(src, skillsDirName, "staged-skill"),
            "staged-skill", "from a url");
        const candidates = collectUrlCandidates(src);
        assert(candidates.length == 1);

        assert(stageCollection("demo", candidates, "https://example.com/o/r",
            "v1", "deadbeef", false) == 0);
        const coll = buildPath(skillsLibraryDir(), "demo");
        assert(isFile(buildPath(coll, "staged-skill", skillFileName)));
        const origin = readOrigin(coll);
        assert(origin == "https://example.com/o/r @ v1");

        // staged already: refusing to overwrite without --force
        bool refused;
        try
            cast(void) stageCollection("demo", candidates,
                "https://example.com/o/r", "v1", "deadbeef", false);
        catch (SkillsCliError e)
        {
            refused = true;
            assert(e.msg.canFind("--force"));
        }
        assert(refused);
        assert(stageCollection("demo", candidates, "https://example.com/o/r",
            null, "deadbeef0002", true) == 0);
        assert(readOrigin(coll) == "https://example.com/o/r");
    }
}
