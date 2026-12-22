/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.cli;

import std.array : join;
import std.getopt : getopt, GetOptException;
import std.conv : ConvException;
import std.string : strip;
import std.format : format;

import mbaete.tools : FilesMode, defaultMaxOutputBytes, defaultMaxReadLines;

/// Default agent loop cap, the REPL value of --max-turns.
enum defaultMaxTurns = 200;
/// Product name and version; keep versionString in step with dub.json
/// at every release.
enum productName = "mbaete";
/// Version printed by -v/--version.
enum versionString = "0.4.2";

/// The --commands vocabulary: unrestricted, disabled, approval (not in
/// this build), or a comma-separated whitelist.
enum commandsAll = "all";
/// Disabled: no command is ever executed.
enum commandsNone = "none";
/// Approval mode; refused by the parser in this build.
enum commandsAsk = "ask";

/// Bad command line: main prints the message and exits 1.
class CliError : Exception
{
    /// Usage-error text main prints before exiting 1.
    this(string msg)
    {
        super(msg);
    }
}

/// Everything the flags can override; empty strings mean "keep env/config".
struct CliOptions
{
    /// -h/--help was passed.
    bool helpRequested;
    /// --repl: run interactively rather than one-shot.
    bool repl;
    /// Allow / and ! command dispatch in one-shot mode.
    bool oneshotCommands;
    /// Model id overriding env and config.
    string model;
    /// Provider base URL overriding config.
    string baseUrl;
    /// API key overriding env and config.
    string apiKey;
    /// Named profile from config (`[profiles.NAME]`); empty = the file's pick.
    string profile;
    /// Print the available profiles and exit.
    bool listProfiles;
    /// Sampling temperature; NaN leaves config, then provider default.
    double temperature = double.nan; // unset: config, then provider default
    /// Maximum agent loop iterations.
    uint maxTurns = defaultMaxTurns;
    /// Size cap in KB for tool output sent to the model.
    uint maxOutputKb = defaultMaxOutputBytes / 1024;
    /// Default number of lines returned by file reads.
    long maxOutputLines = defaultMaxReadLines;
    /// Strip leaked thinking markers from answers.
    bool sanitizeThinking;
    /// Skip the response cache even when config enables it.
    bool noCache;
    /// Skip instruction file loading (CLAUDE.md and AGENTS.md).
    bool noInstructions;
    /// Leave auto-memory out of the prompt.
    bool noMemory;
    /// Inject all of MEMORY.md instead of the budgeted pick.
    bool memoryFull;
    /// Skip configured MCP servers entirely.
    bool noMcp;
    /// Connect MCP servers declared in the project config (opt-in: a
    /// cloned repository must not get a command executed by default).
    bool mcpProject;
    /// Replace the default .mbaete/mcp.json lookup with this file.
    string mcpConfig;
    /// Skip skill discovery and the use_skill tool.
    bool noSkills;
    /// Extra skill directories, scanned before the config ones.
    string[] skillsDirs;
    /// Turn off the read-before-write guard on existing files.
    bool noReadGuard;
    /// Mask recognized credential tokens before they reach the provider.
    bool encryptSecrets;
    /// Send them in the clear; this beats every other source.
    bool noEncryptSecrets;
    /// Persistent 256-bit key for the masks, hex-encoded.
    string encryptSecretsKey;
    /// Which command mode the session runs in; see the commands* enums.
    string commands = commandsAll;
    /// Report the version and exit.
    bool versionRequested;
    /// Force ANSI color on stderr even when it is not a TTY.
    bool color;
    /// Disable ANSI color on every stream, whatever the terminal says.
    bool noColor;
    /// Filesystem access mode chosen by --files.
    FilesMode filesMode = FilesMode.sandbox;
    /// Extra directories granted read/write access.
    string[] addDirs;
    /// Extra directories granted read-only access.
    string[] addDirRo;
    /// Task text left over after the flags; empty when running interactively.
    string[] positional;
}

/++
Parse the command line. Throws CliError on unknown flags or bad values;
getopt itself reports unknown options, so only the --files vocabulary
needs a custom message.
+/
CliOptions parseCli(string[] args)
{
    CliOptions opts;
    string filesRaw = "some";
    auto rest = args.dup;
    try
    {
        getopt(rest,
            "h|help", "show this help message and exit", &opts.helpRequested,
            "v|version", "show the version and exit", &opts.versionRequested,
            "color", "force ANSI color on stderr even when it is not a TTY",
            &opts.color,
            "no-color", "disable ANSI color on every stream", &opts.noColor,
            "model", "model identifier (overrides env and config)", &opts.model,
            "base-url", "server base URL (overrides config)", &opts.baseUrl,
            "api-key", "API key for the provider (overrides env and config)",
            &opts.apiKey,
            "temperature", "sampling temperature (overrides config)",
            &opts.temperature,
            "profile", "select a named LLM profile from config ([profiles.NAME])",
            &opts.profile,
            "list-profiles", "print available profiles and exit",
            &opts.listProfiles,
            "max-turns", "maximum agent loop iterations", &opts.maxTurns,
            "sanitize-thinking", "strip leaked thinking markers from answers",
            &opts.sanitizeThinking,
            "no-cache", "skip the SQLite response cache", &opts.noCache,
            "no-instructions", "skip instruction files (CLAUDE.md and AGENTS.md)",
            &opts.noInstructions,
            "no-memory", "Don't load auto-memory from .mbaete/memory/.", &opts.noMemory,
            "memory-full", "Inject all of MEMORY.md into the prompt (skip budgeted "
                ~ "retrieval)", &opts.memoryFull,
            "no-mcp", "skip configured MCP servers", &opts.noMcp,
            "mcp-project", "connect MCP servers declared in the project config",
            &opts.mcpProject,
            "mcp-config", "path to an MCP JSON config file (replaces the "
                ~ ".mbaete/mcp.json lookup)", &opts.mcpConfig,
            "no-skills", "skip skill discovery and the use_skill tool", &opts.noSkills,
            "skills-dir", "extra skills directory (repeatable)", &opts.skillsDirs,
            "no-read-guard", "allow overwriting files that were never read",
            &opts.noReadGuard,
            "encrypt-secrets", "mask credential tokens before they reach the provider",
            &opts.encryptSecrets,
            "no-encrypt-secrets", "send credential tokens to the provider in the clear",
            &opts.noEncryptSecrets,
            "encrypt-secrets-key", "persistent 256-bit key for the masks (hex)",
            &opts.encryptSecretsKey,
            "commands", "command execution: all, none, or a comma-separated "
                ~ "whitelist", &opts.commands,
            "max-output-kb", "size cap in KB for tool output sent to the model",
            &opts.maxOutputKb,
            "max-output-lines", "default number of lines returned by file reads",
            &opts.maxOutputLines,
            "files", "filesystem access: none, some or all", &filesRaw,
            "add-dir", "grant read/write access to an extra directory (repeatable)",
            &opts.addDirs,
            "add-dir-ro", "grant read-only access to an extra directory (repeatable)",
            &opts.addDirRo,
            "repl", "start an interactive session (the default)", &opts.repl,
            "oneshot-commands", "Allow / and ! command dispatch in one-shot mode.",
            &opts.oneshotCommands);
    }
    catch (GetOptException e)
        throw new CliError(e.msg);
    // Numeric options convert through std.conv: a bad value is a usage
    // error, not a crash with a stack trace.
    catch (ConvException e)
        throw new CliError(e.msg);

    // argparse refuses the pair and names the flag that came second first.
    if (opts.color && opts.noColor)
    {
        size_t colorAt = size_t.max, noColorAt = size_t.max;
        foreach (i, arg; args[1 .. $])
        {
            if (arg == "--color" && colorAt == size_t.max)
                colorAt = i;
            else if (arg == "--no-color" && noColorAt == size_t.max)
                noColorAt = i;
        }
        const later = colorAt < noColorAt ? "--no-color" : "--color";
        const earlier = colorAt < noColorAt ? "--color" : "--no-color";
        throw new CliError(format("argument %s: not allowed with argument %s",
            later, earlier));
    }
    if (opts.commands == commandsAsk)
        throw new CliError("--commands ask is not supported; use all, none, "
            ~ "or a comma-separated whitelist");
    opts.filesMode = filesModeOf(filesRaw);
    if (opts.maxOutputLines < 0)
        throw new CliError("--max-output-lines must not be negative");
    opts.positional = rest[1 .. $];
    return opts;
}

/// Pick the task from the input surface: a positional beats piped stdin;
/// --repl forces the interactive session; otherwise piped stdin is the task.
/// Returns null for interactive, empty for a piped stream with nothing in it.
string taskFromInput(const(string)[] positional, const(string) piped, bool forceRepl)
{
    if (positional.length)
        return join(positional, " ").strip;
    if (forceRepl || piped is null)
        return null;
    return piped.strip;
}

/// Map the --files vocabulary onto the tool sandbox modes.
private FilesMode filesModeOf(const(string) raw)
{
    switch (raw)
    {
    case "all":
        return FilesMode.unrestricted;
    case "some":
        return FilesMode.sandbox;
    case "none":
        return FilesMode.runtime;
    default:
        throw new CliError(format("--files must be one of none, some, all (got '%s')", raw));
    }
}

/// The -h text: only the flags this build honours.
enum helpText = `usage: mbaete [options] [task]
       mbaete [options] < task.md

A CLI coding agent with tool-calling and sandboxed file access.
Pass a task as a positional argument, pipe it on stdin, or omit it on
a terminal to start an interactive session. Task mode sends progress to
stderr and prints only the final answer on stdout.

General:
  -h, --help              show this help message and exit
  -v, --version           show the version and exit

Modes:
  --repl                  start an interactive session (the default)
  --oneshot-commands      Allow / and ! command dispatch in one-shot mode.

Provider and model:
  --model MODEL           model identifier (overrides env and config)
  --base-url BASE_URL     server base URL (overrides config)
  --api-key API_KEY       API key for the provider (overrides env and config)
  --temperature N         sampling temperature (overrides config)
  --profile NAME          Select a named LLM profile from config (defined in
                          [profiles.NAME]).

Secrets:
  --encrypt-secrets       mask credential tokens before they reach the
                          provider; a fake keeps the token's shape
  --no-encrypt-secrets    send them in the clear, whatever the config says
  --encrypt-secrets-key HEX
                          persistent 256-bit key for the masks (default:
                          a fresh random key per run); implies
                          --encrypt-secrets

Agent:
  --max-turns N           maximum agent loop iterations (default: 200)
  --sanitize-thinking     strip leaked thinking markers from answers
  --no-cache               skip the SQLite response cache
  --no-instructions        skip instruction files (CLAUDE.md and AGENTS.md)
  --no-memory             Don't load auto-memory from .mbaete/memory/.
  --memory-full           Inject all of MEMORY.md into the prompt (skip
                          budgeted retrieval).
  --no-mcp                skip configured MCP servers
  --mcp-project           connect MCP servers declared in the project config
  --mcp-config FILE       path to an MCP JSON config file (replaces the
                          .mbaete/mcp.json lookup)
  --no-skills             skip skill discovery and the use_skill tool
  --skills-dir DIR        extra skills directory (repeatable)
  --no-read-guard         allow overwriting files that were never read
  --commands MODE         command execution: all (default), none, or a
                          comma-separated whitelist of command names

Tool output:
  --max-output-kb N       size cap in KB for tool output sent to the model
                          (default: 50)
  --max-output-lines N    default number of lines returned by file reads
                          (default: 2000)

Filesystem:
  --files {none,some,all} filesystem access: "some" (default, workspace only),
                          "all" (unrestricted), "none" (.mbaete/ only)
  --add-dir DIR           grant read/write access to an extra directory
                          (repeatable)
  --add-dir-ro DIR        grant read-only access to an extra directory
                          (repeatable)

Output and setup:
  --color                 Force ANSI color even when stderr is not a TTY.
  --no-color              Disable ANSI color even when stderr is a TTY.
  --list-profiles         Print available profiles and exit.

Management commands:
  mbaete skills add [--global] <name-or-URL>   install skills from a git URL or the library
  mbaete skills delete [--global] <name>       remove an installed skill
  mbaete skills list [--library]               list installed or staged skills
  (run 'mbaete skills' for the full skills help)
`;

version (unittest)
{
    import std.algorithm : canFind;
    import std.math : isNaN;

    @("cli defaults match the documented defaults")
    unittest
    {
        const o = parseCli(["mbaete"]);
        assert(!o.helpRequested);
        assert(o.filesMode == FilesMode.sandbox);
        assert(o.maxTurns == defaultMaxTurns);
        assert(o.maxOutputKb == defaultMaxOutputBytes / 1024);
        assert(o.maxOutputLines == defaultMaxReadLines);
        assert(o.addDirs.length == 0 && o.addDirRo.length == 0);
        assert(!o.noSkills && o.skillsDirs.length == 0);
        assert(!o.noReadGuard);
        assert(o.positional.length == 0);
        assert(!o.sanitizeThinking);
        assert(!o.noCache);
        assert(isNaN(o.temperature));
    }

    @("cli parses every flag")
    unittest
    {
        const o = parseCli([
            "mbaete", "--files", "all", "--max-output-kb", "10",
            "--max-output-lines", "5", "--max-turns", "7", "--model", "m1",
            "--base-url", "http://x/v1", "--api-key", "k", "--temperature", "0.2",
            "--sanitize-thinking",
            "--add-dir", "/tmp/a", "--add-dir", "/tmp/b", "--add-dir-ro",
            "/tmp/ro"
        ]);
        assert(o.filesMode == FilesMode.unrestricted);
        assert(o.maxOutputKb == 10);
        assert(o.maxOutputLines == 5);
        assert(o.maxTurns == 7);
        assert(o.model == "m1");
        assert(o.baseUrl == "http://x/v1");
        assert(o.apiKey == "k");
        assert(o.temperature == 0.2);
        assert(o.sanitizeThinking);
        assert(o.addDirs == ["/tmp/a", "/tmp/b"]);
        assert(o.addDirRo == ["/tmp/ro"]);
    }

    @("cli maps the no-cache bypass")
    unittest
    {
        assert(parseCli(["m", "--no-cache"]).noCache);
        assert(!parseCli(["m"]).noCache);
    }

    @("cli parses the profile flags")
    unittest
    {
        const o = parseCli(["m", "--profile", "fast", "--list-profiles"]);
        assert(o.profile == "fast");
        assert(o.listProfiles);
        assert(!parseCli(["m"]).listProfiles);
        assert(helpText.canFind("--profile NAME"));
        assert(helpText.canFind("--list-profiles"));
    }

    @("cli maps the files vocabulary")
    unittest
    {
        assert(parseCli(["m", "--files", "none"]).filesMode == FilesMode.runtime);
        assert(parseCli(["m", "--files", "some"]).filesMode == FilesMode.sandbox);
        assert(parseCli(["m", "--files", "all"]).filesMode == FilesMode.unrestricted);
    }

    @("cli maps the command vocabulary")
    unittest
    {
        assert(parseCli(["m"]).commands == commandsAll);
        assert(parseCli(["m", "--commands", "all"]).commands == commandsAll);
        assert(parseCli(["m", "--commands", "none"]).commands == commandsNone);
        assert(parseCli(["m", "--commands", "git,ls"]).commands == "git,ls");
        assert(helpText.canFind("--commands MODE"));
        try
        {
            cast(void) parseCli(["m", "--commands", "ask"]);
            assert(false, "expected CliError for ask");
        }
        catch (CliError)
        {
        }
    }

    @("the color flags parse and refuse each other")
    unittest
    {
        assert(parseCli(["mbaete", "--color"]).color);
        assert(!parseCli(["mbaete", "--color"]).noColor);
        assert(parseCli(["mbaete", "--no-color"]).noColor);
        assert(!parseCli(["mbaete"]).color && !parseCli(["mbaete"]).noColor);
        assert(helpText.canFind("--color") && helpText.canFind("--no-color"));
        foreach (args; [["mbaete", "--color", "--no-color"],
                ["mbaete", "--no-color", "--color"]])
        {
            try
            {
                cast(void) parseCli(args);
                assert(false, "expected CliError for " ~ args[1]);
            }
            catch (const CliError e)
            {
                const later = args[1] == "--color" ? "--no-color" : "--color";
                const earlier = args[1] == "--color" ? "--color" : "--no-color";
                assert(e.msg == format(
                    "argument %s: not allowed with argument %s", later, earlier));
            }
        }
    }

    @("cli rejects unknown flags and bad values")
    unittest
    {
        foreach (args; [
                ["mbaete", "--frobnicate"], ["mbaete", "--files", "somefiles"],
                ["mbaete", "--max-output-lines", "-1"],
                ["mbaete", "--temperature", "warm"]
            ])
        {
            try
            {
                cast(void) parseCli(args);
                assert(false, "expected CliError for " ~ args[1]);
            }
            catch (CliError)
            {
            }
        }
    }

    @("cli maps the skill flags")
    unittest
    {
        assert(parseCli(["m", "--no-skills"]).noSkills);
        assert(!parseCli(["m"]).noSkills);
        const o = parseCli(["m", "--skills-dir", "/a", "--skills-dir", "/b"]);
        assert(o.skillsDirs == ["/a", "/b"]);
        assert(helpText.canFind("--no-skills") && helpText.canFind("--skills-dir DIR"));
    }

    @("cli maps the oneshot commands flag")
    unittest
    {
        assert(parseCli(["m", "--oneshot-commands"]).oneshotCommands);
        assert(!parseCli(["m"]).oneshotCommands);
        assert(helpText.canFind("--oneshot-commands"));
    }

    @("cli maps the read guard flag")
    unittest
    {
        assert(parseCli(["m", "--no-read-guard"]).noReadGuard);
        assert(!parseCli(["m"]).noReadGuard);
        assert(helpText.canFind("--no-read-guard"));
    }

    @("cli maps the memory flags")
    unittest
    {
        assert(parseCli(["m", "--no-memory"]).noMemory);
        assert(!parseCli(["m"]).noMemory);
        assert(parseCli(["m", "--memory-full"]).memoryFull);
        assert(!parseCli(["m"]).memoryFull);
        assert(helpText.canFind("--no-memory") && helpText.canFind("--memory-full"));
    }

    @("the secrets flags are documented")
    unittest
    {
        assert(helpText.canFind("--encrypt-secrets"));
        assert(helpText.canFind("--no-encrypt-secrets"));
        assert(helpText.canFind("--encrypt-secrets-key HEX"));
    }

    @("cli maps the mcp flags")
    unittest
    {
        assert(parseCli(["m", "--no-mcp"]).noMcp);
        assert(!parseCli(["m"]).noMcp);
        assert(parseCli(["m", "--mcp-project"]).mcpProject);
        assert(!parseCli(["m"]).mcpProject);
        assert(parseCli(["m", "--mcp-config", "x.json"]).mcpConfig == "x.json");
        assert(!parseCli(["m"]).mcpConfig.length);
        assert(helpText.canFind("--no-mcp") && helpText.canFind("--mcp-project")
                && helpText.canFind("--mcp-config FILE"));
    }

    @("task input: positional wins, --repl forces interactive")
    unittest
    {
        assert(taskFromInput(["fix", "the bug"], "piped", false) == "fix the bug");
        assert(taskFromInput([], "  piped task  ", false) == "piped task");
        assert(taskFromInput([], "piped", true) is null);
        assert(taskFromInput([], null, false) is null);
        assert(taskFromInput([], "\n", false) == "");

        const repl = parseCli(["m", "--repl"]);
        assert(repl.repl && !repl.helpRequested);
        const help = parseCli(["m", "--help"]);
        assert(help.helpRequested && !help.repl);
    }

    @("cli keeps positionals and answers -h")
    unittest
    {
        const o = parseCli(["mbaete", "fix the bug"]);
        assert(o.positional == ["fix the bug"]);
        const h = parseCli(["mbaete", "-h"]);
        assert(h.helpRequested);
        assert(helpText.canFind("--files {none,some,all}"));
        assert(helpText.canFind("--temperature N"));
        assert(helpText.canFind("--sanitize-thinking"));
        assert(helpText.canFind("mbaete skills add"));
        assert(parseCli(["mbaete", "-v"]).versionRequested);
        assert(parseCli(["mbaete", "--version"]).versionRequested);
        assert(parseCli(["mbaete", "--no-instructions"]).noInstructions);
        assert(helpText.canFind("--version"));
    }

    @("versionString matches dub.json")
    unittest
    {
        import std.file : readText;
        import std.json : parseJSON;
        const dub = parseJSON(readText("dub.json"));
        assert(dub["version"].str == versionString);
    }
}
