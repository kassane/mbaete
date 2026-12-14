/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.modelprefs;

import std.algorithm : sort;
import std.array : appender, join;
import std.exception : collectException;
import std.file : exists, mkdirRecurse, readText, remove, rename, write;
import std.format : format;
import std.path : buildPath, dirName;
import std.process : thisProcessID;
import std.string : toLower;

import toml;

import mbaete.config : globalConfigDir;

/++
Favorites and recents per provider in models.toml beside the config
file: that one is user-authored, this one is program-managed state
that /model rewrites on every toggle and switch, kept as hand-editable
TOML so fixing a typo is trivial. The provider key is the endpoint
(apiBase) -- one server at a time, so the endpoint is what a favorite
belongs to.
+/
enum modelsPrefsFileName = "models.toml";
/// Recents one provider keeps; the oldest falls off the end.
enum recentsCap = 10;
/// First line of every file this module writes.
enum prefsHeader = "# Model favorites and recents, managed by /model. Safe to edit.";

/// What the file held, per provider; `warning` says why it could not be read.
struct ModelPrefs
{
    string[][string] favorites; /// provider -> ids, in file order
    string[][string] recents; /// provider -> ids, newest first
    string warning; /// set when the file existed but could not be parsed
}

/// Where the prefs live: the global config directory.
string prefsPath()
{
    return buildPath(globalConfigDir(), modelsPrefsFileName);
}

/// Read the prefs file; a missing file is empty prefs, a broken one
/// warns and keeps nothing (the next save sets it aside as .bad).
ModelPrefs loadPrefs()
{
    ModelPrefs prefs;
    const path = prefsPath();
    if (!exists(path))
        return prefs;
    string raw;
    try
        raw = readText(path);
    catch (Exception e)
    {
        prefs.warning = format("could not read %s: %s", path, e.msg);
        return prefs;
    }
    TOMLValue[string] table;
    try
        table = parseTOML(raw).table;
    catch (Exception e)
    {
        prefs.warning = format("ignoring malformed %s: %s", path, e.msg);
        return prefs;
    }
    prefs.favorites = cleanSection(table, "favorites");
    prefs.recents = cleanSection(table, "recents");
    return prefs;
}

/++
Flip favorite status for (provider, model id); true when it is now a
favorite. Raises when the file cannot be rewritten, so the caller can
say so instead of claiming a toggle that did not land.
+/
bool toggleFavorite(const string provider, const string modelId)
{
    auto prefs = loadPrefs();
    preserveMalformed(prefs);
    string[] ids = prefs.favorites.get(provider, null);
    bool nowFavorite = true;
    size_t found = ids.length;
    foreach (i, id; ids)
        if (id == modelId)
        {
            found = i;
            break;
        }
    if (found < ids.length)
    {
        ids = ids[0 .. found] ~ ids[found + 1 .. $];
        nowFavorite = false;
    }
    else
        ids ~= modelId;
    prefs.favorites[provider] = ids;
    savePrefs(prefs);
    return nowFavorite;
}

/++
Push (provider, model id) to the front of the MRU list, capped at
recentsCap. The caller ignores a failure: a prefs file that cannot be
rewritten must not undo a model that already switched.
+/
void recordRecent(const string provider, const string modelId)
{
    auto prefs = loadPrefs();
    preserveMalformed(prefs);
    string[] next = [modelId];
    foreach (const id; prefs.recents.get(provider, null))
        if (id != modelId)
            next ~= id;
    if (next.length > recentsCap)
        next = next[0 .. recentsCap];
    prefs.recents[provider] = next;
    savePrefs(prefs);
}

/// The favorites recorded for one provider, in file order.
string[] favoritesFor(ModelPrefs prefs, const string provider)
{
    return prefs.favorites.get(provider, null);
}

/// The recents recorded for one provider, newest first.
string[] recentsFor(ModelPrefs prefs, const string provider)
{
    return prefs.recents.get(provider, null);
}

/++
Favorites then recents, deduped case-insensitively with order kept: the
priority pool behind /model completion.
+/
string[] preferredFor(ModelPrefs prefs, const string provider)
{
    string[] names;
    bool[string] seen;
    foreach (const id; favoritesFor(prefs, provider) ~ recentsFor(prefs, provider))
    {
        const key = id.toLower;
        if (key in seen)
            continue;
        seen[key] = true;
        names ~= id;
    }
    return names;
}

/++
The /model completion pool: favorites and recents first, then the
cached catalog, deduped case-insensitively. Runs on every Tab press,
so it never touches the network -- the caller passes what the cache
already holds.
+/
string[] completionPool(ModelPrefs prefs, const string provider,
    const(string)[] cached)
{
    string[] names = preferredFor(prefs, provider);
    bool[string] seen;
    foreach (const id; names)
        seen[id.toLower] = true;
    foreach (const id; cached)
    {
        const key = id.toLower;
        if (key in seen)
            continue;
        seen[key] = true;
        names ~= id;
    }
    return names;
}

/// The answer to a --fav toggle: what changed, and where it landed.
string favoriteToggleText(const string provider, const string modelId,
    const bool nowFavorite)
{
    return format("%s %s %s favorites", modelId,
        nowFavorite ? "added to" : "removed from", provider);
}

/// One [section] table: provider -> ids, dropping anything that is not
/// a list of strings (the tolerance a hand-edited file gets).
private string[][string] cleanSection(TOMLValue[string] table, const string name)
{
    string[][string] section;
    const entry = name in table;
    if (entry is null || (*entry).type != TOML_TYPE.TABLE)
        return section;
    foreach (const provider, const models; (*entry).table)
    {
        if (models.type != TOML_TYPE.ARRAY)
            continue;
        string[] ids;
        foreach (const item; models.array)
            if (item.type == TOML_TYPE.STRING)
                ids ~= item.str.idup;
        section[provider] = ids;
    }
    return section;
}

/// Move an unparseable prefs file aside before saving over it, so a
/// hand-edit that broke the syntax does not silently wipe favorites.
private void preserveMalformed(const ModelPrefs prefs)
{
    if (!prefs.warning.length)
        return;
    const path = prefsPath();
    try
        rename(path, path ~ ".bad");
    catch (Exception)
    {
        // Best effort: the save that follows reports what really fails.
    }
}

/// Write the prefs atomically: a temp file beside the target, then a
/// rename over it, so a crash cannot leave half a file behind.
private void savePrefs(ModelPrefs prefs)
{
    string[] lines = [prefsHeader, ""];
    addSection(lines, "favorites", prefs.favorites);
    addSection(lines, "recents", prefs.recents);
    const path = prefsPath();
    mkdirRecurse(dirName(path));
    const temp = buildPath(dirName(path),
        format(".models-%s.toml", thisProcessID));
    try
    {
        write(temp, lines.join("\n"));
        rename(temp, path);
    }
    catch (Exception e)
    {
        collectException(remove(temp)); // no half-written temp left behind
        throw e;
    }
}

/// One section: providers sorted, empty lists skipped (nothing to say).
private void addSection(ref string[] lines, const string name,
    string[][string] section)
{
    lines ~= "[" ~ name ~ "]";
    string[] providers = section.keys;
    providers.sort;
    foreach (const provider; providers)
        if (section[provider].length)
            lines ~= tomlKey(provider) ~ " = " ~ tomlValue(section[provider]);
    lines ~= "";
}

/// The provider key: bare when it is a plain TOML name, quoted when it
/// is not (an endpoint URL never is).
private string tomlKey(const string key)
{
    bool bare = key.length > 0;
    foreach (const ch; key)
        if (!(ch == '_' || ch == '-' || (ch >= 'a' && ch <= 'z')
                || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')))
        {
            bare = false;
            break;
        }
    return bare ? key : "\"" ~ tomlEscape(key) ~ "\"";
}

/// A list of ids as a TOML array literal.
private string tomlValue(const(string)[] ids)
{
    string[] quoted;
    foreach (const id; ids)
        quoted ~= "\"" ~ tomlEscape(id) ~ "\"";
    return "[" ~ quoted.join(", ") ~ "]";
}

/// A string for a double-quoted TOML value: quotes, backslashes and
/// control characters escaped, everything else (accented text
/// included) left as it is.
private string tomlEscape(const string s)
{
    auto outText = appender!string();
    foreach (const ch; s)
    {
        switch (ch)
        {
        case '"':
            outText.put(`\"`);
            break;
        case '\\':
            outText.put(`\\`);
            break;
        case '\b':
            outText.put(`\b`);
            break;
        case '\f':
            outText.put(`\f`);
            break;
        case '\n':
            outText.put(`\n`);
            break;
        case '\r':
            outText.put(`\r`);
            break;
        case '\t':
            outText.put(`\t`);
            break;
        default:
            if (ch < 0x20 || ch == 0x7F)
                outText.put(format(`\u%04x`, ch));
            else
                outText.put(ch);
            break;
        }
    }
    return outText.data;
}

version (unittest)
{
    import std.file : rmdirRecurse, tempDir;
    import std.process : environment;
    import std.string : indexOf, replace;
    import std.uuid : randomUUID;

    import mbaete.config : xdgConfigEnv;

    private string scratchDir()
    {
        auto dir = buildPath(tempDir(),
            "mbaete-prefs-" ~ randomUUID().toString.replace("-", ""));
        mkdirRecurse(dir);
        return dir;
    }

    @("a favorite toggles on and off and the file round-trips")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        const base = "http://x/v1";
        assert(!loadPrefs().warning.length, "no file is no problem");

        assert(toggleFavorite(base, "m1"));
        assert(favoriteToggleText(base, "m1", true)
            == "m1 added to http://x/v1 favorites");
        assert(!toggleFavorite(base, "m1"));
        assert(favoriteToggleText(base, "m1", false)
            == "m1 removed from http://x/v1 favorites");
        assert(!favoritesFor(loadPrefs(), base).length);

        assert(toggleFavorite(base, "m1"), "back on for the file check");
        const content = readText(prefsPath());
        assert(content.indexOf(prefsHeader) == 0, content);
        assert(content.indexOf(`"http://x/v1" = ["m1"]`) >= 0, content);
        assert(content.indexOf("[recents]") > content.indexOf("[favorites]"),
            content);
        assert(favoritesFor(loadPrefs(), base) == ["m1"]);
    }

    @("recents keep the last ten switches, newest first")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        foreach (i; 0 .. recentsCap + 2)
            recordRecent("p", format("m%s", i));
        const ids = recentsFor(loadPrefs(), "p");
        assert(ids.length == recentsCap);
        assert(ids[0] == "m11" && ids[1] == "m10", ids.join(", "));
        assert(ids[$ - 1] == "m2", "the oldest fell off");

        recordRecent("p", "m5");
        assert(recentsFor(loadPrefs(), "p")[0] == "m5",
            "a repeat moves to the front");
    }

    @("a malformed file warns, is set aside, and the next save replaces it")
    unittest
    {
        auto tmp = scratchDir();
        scope (exit)
            rmdirRecurse(tmp);
        const old = environment.get(xdgConfigEnv);
        scope (exit)
            environment[xdgConfigEnv] = old;
        environment[xdgConfigEnv] = buildPath(tmp, "xdg");

        mkdirRecurse(dirName(prefsPath()));
        const garbage = "not toml [[[";
        write(prefsPath(), garbage);

        auto prefs = loadPrefs();
        assert(prefs.warning.indexOf("ignoring malformed") == 0,
            prefs.warning);
        assert(!prefs.favorites.length);

        assert(toggleFavorite("p", "m1"), "the toggle still works");
        assert(exists(prefsPath() ~ ".bad"), "the broken file was set aside");
        assert(readText(prefsPath() ~ ".bad") == garbage);
        const reloaded = loadPrefs();
        assert(!reloaded.warning.length);
        assert(reloaded.favorites["p"] == ["m1"]);
    }

    @("the preferred pool is favorites then recents, deduped case-insensitively")
    unittest
    {
        auto prefs = ModelPrefs();
        prefs.favorites["p"] = ["Beta"];
        prefs.recents["p"] = ["alpha", "BETA"];
        assert(preferredFor(prefs, "p") == ["Beta", "alpha"]);
        assert(!preferredFor(prefs, "other").length);
    }

    @("completion leads with the prefs and dedupes the cached catalog")
    unittest
    {
        auto prefs = ModelPrefs();
        prefs.favorites["p"] = ["b"];
        prefs.recents["p"] = ["c"];
        assert(completionPool(prefs, "p", ["a", "B", "d"])
            == ["b", "c", "a", "d"]);
    }
}
