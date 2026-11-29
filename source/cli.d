module mbaete.cli;

import std.getopt : getopt, GetOptException;
import std.format : format;

import mbaete.tools : FilesMode, defaultMaxOutputBytes, defaultMaxReadLines;

/// Default agent loop cap, the REPL value of --max-turns.
enum defaultMaxTurns = 200;

/// Bad command line: main prints the message and exits 1.
class CliError : Exception
{
    this(string msg)
    {
        super(msg);
    }
}

/// Everything the flags can override; empty strings mean "keep env/config".
struct CliOptions
{
    bool helpRequested;
    string model;
    string baseUrl;
    string apiKey;
    uint maxTurns = defaultMaxTurns;
    uint maxOutputKb = defaultMaxOutputBytes / 1024;
    long maxOutputLines = defaultMaxReadLines;
    FilesMode filesMode = FilesMode.sandbox;
    string[] addDirs;
    string[] addDirRo;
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
            "model", "model identifier (overrides env and config)", &opts.model,
            "base-url", "server base URL (overrides config)", &opts.baseUrl,
            "api-key", "API key for the provider (overrides env and config)",
            &opts.apiKey,
            "max-turns", "maximum agent loop iterations", &opts.maxTurns,
            "max-output-kb", "size cap in KB for tool output sent to the model",
            &opts.maxOutputKb,
            "max-output-lines", "default number of lines returned by file reads",
            &opts.maxOutputLines,
            "files", "filesystem access: none, some or all", &filesRaw,
            "add-dir", "grant read/write access to an extra directory (repeatable)",
            &opts.addDirs,
            "add-dir-ro", "grant read-only access to an extra directory (repeatable)",
            &opts.addDirRo,
            "repl", "start an interactive session (the default)", &opts.helpRequested);
    }
    catch (GetOptException e)
        throw new CliError(e.msg);

    opts.filesMode = filesModeOf(filesRaw);
    if (opts.maxOutputLines < 0)
        throw new CliError("--max-output-lines must not be negative");
    opts.positional = rest[1 .. $];
    return opts;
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
enum helpText = `usage: mbaete [options]

A CLI coding agent with tool-calling and sandboxed file access.

General:
  -h, --help              show this help message and exit

Modes:
  --repl                  start an interactive session (the default)

Provider and model:
  --model MODEL           model identifier (overrides env and config)
  --base-url BASE_URL     server base URL (overrides config)
  --api-key API_KEY       API key for the provider (overrides env and config)

Agent:
  --max-turns N           maximum agent loop iterations (default: 200)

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
`;

version (unittest)
{
    import std.algorithm : canFind;

    @("cli defaults match the documented defaults")
    unittest
    {
        auto o = parseCli(["mbaete"]);
        assert(!o.helpRequested);
        assert(o.filesMode == FilesMode.sandbox);
        assert(o.maxTurns == defaultMaxTurns);
        assert(o.maxOutputKb == defaultMaxOutputBytes / 1024);
        assert(o.maxOutputLines == defaultMaxReadLines);
        assert(o.addDirs.length == 0 && o.addDirRo.length == 0);
        assert(o.positional.length == 0);
    }

    @("cli parses every flag")
    unittest
    {
        auto o = parseCli(["mbaete", "--files", "all", "--max-output-kb", "10",
            "--max-output-lines", "5", "--max-turns", "7", "--model", "m1",
            "--base-url", "http://x/v1", "--api-key", "k",
            "--add-dir", "/tmp/a", "--add-dir", "/tmp/b", "--add-dir-ro", "/tmp/ro"]);
        assert(o.filesMode == FilesMode.unrestricted);
        assert(o.maxOutputKb == 10);
        assert(o.maxOutputLines == 5);
        assert(o.maxTurns == 7);
        assert(o.model == "m1");
        assert(o.baseUrl == "http://x/v1");
        assert(o.apiKey == "k");
        assert(o.addDirs == ["/tmp/a", "/tmp/b"]);
        assert(o.addDirRo == ["/tmp/ro"]);
    }

    @("cli maps the files vocabulary")
    unittest
    {
        assert(parseCli(["m", "--files", "none"]).filesMode == FilesMode.runtime);
        assert(parseCli(["m", "--files", "some"]).filesMode == FilesMode.sandbox);
        assert(parseCli(["m", "--files", "all"]).filesMode == FilesMode.unrestricted);
    }

    @("cli rejects unknown flags and bad values")
    unittest
    {
        foreach (args; [["mbaete", "--frobnicate"], ["mbaete", "--files", "somefiles"],
                ["mbaete", "--max-output-lines", "-1"]])
        {
            try
            {
                parseCli(args);
                assert(false, "expected CliError for " ~ args[1]);
            }
            catch (CliError)
            {
            }
        }
    }

    @("cli keeps positionals and answers -h")
    unittest
    {
        auto o = parseCli(["mbaete", "fix the bug"]);
        assert(o.positional == ["fix the bug"]);
        auto h = parseCli(["mbaete", "-h"]);
        assert(h.helpRequested);
        assert(helpText.canFind("--files {none,some,all}"));
    }
}
