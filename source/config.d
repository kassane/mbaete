/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.config;

import std.algorithm : canFind, sort;
import std.array : join;
import std.file : exists, readText;
import std.math : isNaN;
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

/// Env var holding the XDG config directory.
enum xdgConfigEnv = "XDG_CONFIG_HOME";
/// Env var holding the home directory.
enum homeEnv = "HOME";
/// Directory name under the config dir.
enum globalDirName = "mbaete";
/// Project-local runtime directory name.
enum runtimeDirName = ".mbaete";
/// Global config file name.
enum configFileName = "config.toml";
/// Project config file name.
enum projectConfigFileName = "mbaete.toml";
/// MCP servers file name under the runtime dir.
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
        const parent = buildNormalizedPath(buildPath(current, ".."));
        if (parent == current)
            return root;
        current = parent;
    }
}

/++
One `[profiles.NAME]` table: the keys this port has a setting for,
kept only where they can be applied. The remaining allowed keys
validate and ride along, since the port has no `top_p`, `seed` or
`show_thinking` to put them in.
+/
struct Profile
{
    string provider; /// shown in the listing; the port dispatches no providers
    string model; /// the table's model id
    string baseUrl; /// the table's endpoint; a project file cannot set it
    string apiKey; /// the table's key; a project file cannot set it either
    uint contextWindow; /// 0 = the table does not set one
    double temperature = double.nan; /// NaN = the table does not set one
    string reasoningEffort; /// empty = the table does not set one
    bool sanitizeSet; /// whether the table carries sanitize_thinking at all
    bool sanitizeThinking; /// the value it carries when it does
}

/++
The LLM keys a profile overlays, snapshotted so a switch starts from
the config's own values instead of whatever the last profile set.
+/
struct LlmSnapshot
{
    string model; /// the model id in force
    string baseUrl; /// the endpoint in force
    string apiKey; /// the key in force
    string reasoningEffort; /// the effort in force; empty sends none
    uint contextWindow = defaultContextWindow; /// the window the budget sizes from
    double temperature = double.nan; /// NaN leaves the provider default
    bool sanitizeThinking; /// the full sanitizer's switch
}

/++
Keys mbaete consumes today. Nested tables (audit, a2a_servers) and
path resolution are deferred to their port phases; `mcp_servers`
parses here and connects through the client, and `[profiles.*]`
parses, validates and overlays onto the LLM keys below.
+/
struct Config
{
    /// Model id the session starts with.
    string model;
    /// Endpoint the provider requests go to.
    string baseUrl;
    /// API key sent to the endpoint.
    string apiKey;
    /// The profile config selects when no flag does; "" means none.
    string activeProfile;
    /// Which layer set `active_profile`, for the listing's marker.
    string activeProfileSource;
    /// `[profiles.NAME]` tables by name, project keys merged over global.
    Profile[string] profiles;
    /// Response cache on unless config turns it off.
    bool cache = true;
    /// Where the response cache lives.
    string cacheDir;
    /// Where the global config lives.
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
    const paths = [
        buildPath(cfg.configDir, configFileName),
        buildPath(findProjectRoot(baseDir), projectConfigFileName),
    ];
    auto tables = [parseIfExists(paths[0]), parseIfExists(paths[1])];
    // The config file set `encrypt_secrets` itself, so it had the say.
    bool encryptSecretsSeen;
    foreach (i, table; tables)
    {
        const fromProject = i == 1;
        const source = paths[i];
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
            case "profiles":
                mergeProfiles(cfg.profiles, value, source, fromProject);
                break;
            case "active_profile":
                enforce(value.type == TOML_TYPE.STRING,
                    format("%s: 'active_profile' must be a string, got %s",
                        source, tomlTypeName(value.type)));
                cfg.activeProfile = value.str.idup;
                cfg.activeProfileSource = fromProject
                    ? profileProjectSource : profileGlobalSource;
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

/// Every key a profile may carry, in the reference's allowed set.
private immutable string[] profileKeyList = [
    "description", "provider", "model", "api_key", "user_agent",
    "base_url", "aws_profile", "project", "location",
    "max_output_tokens", "max_context_tokens", "temperature", "top_p",
    "seed", "extra_body", "reasoning_effort", "sanitize_thinking",
    "show_thinking",
];

/// The layer `--profile` picks a profile from, for the listing's marker.
enum profileCliSource = "via --profile";
/// The layer the project file's `active_profile` picks.
enum profileProjectSource = "via project config";
/// The layer the global file's `active_profile` picks.
enum profileGlobalSource = "via global config";

/// The allowed set, sorted the way the reference's error lists it.
private string profileKeysAllowed()
{
    auto keys = profileKeyList.dup;
    sort(keys);
    return keys.join(", ");
}

/// What a profile key's type must be, by the name it answers to.
private string profileExpectedType(scope const(string) key)
{
    switch (key)
    {
    case "max_output_tokens", "max_context_tokens", "seed":
        return "int";
    case "temperature", "top_p":
        return "int or float";
    case "sanitize_thinking", "show_thinking":
        return "bool";
    case "extra_body":
        return "dict";
    default:
        return "str";
    }
}

/// The Python-side type name a TOML value reports as.
private string tomlTypeName(const TOML_TYPE type)
{
    final switch (type)
    {
    case TOML_TYPE.STRING:
        return "str";
    case TOML_TYPE.INTEGER:
        return "int";
    case TOML_TYPE.FLOAT:
        return "float";
    case TOML_TYPE.TRUE:
    case TOML_TYPE.FALSE:
        return "bool";
    case TOML_TYPE.ARRAY:
        return "list";
    case TOML_TYPE.TABLE:
        return "dict";
    case TOML_TYPE.OFFSET_DATETIME:
    case TOML_TYPE.LOCAL_DATETIME:
    case TOML_TYPE.LOCAL_DATE:
    case TOML_TYPE.LOCAL_TIME:
        return "datetime";
    }
}

/// One profile key against its expected type, in the reference's wording.
private void expectProfileType(scope const(string) source,
    scope const(string) name, scope const(string) key, ref const TOMLValue value)
{
    const expected = profileExpectedType(key);
    bool ok;
    switch (expected)
    {
    case "str":
        ok = value.type == TOML_TYPE.STRING;
        break;
    case "int":
        ok = value.type == TOML_TYPE.INTEGER;
        break;
    case "int or float":
        ok = value.type == TOML_TYPE.INTEGER || value.type == TOML_TYPE.FLOAT;
        break;
    case "bool":
        ok = value.type == TOML_TYPE.TRUE || value.type == TOML_TYPE.FALSE;
        break;
    case "dict":
        ok = value.type == TOML_TYPE.TABLE;
        break;
    default:
        ok = false;
        break;
    }
    enforce(ok, format("%s: profiles.%s.%s expected %s, got %s",
            source, name, key, expected, tomlTypeName(value.type)));
}

/++
The `[profiles.*]` tables from one config file. Every key is checked
against the allowed set and its type first, the effort against the
levels /reasoning accepts, and only then do the keys this port has a
setting for merge over what an earlier file laid down: project keys win
per key, and a project file names no endpoint or key, the same wall the
top-level `base_url` and `api_key` hit.
+/
private void mergeProfiles(ref Profile[string] dst, ref const TOMLValue value,
    scope const(string) source, const bool fromProject)
{
    enforce(value.type == TOML_TYPE.TABLE,
        format("%s: 'profiles' must be a table of tables", source));
    foreach (name, body; value.table)
    {
        enforce(body.type == TOML_TYPE.TABLE,
            format("%s: profiles.%s must be a table, got %s",
                source, name, tomlTypeName(body.type)));
        foreach (key, v; body.table)
        {
            enforce(profileKeyList.canFind(key),
                format("%s: profiles.%s: '%s' is not allowed in a profile. "
                    ~ "Profiles only support LLM-related keys: %s",
                    source, name, key, profileKeysAllowed()));
            expectProfileType(source, name, key, v);
        }
        if ("reasoning_effort" in body.table)
        {
            const effort = body.table["reasoning_effort"].str;
            enforce(reasoningLevels.canFind(effort),
                format("%s: profiles.%s.reasoning_effort must be one of %s, "
                    ~ "got '%s'", source, name, reasoningLevels.join(", "), effort));
        }
        Profile updated = name in dst ? dst[name] : Profile.init;
        foreach (key, v; body.table)
        {
            switch (key)
            {
            case "provider":
                updated.provider = v.str.idup;
                break;
            case "model":
                updated.model = v.str.idup;
                break;
            case "base_url":
                if (!fromProject)
                    updated.baseUrl = v.str.idup;
                break;
            case "api_key":
                if (!fromProject)
                    updated.apiKey = v.str.idup;
                break;
            case "max_context_tokens":
                enforce(v.integer > 0 && v.integer <= uint.max,
                    format("%s: profiles.%s.%s: out of range",
                        source, name, key));
                updated.contextWindow = cast(uint) v.integer;
                break;
            case "temperature":
                updated.temperature = v.type == TOML_TYPE.FLOAT
                    ? v.floating : cast(double) v.integer;
                break;
            case "reasoning_effort":
                updated.reasoningEffort = v.str.idup;
                break;
            case "sanitize_thinking":
                updated.sanitizeSet = true;
                updated.sanitizeThinking = v.boolean;
                break;
            default:
                break; // validated above; this port has no setting for it
            }
        }
        dst[name] = updated;
    }
}

/++
Put the profile startup runs under onto the config: `--profile` beats
`active_profile`, whichever file set it, and the chosen table's keys
overlay the config's own. An unknown name fails the run the way the
reference's config error does.
+/
void resolveProfile(ref Config cfg, scope const(string) cliProfile)
{
    const name = cliProfile.length ? cliProfile : cfg.activeProfile;
    if (cliProfile.length)
        cfg.activeProfileSource = profileCliSource;
    if (!name.length)
    {
        cfg.activeProfile = "";
        return;
    }
    const(Profile)* chosen = name in cfg.profiles;
    enforce(chosen !is null, unknownProfileStartupText(name, cfg.profiles));
    cfg.activeProfile = name.idup;
    const merged = effectiveLlm(llmSnapshot(cfg), *chosen);
    cfg.model = merged.model;
    cfg.baseUrl = merged.baseUrl;
    cfg.apiKey = merged.apiKey;
    cfg.contextWindow = merged.contextWindow;
    cfg.temperature = merged.temperature;
    cfg.reasoningEffort = merged.reasoningEffort;
    cfg.sanitizeThinking = merged.sanitizeThinking;
}

/// The config's LLM keys as they stand, before or after an overlay.
LlmSnapshot llmSnapshot(const Config cfg)
{
    return LlmSnapshot(cfg.model, cfg.baseUrl, cfg.apiKey,
        cfg.reasoningEffort, cfg.contextWindow, cfg.temperature,
        cfg.sanitizeThinking);
}

/++
What a switch runs under: the config's own snapshot with the profile's
keys laid over it, so a profile that names only a model still inherits
the endpoint and key the config set. A snapshot never inherits from the
profile before it.
+/
LlmSnapshot effectiveLlm(const LlmSnapshot baseline, const Profile profile)
{
    LlmSnapshot s = baseline;
    if (profile.model.length)
        s.model = profile.model;
    if (profile.baseUrl.length)
        s.baseUrl = profile.baseUrl;
    if (profile.apiKey.length)
        s.apiKey = profile.apiKey;
    if (profile.contextWindow)
        s.contextWindow = profile.contextWindow;
    if (!isNaN(profile.temperature))
        s.temperature = profile.temperature;
    if (profile.reasoningEffort.length)
        s.reasoningEffort = profile.reasoningEffort;
    if (profile.sanitizeSet)
        s.sanitizeThinking = profile.sanitizeThinking;
    return s;
}

/// The startup answer for a name no table defines.
string unknownProfileStartupText(scope const(string) name,
    Profile[string] profiles)
{
    string known = "(none defined)";
    if (profiles.length)
    {
        auto names = profiles.keys;
        sort(names);
        known = names.join(", ");
    }
    return format("profile '%s' not found. Known profiles: %s. "
        ~ "Use --list-profiles to see available profiles.", name, known);
}

/// The /profile answer for a name no table defines.
string profileUnknownText(scope const(string) name, Profile[string] profiles)
{
    string known = "(none)";
    if (profiles.length)
    {
        auto names = profiles.keys;
        sort(names);
        known = names.join(", ");
    }
    return format("unknown profile '%s'. Available: %s", name, known);
}

/// One listing row: the profile, its stack, and the marker if it is in force.
string formatProfileLine(scope const(string) name, const Profile profile,
    scope const(string) activeName, scope const(string) activeSource = "")
{
    const provider = profile.provider.length ? profile.provider : "?";
    const model = profile.model.length ? profile.model : "(auto)";
    string[] extras;
    if (profile.baseUrl.length)
        extras ~= "base=" ~ profile.baseUrl;
    if (profile.reasoningEffort.length)
        extras ~= "reasoning=" ~ profile.reasoningEffort;
    if (profile.contextWindow)
        extras ~= format("ctx=%s", profile.contextWindow);
    string marker;
    string suffix;
    if (name == activeName)
    {
        marker = "\u2192 ";
        suffix = activeSource.length
            ? format("  (active %s)", activeSource) : "  (active)";
    }
    else
        marker = "  ";
    auto line = format("%s%-16s %-12s / %s", marker, name, provider, model);
    if (extras.length)
        line ~= "  " ~ extras.join(", ");
    return line ~ suffix;
}

/++
The /profile and `--list-profiles` listing: every table name-sorted,
the one in force marked with the arrow and the layer that picked it.
An empty catalog is the reference's one line about where to add one.
+/
string profileListText(Profile[string] profiles, scope const(string) activeName,
    scope const(string) activeSource = "")
{
    if (!profiles.length)
        return "No profiles defined. Add [profiles.NAME] sections to your config.";
    auto names = profiles.keys;
    sort(names);
    string[] lines;
    foreach (name; names)
        lines ~= formatProfileLine(name, profiles[name], activeName, activeSource);
    return lines.join("\n");
}

/// What a successful switch reports: the profile, the stack, the endpoint.
string profileSwitchText(scope const(string) name, scope const(string) provider,
    scope const(string) model, scope const(string) apiBase)
{
    const label = name.length ? "profile: " ~ name : "profile: (baseline)";
    return format("%s\nmodel: %s / %s\nendpoint: %s",
        label, provider.length ? provider : "?", model, apiBase);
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

        const cfg = loadConfig(buildPath(tmp, "proj"));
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
        const cfg = loadConfig(buildPath(tmp, "proj"));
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
        const cfg = loadConfig(buildPath(tmp, "proj"));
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

    @("profiles parse, merge and run the config's keys under them")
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
            "active_profile = \"fast\"\n"
            ~ "[profiles.fast]\n"
            ~ "provider = \"lmstudio\"\n"
            ~ "model = \"global-model\"\n"
            ~ "base_url = \"http://global/v1\"\n"
            ~ "api_key = \"sekret\"\n"
            ~ "max_context_tokens = 65536\n"
            ~ "temperature = 0.2\n"
            ~ "reasoning_effort = \"high\"\n"
            ~ "[profiles.router]\n"
            ~ "provider = \"openrouter\"\n"
            ~ "model = \"glm\"\n");
        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName),
            "[profiles.fast]\n"
            ~ "model = \"project-model\"\n"
            ~ "base_url = \"http://project/v1\"\n"); // the endpoint stays out of a repo's hands

        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.profiles.length == 2);
        assert(cfg.activeProfile == "fast");
        assert(cfg.activeProfileSource == profileGlobalSource);
        assert(cfg.model.length == 0); // nothing ran yet
        const fast = cfg.profiles["fast"];
        assert(fast.provider == "lmstudio");
        assert(fast.model == "project-model"); // the project wins per key
        assert(fast.baseUrl == "http://global/v1"); // and cannot name an endpoint
        assert(fast.apiKey == "sekret");
        assert(fast.contextWindow == 65_536);
        assert(fast.temperature == 0.2);
        assert(fast.reasoningEffort == "high");

        resolveProfile(cfg, "");
        assert(cfg.activeProfile == "fast");
        assert(cfg.model == "project-model");
        assert(cfg.baseUrl == "http://global/v1");
        assert(cfg.apiKey == "sekret");
        assert(cfg.contextWindow == 65_536);
        assert(cfg.reasoningEffort == "high");
        assert(!cfg.sanitizeThinking);
    }

    @("profile validation rejects unknown keys, bad types and bad levels")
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
        mkdirRecurse(buildPath(tmp, "xdg", "mbaete"));
        mkdirRecurse(buildPath(tmp, "proj"));
        const globalPath = buildPath(tmp, "xdg", "mbaete", configFileName);

        // A key outside the allowed set, with the allowed set named.
        write(globalPath, "[profiles.bad]\nmodel = \"m\"\nfiles = \"some\"\n");
        auto err = collectException!(Exception)(loadConfig(buildPath(tmp, "proj")));
        assert(err !is null, "expected the unknown key to be rejected");
        assert(err.msg.canFind("profiles.bad: 'files' is not allowed in a profile"));
        assert(err.msg.canFind("Profiles only support LLM-related keys"));
        assert(err.msg.canFind("max_context_tokens"));
        // A value of the wrong type, in the reference's wording.
        write(globalPath, "[profiles.bad]\nmodel = 5\n");
        err = collectException!(Exception)(loadConfig(buildPath(tmp, "proj")));
        assert(err !is null, "expected the wrong type to be rejected");
        assert(err.msg.canFind("profiles.bad.model expected str, got int"));
        // A level /reasoning would not accept.
        write(globalPath, "[profiles.bad]\nreasoning_effort = \"turbo\"\n");
        err = collectException!(Exception)(loadConfig(buildPath(tmp, "proj")));
        assert(err !is null, "expected the bad level to be rejected");
        assert(err.msg.canFind("reasoning_effort must be one of"));
        // profiles is a table of tables, and active_profile a string.
        write(globalPath, "profiles = \"fast\"\n");
        err = collectException!(Exception)(loadConfig(buildPath(tmp, "proj")));
        assert(err !is null, "expected the scalar profiles to be rejected");
        assert(err.msg.canFind("'profiles' must be a table of tables"));
        write(globalPath, "active_profile = 3\n");
        err = collectException!(Exception)(loadConfig(buildPath(tmp, "proj")));
        assert(err !is null, "expected the scalar active_profile to be rejected");
        assert(err.msg.canFind("'active_profile' must be a string, got int"));
    }

    @("profile resolution puts the flag over the files")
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
            "active_profile = \"fast\"\n"
            ~ "[profiles.fast]\nmodel = \"g\"\n"
            ~ "[profiles.other]\nmodel = \"o\"\n");
        mkdirRecurse(buildPath(tmp, "proj"));
        write(buildPath(tmp, "proj", projectConfigFileName),
            "active_profile = \"other\"\n[profiles.other]\nmodel = \"p\"\n");

        auto cfg = loadConfig(buildPath(tmp, "proj"));
        assert(cfg.activeProfile == "other"); // project beats global
        assert(cfg.activeProfileSource == profileProjectSource);
        resolveProfile(cfg, "");
        assert(cfg.activeProfile == "other");
        assert(cfg.model == "p");

        cfg = loadConfig(buildPath(tmp, "proj"));
        resolveProfile(cfg, "fast"); // the flag beats both files
        assert(cfg.activeProfile == "fast");
        assert(cfg.activeProfileSource == profileCliSource);
        assert(cfg.model == "g");

        cfg = loadConfig(buildPath(tmp, "proj"));
        try
        {
            resolveProfile(cfg, "nope");
            assert(false, "expected the unknown profile to fail the run");
        }
        catch (Exception e)
        {
            assert(e.msg.canFind("profile 'nope' not found"));
            assert(e.msg.canFind("Known profiles: fast, other"));
            assert(e.msg.canFind("Use --list-profiles to see available profiles."));
        }
    }

    @("a profile inherits the config's keys it does not name")
    unittest
    {
        Config cfg;
        cfg.model = "cfg-model";
        cfg.baseUrl = "http://cfg/v1";
        cfg.apiKey = "cfg-key";
        cfg.contextWindow = 32_000;
        cfg.reasoningEffort = "low";
        const before = llmSnapshot(cfg);
        Profile p;
        p.model = "p-model";
        p.reasoningEffort = "high";
        const after = effectiveLlm(before, p);
        assert(after.model == "p-model");
        assert(after.baseUrl == "http://cfg/v1"); // inherited, not cleared
        assert(after.apiKey == "cfg-key");
        assert(after.contextWindow == 32_000);
        assert(after.reasoningEffort == "high");
        assert(isNaN(after.temperature));
        // A snapshot never carries the profile before it: the config's
        // own keys are what the next switch starts from.
        Profile q;
        q.baseUrl = "http://q/v1";
        const next = effectiveLlm(before, q);
        assert(next.model == "cfg-model");
        assert(next.baseUrl == "http://q/v1");
        assert(next.reasoningEffort == "low");
    }

    @("the profile listing marks the one in force")
    unittest
    {
        import std.string : indexOf;

        Profile fast;
        fast.provider = "lmstudio";
        fast.model = "m1";
        fast.baseUrl = "http://local/v1";
        fast.reasoningEffort = "high";
        fast.contextWindow = 65_536;
        Profile other;
        other.provider = "openrouter";
        Profile[string] profiles;
        profiles["fast"] = fast;
        profiles["other"] = other;

        const text = profileListText(profiles, "fast", profileProjectSource);
        assert(text.indexOf("→ fast") < text.indexOf("other"));
        assert(text.canFind("(active via project config)"));
        assert(text.canFind("lmstudio"));
        assert(text.canFind("(auto)")); // the table that names no model
        assert(text.canFind("base=http://local/v1"));
        assert(text.canFind("reasoning=high"));
        assert(text.canFind("ctx=65536"));
        assert(!text.canFind("(active via global"));

        Profile[string] none;
        assert(profileListText(none, "") ==
            "No profiles defined. Add [profiles.NAME] sections to your config.");
    }

    @("profile switch and unknown answers carry the reference's wording")
    unittest
    {
        Profile[string] profiles;
        profiles["fast"] = Profile.init;
        profiles["other"] = Profile.init;
        assert(profileUnknownText("slow", profiles) ==
            "unknown profile 'slow'. Available: fast, other");
        Profile[string] none;
        assert(profileUnknownText("slow", none) ==
            "unknown profile 'slow'. Available: (none)");
        assert(unknownProfileStartupText("slow", none).canFind(
                "Known profiles: (none defined)"));
        assert(profileSwitchText("fast", "lmstudio", "m1", "http://x/v1") ==
            "profile: fast\nmodel: lmstudio / m1\nendpoint: http://x/v1");
        assert(profileSwitchText("", "", "m1", "http://x/v1") ==
            "profile: (baseline)\nmodel: ? / m1\nendpoint: http://x/v1");
    }
}
