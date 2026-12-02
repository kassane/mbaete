module mbaete.config;

import std.algorithm : sort;
import std.file : exists, readText;
import std.path : buildNormalizedPath, buildPath;
import std.process : environment;
import std.exception : enforce, assertThrown;
import std.format : format;
import toml;
import mbaete.context : defaultContextWindow;
import mbaete.mcp : McpServerConfig, parseMcpServers;

enum xdgConfigEnv = "XDG_CONFIG_HOME";
enum homeEnv = "HOME";
enum globalDirName = "mbaete";
enum runtimeDirName = ".mbaete";
enum configFileName = "config.toml";
enum projectConfigFileName = "mbaete.toml";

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
    /// Skip instruction files; the --no-instructions flag wins too.
    bool noInstructions;
    /// Sampling temperature; NaN leaves the provider default in place.
    double temperature = double.nan;
    /// Configured MCP servers, name-sorted; project entries win by name.
    McpServerConfig[] mcpServers;
    /// Skip MCP entirely; --no-mcp sets the same switch.
    bool noMcp;
}

/++
Load the global config.toml plus the project mbaete.toml; project keys win
except the ones a cloned repository must not control: `[mcp_servers]`
loads only with `allowProjectMcp` (`--mcp-project`), and `base_url`,
`api_key`, `cache_dir` never load from the project file.
+/
Config loadConfig(scope const(string) baseDir, bool allowProjectMcp = false)
{
    Config cfg;
    cfg.configDir = globalConfigDir();
    auto tables = [
        parseIfExists(buildPath(cfg.configDir, configFileName)),
        parseIfExists(buildPath(findProjectRoot(baseDir), projectConfigFileName)),
    ];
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
            case "no_mcp":
                cfg.noMcp = boolValue(key, value);
                break;
            case "sanitize_thinking":
                cfg.sanitizeThinking = boolValue(key, value);
                break;
            case "temperature":
                cfg.temperature = numValue(key, value);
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
    sort!((a, b) => a.name < b.name)(cfg.mcpServers);
    return cfg;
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
    return parseTOML(readText(path.idup)).table;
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
        scope (exit) rmdirRecurse(tmp);
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");
        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        write(buildPath(tmp, "xdg", "mbaete", configFileName), "no_instructions = true\n");
        assert(loadConfig(buildPath(tmp, "proj")).noInstructions);
        mkdirRecurse(buildPath(tmp, "proj2"));
        write(buildPath(tmp, "proj2", projectConfigFileName), "no_instructions = false\n");
        assert(!loadConfig(buildPath(tmp, "proj2")).noInstructions);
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

    @("config reads sanitize_thinking and temperature")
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
            "sanitize_thinking = true\n" ~ "temperature = 0.2\n");
        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.sanitizeThinking);
        assert(cfg.temperature == 0.2);
        // absent keys stay unset, so the provider default survives
        const bare = loadConfig(tmp);
        assert(!bare.sanitizeThinking);
        assert(isNaN(bare.temperature));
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
