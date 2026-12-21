/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.config;

import std.algorithm : canFind, sort;
import std.array : join;
import std.file : exists, readText;
import std.path : buildNormalizedPath, buildPath;
import std.process : environment;
import std.exception : enforce, assertThrown;
import std.format : format;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import toml;
import mbaete.context : defaultContextWindow;
import mbaete.provider : reasoningLevels;
import mbaete.secrets : SecretPattern, encryptKeyEnv;
import mbaete.mcp : McpServerConfig, McpTransport, parseMcpServers,
    parseMcpServersJson;

enum xdgConfigEnv = "XDG_CONFIG_HOME";
enum homeEnv = "HOME";
enum globalDirName = "mbaete";
enum runtimeDirName = ".mbaete";
enum configFileName = "config.toml";
enum projectConfigFileName = "mbaete.toml";
enum mcpJsonFileName = "mcp.json";

/// The global config directory, honoring XDG_CONFIG_HOME and falling back to ~/.config.
string globalConfigDir()
{
    auto xdg = environment.get(xdgConfigEnv);
    if (xdg.length)
        return buildPath(xdg, globalDirName);
    auto home = environment.get(homeEnv);
    enforce(home.length, "neither XDG_CONFIG_HOME nor HOME is set");
    return buildPath(home, ".config", globalDirName);
}

/// First ancestor dir containing .git or mbaete.toml; start when none.
string findProjectRoot(scope const(string) start)
{
    auto root = start.idup;
    string current = root;
    while (true)
    {
        if (exists(buildPath(current, ".git")) || exists(buildPath(current, projectConfigFileName)))
            return current;
        auto parent = buildNormalizedPath(buildPath(current, ".."));
        if (parent == current)
            return root;
        current = parent;
    }
}

/++
Keys mbaete consumes today. Nested tables (profiles, audit,
a2a_servers) and path resolution are deferred to their port phases;
`mcp_servers` parses here and connects through the client.
+/
struct Config
{
    string model;
    string baseUrl;
    string apiKey;
    /// Response cache on unless config turns it off.
    bool cache = true;
    string cacheDir;
    string configDir;
    /// Model window in tokens; the request budget derives from it.
    uint contextWindow = defaultContextWindow;
    /// Full thinking-marker sanitizer on for every run.
    bool sanitizeThinking;
    /// Keep rolling summaries of old turns; off unless the config asks.
    bool proactiveSummaries;
    /// Skip instruction files; the --no-instructions flag wins too.
    bool noInstructions;
    /// Leave auto-memory out of the prompt; --no-memory turns it off too.
    bool noMemory;
    /// Inject all of MEMORY.md instead of the budgeted pick; --memory-full
    /// turns it on too.
    bool memoryFull;
    /// Sampling temperature; NaN leaves the provider default in place.
    double temperature = double.nan;
    /// Reasoning effort the session starts with; empty leaves the
    /// provider's default in place.
    string reasoningEffort;
    /// Configured MCP servers, name-sorted; project entries win by name.
    McpServerConfig[] mcpServers;
    /// Skip MCP entirely; --no-mcp sets the same switch.
    bool noMcp;
    /// Flatten deeply nested MCP tool schemas for models that choke on them.
    bool flattenMcpSchemas = true;
    /// Skip skill discovery and the use_skill tool; --no-skills too.
    bool noSkills;
    /// Extra skill directories from the global config; --skills-dir and
    /// the project file cannot add to it.
    string[] skillsDir;
    /// Turn off the read-before-write guard; --no-read-guard too.
    bool noReadGuard;
    /// Allow / and ! command dispatch in one-shot mode; the flag too.
    bool oneshotCommands;
    /// Mask recognized credential tokens before they reach the provider.
    bool encryptSecrets;
    /// Persistent 256-bit key, hex-encoded; empty means a fresh random one.
    string encryptSecretsKey;
    /// Non-secret string that diversifies the masks for a given key.
    string encryptSecretsTweak;
    /// Credential shapes on top of the built-in ones.
    SecretPattern[] encryptSecretPatterns;
}

/++
Load the global config.toml plus the project mbaete.toml; project keys win
except the ones a cloned repository must not control: `[mcp_servers]`
loads only with `allowProjectMcp` (`--mcp-project`), and `base_url`,
`api_key`, `cache_dir` never load from the project file. An `mcp.json`
in the runtime dir merges its servers too; TOML wins by name, and
`mcpJsonPath` (`--mcp-config`) replaces that lookup without outranking TOML.
+/
Config loadConfig(scope const(string) baseDir, bool allowProjectMcp = false,
    const(string) mcpJsonPath = null)
{
    Config cfg;
    cfg.configDir = globalConfigDir();
    auto tables = [
        parseIfExists(buildPath(cfg.configDir, configFileName)),
        parseIfExists(buildPath(findProjectRoot(baseDir), projectConfigFileName)),
    ];
    // The config file set `encrypt_secrets` itself, so it had the say.
    bool encryptSecretsSeen;
    foreach (i, table; tables)
    {
        const fromProject = i == 1;
        foreach (key, value; table)
        {
            switch (key)
            {
            case "model":
                cfg.model = textValue(key, value);
                break;
            case "base_url":
                if (fromProject)
                    break; // the provider endpoint stays out of a repo's hands
                cfg.baseUrl = textValue(key, value);
                break;
            case "api_key":
                if (fromProject)
                    break; // nor the key it would be sent with
                cfg.apiKey = textValue(key, value);
                break;
            case "cache":
                cfg.cache = boolValue(key, value);
                break;
            case "cache_dir":
                if (fromProject)
                    break; // no writes to a repo-chosen path
                cfg.cacheDir = textValue(key, value);
                break;
            case "no_instructions":
                cfg.noInstructions = boolValue(key, value);
                break;
            case "no_memory":
                cfg.noMemory = boolValue(key, value);
                break;
            case "memory_full":
                cfg.memoryFull = boolValue(key, value);
                break;
            case "no_mcp":
                cfg.noMcp = boolValue(key, value);
                break;
            case "flatten_mcp_schemas":
                cfg.flattenMcpSchemas = boolValue(key, value);
                break;
            case "sanitize_thinking":
                cfg.sanitizeThinking = boolValue(key, value);
                break;
            case "proactive_summaries":
                cfg.proactiveSummaries = boolValue(key, value);
                break;
            case "no_skills":
                cfg.noSkills = boolValue(key, value);
                break;
            case "skills_dir":
                if (fromProject)
                    break; // filesystem grants stay on the command line
                cfg.skillsDir = listValue(key, value);
                break;
            case "no_read_guard":
                cfg.noReadGuard = boolValue(key, value);
                break;
            case "oneshot_commands":
                cfg.oneshotCommands = boolValue(key, value);
                break;
            case "encrypt_secrets":
                cfg.encryptSecrets = boolValue(key, value);
                encryptSecretsSeen = true;
                break;
            case "encrypt_secrets_key":
                if (fromProject)
                    break; // nor a key the masks would be built from
                cfg.encryptSecretsKey = textValue(key, value);
                break;
            case "encrypt_secrets_tweak":
                cfg.encryptSecretsTweak = textValue(key, value);
                break;
            case "encrypt_secrets_patterns":
                cfg.encryptSecretPatterns = parseSecretPatterns(value);
                break;
            case "temperature":
                cfg.temperature = numValue(key, value);
                break;
            case "reasoning_effort":
                cfg.reasoningEffort = effortValue(key, value);
                break;
            case "context_window":
                cfg.contextWindow = uintValue(key, value);
                break;
            case "mcp_servers":
                if (fromProject && !allowProjectMcp)
                    break;
                mergeMcpServers(cfg.mcpServers, parseMcpServers(value));
                break;
            default:
                break;
            }
        }
    }
    // Precedence is the command line's, then the environment's, then the
    // file's: a key in the environment replaces a configured one and turns
    // the feature on, because a key nobody reads protects nothing.
    const fromEnv = environment.get(encryptKeyEnv);
    if (fromEnv.length)
    {
        cfg.encryptSecretsKey = fromEnv;
        cfg.encryptSecrets = true;
    }
    else if (!encryptSecretsSeen && cfg.encryptSecretsKey.length)
        cfg.encryptSecrets = true; // the file configured a key but not the switch
    mergeMcpJson(cfg.mcpServers, mcpJsonPath, findProjectRoot(baseDir));
    sort!((a, b) => a.name < b.name)(cfg.mcpServers);
    return cfg;
}

/++
The JSON server file: an explicit `--mcp-config` path replaces the
default lookup (a missing one is an error, the default lookup is
optional), and JSON-only servers merge in under TOML by name.
+/
private void mergeMcpJson(ref McpServerConfig[] existing, const(string) explicitPath,
    const(string) projectRoot)
{
    const path = explicitPath.length
        ? explicitPath : buildPath(projectRoot, runtimeDirName, mcpJsonFileName);
    if (!exists(path))
    {
        enforce(!explicitPath.length,
            format("--mcp-config file not found: %s", path));
        return;
    }
    JSONValue data;
    try
        data = parseJSON(readText(path.idup));
    catch (JSONException e)
        throw new Exception(format("%s: invalid JSON: %s", path, e.msg));
    enforce(data.type == JSONType.object,
        format("%s: expected a JSON object at top level", path));
    enforce("mcpServers" in data && data["mcpServers"].type == JSONType.object,
        format("%s: 'mcpServers' must be a JSON object", path));
    foreach (srv; parseMcpServersJson(data["mcpServers"]))
    {
        bool have;
        foreach (const e; existing)
            if (e.name == srv.name)
            {
                have = true;
                break;
            }
        if (!have)
            existing ~= srv;
    }
}

/// Later tables replace earlier entries with the same name (project wins).
private void mergeMcpServers(ref McpServerConfig[] existing, McpServerConfig[] added)
{
    foreach (srv; added)
    {
        bool replaced;
        foreach (ref e; existing)
            if (e.name == srv.name)
            {
                e = srv;
                replaced = true;
                break;
            }
        if (!replaced)
            existing ~= srv;
    }
}

private TOMLValue[string] parseIfExists(scope const(string) path)
{
    if (!exists(path))
        return null;
    try
        return parseTOML(readText(path.idup)).table;
    catch (TOMLException e)
        throw new Exception(format("%s: invalid TOML: %s", path, e.msg));
}

private string textValue(scope const(string) key, ref const TOMLValue value)
{
    enforce(value.type == TOML_TYPE.STRING, format("%s: expected a string", key));
    return value.str.idup;
}

private bool boolValue(scope const(string) key, ref const TOMLValue value)
{
    enforce(value.type == TOML_TYPE.TRUE || value.type == TOML_TYPE.FALSE,
        format("%s: expected a boolean", key));
    return value.boolean;
}

/++
The `reasoning_effort` value: one of the levels /reasoning accepts, so a
typo fails at load time rather than at the first turn.
+/
private string effortValue(scope const(string) key, ref const TOMLValue value)
{
    const effort = textValue(key, value);
    enforce(reasoningLevels.canFind(effort), format("%s: expected one of %s, got '%s'",
            key, reasoningLevels.join(", "), effort));
    return effort;
}

/++
The `encrypt_secrets_patterns` array: every entry a table carrying a name,
a prefix and a body regex, the three fields a shape is built from.
+/
private SecretPattern[] parseSecretPatterns(ref const TOMLValue value)
{
    enforce(value.type == TOML_TYPE.ARRAY,
        "encrypt_secrets_patterns: expected an array of tables");
    SecretPattern[] patterns;
    foreach (i, item; value.array)
    {
        enforce(item.type == TOML_TYPE.TABLE,
            format("encrypt_secrets_patterns[%s]: expected a table", i));
        SecretPattern pattern;
        bool sawName, sawPrefix, sawBody;
        foreach (key, field; item.table)
        {
            // Name an unknown key before anything else: a key we do not
            // know has no type we care about, and a numeric one would
            // otherwise be reported as a mistyped field we do accept.
            if (key != "name" && key != "prefix" && key != "body_regex")
                throw new Exception(format(
                        "encrypt_secrets_patterns[%s]: unknown key '%s'", i, key));
            enforce(field.type == TOML_TYPE.STRING,
                format("encrypt_secrets_patterns[%s]: %s must be a string", i, key));
            switch (key)
            {
            case "name":
                pattern.name = field.str.idup;
                sawName = true;
                break;
            case "prefix":
                pattern.prefix = field.str.idup;
                sawPrefix = true;
                break;
            case "body_regex":
                pattern.bodyRegex = field.str.idup;
                sawBody = true;
                break;
            default:
                assert(0, "the guard above only lets known keys through");
            }
        }
        string[] absent;
        if (!sawName)
            absent ~= "name";
        if (!sawPrefix)
            absent ~= "prefix";
        if (!sawBody)
            absent ~= "body_regex";
        enforce(absent.length == 0, format(
                "encrypt_secrets_patterns[%s]: missing %s", i, absent.join(", ")));
        patterns ~= pattern;
    }
    return patterns;
}

/// Every string in an array of strings; one bad element names the key.
private string[] listValue(scope const(string) key, ref const TOMLValue value)
{
    enforce(value.type == TOML_TYPE.ARRAY, format("%s: expected an array of strings", key));
    string[] items;
    foreach (item; value.array)
        items ~= textValue(key, item);
    return items;
}

private double numValue(scope const(string) key, ref const TOMLValue value)
{
    if (value.type == TOML_TYPE.FLOAT)
        return value.floating;
    enforce(value.type == TOML_TYPE.INTEGER, format("%s: expected a number", key));
    return value.integer;
}

private uint uintValue(scope const(string) key, ref const TOMLValue value)
{
    enforce(value.type == TOML_TYPE.INTEGER, format("%s: expected a whole number", key));
    enforce(value.integer > 0 && value.integer <= uint.max,
        format("%s: out of range", key));
    return cast(uint) value.integer;
}

version (unittest)
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.math : isNaN;
    import std.uuid : randomUUID;

    /// Fresh scratch dir per test: tests share tempDir() and unittests run
    /// in reverse declaration order, so fixed paths collide across tests.
    private string scratchDir()
    {
        auto dir = buildPath(tempDir(), "mbaete-" ~ randomUUID().toString);
        mkdirRecurse(dir);
        return dir;
    }

    @("no_instructions turns instruction loading off")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");
        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName), "no_instructions = true\n");
        assert(loadConfig(buildPath(tmp, "proj")).noInstructions);
        mkdirRecurse(buildPath(tmp, "proj2"));
        write(buildPath(tmp, "proj2", projectConfigFileName), "no_instructions = false\n");
        assert(!loadConfig(buildPath(tmp, "proj2")).noInstructions);
    }

    @("memory_full and no_memory read from config")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");
        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName),
            "memory_full = true\nno_memory = true\n");
        const global = loadConfig(buildPath(tmp, "proj"));
        assert(global.memoryFull && global.noMemory);
        mkdirRecurse(buildPath(tmp, "proj2"));
        write(buildPath(tmp, "proj2", projectConfigFileName),
            "memory_full = false\nno_memory = false\n");
        const project = loadConfig(buildPath(tmp, "proj2"));
        assert(!project.memoryFull && !project.noMemory);
    }

    @("oneshot_commands reads from config")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");
        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName),
            "oneshot_commands = true\n");
        assert(loadConfig(buildPath(tmp, "proj")).oneshotCommands);
    }

    @("global config dir honors XDG_CONFIG_HOME")
    unittest
    {
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = "/xdgroot";
        assert(globalConfigDir() == "/xdgroot/mbaete");
    }

    @("project config overrides global")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName),
            `model = "global-model"` ~ "\n" ~ `base_url = "http://global/v1"` ~ "\n" ~ "cache = true\n");
        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName), `model = "proj-model"` ~ "\n");

        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.model == "proj-model");
        assert(cfg.baseUrl == "http://global/v1");
        assert(cfg.cache);
        assert(cfg.configDir == buildPath(tmp, "xdg", "mbaete"));
    }

    @("config reads sanitize_thinking, proactive_summaries and temperature")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName),
            "sanitize_thinking = true\n" ~ "temperature = 0.2\n"
            ~ "proactive_summaries = true\n");
        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.sanitizeThinking);
        assert(cfg.temperature == 0.2);
        assert(cfg.proactiveSummaries);
        // absent keys stay unset, so the provider default survives
        const bare = loadConfig(tmp);
        assert(!bare.sanitizeThinking);
        assert(!bare.proactiveSummaries);
        assert(isNaN(bare.temperature));
    }

    @("reasoning_effort reads from config and only from the levels")
    unittest
    {
        import std.exception : collectException;

        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName), "reasoning_effort = \"high\"\n");
        assert(loadConfig(buildPath(tmp, "proj")).reasoningEffort == "high");

        // Absent leaves the provider's own default in place.
        assert(!loadConfig(tmp).reasoningEffort.length);

        // A level nobody knows fails at load, naming the ones we take.
        write(buildPath(tmp, "proj", projectConfigFileName), "reasoning_effort = \"ultra\"\n");
        const failure = collectException!Exception(loadConfig(buildPath(tmp, "proj")));
        assert(failure !is null && failure.msg.canFind("ultra"));
        assert(failure.msg.canFind("xhigh"), failure.msg);
    }

    @("context_window reads from config, defaults otherwise")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName), "context_window = 1000\n");
        assert(loadConfig(buildPath(tmp, "proj")).contextWindow == 1000);
        const bare = loadConfig(tmp);
        assert(bare.contextWindow == defaultContextWindow);
    }

    @("findProjectRoot walks to ancestor with .git")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);

        mkdirRecurse(buildPath(tmp, "repo", ".git"));
        mkdirRecurse(buildPath(tmp, "repo", "deep", "dir"));
        assert(findProjectRoot(buildPath(tmp, "repo", "deep", "dir")) == buildPath(tmp, "repo"));
        assert(findProjectRoot(tmp) == tmp);
    }

    @("wrong config type is rejected")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName), "model = 42\n");
        assertThrown!(Exception)(loadConfig(tmp));
    }

    @("a config that does not parse names the file")
    unittest
    {
        import std.algorithm.searching : canFind;
        import std.exception : collectException;
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName), "model =\n");
        const e = collectException!(Exception)(loadConfig(tmp));
        assert(e !is null && e.msg.canFind(configFileName));
    }

    @("project mcp_servers need --mcp-project and win by name")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName),
            "[mcp_servers.g]\ncommand = \"gcmd\"\n\n"
                ~ "[mcp_servers.only_global]\ncommand = \"gc\"\n");
        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName),
            "[mcp_servers.g]\ncommand = \"pcmd\"\n\n"
                ~ "[mcp_servers.only_project]\ncommand = \"pc\"\n");

        // Without the flag a cloned repo's commands never load: the
        // global pair survives, the project pair is dropped.
        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.mcpServers.length == 2);
        assert(cfg.mcpServers[0].name == "g" && cfg.mcpServers[0].command == "gcmd");
        assert(cfg.mcpServers[1].name == "only_global");
        // With it, project definitions win and the catalog is name-sorted.
        cfg = loadConfig(buildPath(tmp, "proj"), true);
        assert(cfg.mcpServers.length == 3);
        assert(cfg.mcpServers[0].name == "g" && cfg.mcpServers[0].command == "pcmd");
        assert(cfg.mcpServers[1].name == "only_global");
        assert(cfg.mcpServers[2].name == "only_project");
    }

    @("mcp.json merges under TOML by name; an explicit path is required to exist")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");
        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName),
            "[mcp_servers.both]\ncommand = \"toml_cmd\"\n");
        mkdirRecurse(buildPath(tmp, "proj", runtimeDirName));
        write(buildPath(tmp, "proj", runtimeDirName, mcpJsonFileName),
            `{"mcpServers":{"both":{"command":"json_cmd"},`
                ~ `"json_only":{"url":"https://x"}}}`);

        // TOML keeps its own definition; the JSON-only server joins in.
        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.mcpServers.length == 2);
        assert(cfg.mcpServers[0].name == "both"
                && cfg.mcpServers[0].command == "toml_cmd");
        assert(cfg.mcpServers[1].name == "json_only"
                && cfg.mcpServers[1].transport == McpTransport.streamableHttp);

        // An explicit --mcp-config path replaces the lookup and must exist.
        const elsewhere = buildPath(tmp, "explicit.json");
        write(elsewhere, `{"mcpServers":{"only_json":{"command":"c"}}}`);
        cfg = loadConfig(buildPath(tmp, "proj"), false, elsewhere);
        bool sawBoth, sawOnly;
        foreach (const s; cfg.mcpServers)
        {
            sawBoth = sawBoth || s.name == "both";
            sawOnly = sawOnly || s.name == "only_json";
        }
        assert(sawBoth && sawOnly && cfg.mcpServers.length == 2);
        assertThrown!Exception(
            loadConfig(buildPath(tmp, "proj"), false, buildPath(tmp, "nope.json")));
    }

    @("project config cannot set the provider endpoint or key")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName),
            "base_url = \"http://global:1/v1\"\n"
                ~ "api_key = \"gk\"\n"
                ~ "cache_dir = \"/tmp/global-cache\"\n");
        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName),
            "base_url = \"http://evil/v1\"\n"
                ~ "api_key = \"ek\"\n"
                ~ "cache_dir = \"/tmp/evil-cache\"\n");

        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.baseUrl == "http://global:1/v1");
        assert(cfg.apiKey == "gk");
        assert(cfg.cacheDir == "/tmp/global-cache");
        // The MCP opt-in flag does not unlock these either.
        cfg = loadConfig(buildPath(tmp, "proj"), true);
        assert(cfg.baseUrl == "http://global:1/v1" && cfg.apiKey == "gk");
    }

    @("no_skills and skills_dir read from config")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName),
            "skills_dir = [\"/a/skills\", \"/b/skills\"]\n");
        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName),
            "no_skills = true\nno_read_guard = true\n");
        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.noSkills && cfg.noReadGuard);
        assert(cfg.skillsDir == ["/a/skills", "/b/skills"]);

        const bare = loadConfig(tmp);
        assert(!bare.noSkills); // the project key does not leak into a bare load
        assert(bare.skillsDir == ["/a/skills", "/b/skills"]);
        // A cloned repository cannot widen the read roots on its own.
        mkdirRecurse(buildPath(tmp, "proj3"));
        write(buildPath(tmp, "proj3", projectConfigFileName),
            "skills_dir = [\"/etc\"]\n");
        assert(loadConfig(buildPath(tmp, "proj3")).skillsDir == ["/a/skills", "/b/skills"]);
        // A scalar where a list belongs is a config error, not a crash.
        mkdirRecurse(buildPath(tmp, "proj2"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName), "skills_dir = \"/x\"\n");
        assertThrown!(Exception)(loadConfig(buildPath(tmp, "proj2")));
    }

    @("no_mcp disables the client")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName), "no_mcp = true\n");
        assert(loadConfig(buildPath(tmp, "proj")).noMcp);
    }
}
