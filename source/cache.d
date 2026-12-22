/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.cache;

import std.algorithm : sort;
import std.array : Appender, appender;
import std.conv : to;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;
import std.file : exists, getSize, mkdirRecurse;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.string : fromStringz, toStringz;
import std.typecons : Nullable;
import c.sqlite3;
import mbaete.config : runtimeDirName;

/// File name of the response cache database.
enum cacheDbFileName = "cache.db";

/++
Request fields that identify a cache entry . System
messages are dropped so system-prompt changes never invalidate old entries.
The fixed declaration order is the canonical order (stable keys, local DB).
+/
static immutable string[] keyFieldNames = [
    "model", "messages", "tools", "tool_choice", "temperature", "top_p",
    "seed", "max_tokens", "extra_body", "reasoning_effort", "_provider",
    "_api_base",
];

private enum schemaSql = `
    CREATE TABLE IF NOT EXISTS cache (
        key      TEXT PRIMARY KEY,
        request  TEXT NOT NULL,
        response TEXT NOT NULL,
        model    TEXT NOT NULL,
        created  TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS meta (
        key   TEXT PRIMARY KEY,
        value TEXT NOT NULL
    );
`;

/// Raised on a cache open, read, write or sqlite failure.
class CacheException : Exception
{
    /// Carries the sqlite message through to the caller.
    this(string msg)
    {
        super(msg);
    }
}

/// One cached turn: the assistant message (as JSON) and finish_reason.
struct CacheHit
{
    /// Stored assistant message, as JSON.
    JSONValue message;
    /// Stored finish_reason.
    string finishReason;
}

/// Cache statistics .
struct CacheStats
{
    /// Cached entries in the table.
    long entries;
    /// Database file size, in bytes.
    long sizeBytes;
}

/++
SQLite-backed LLM response cache . Class, not struct:
it owns the connection, so copying must be forbidden and close() is
identity-based and idempotent. WAL journaling survives concurrent readers.
+/
final class LLMCache
{
    // Every method is @trusted: sqlite3 C calls with explicit-length binds,
    // out-params and error strings, all fenced by the API contracts.
    private sqlite3* conn;
    private string dbPath;

    /// Holds the database path; open() connects.
    @trusted this(string dbPath)
    {
        this.dbPath = dbPath;
    }

    /// Whether the connection is open.
    @trusted bool isOpen() const
    {
        return conn !is null;
    }

    /// Open the database, creating the schema if absent.
    @trusted void open()
    {
        if (conn !is null)
            return;
        mkdirRecurse(dirName(dbPath));
        if (sqlite3_open(dbPath.toStringz, &conn) != SQLITE_OK)
        {
            auto msg = conn is null ? "unknown" : fromStringz(sqlite3_errmsg(conn)).idup;
            close();
            throw new CacheException("cannot open " ~ dbPath ~ ": " ~ msg);
        }
        exec("PRAGMA journal_mode=WAL");
        exec("PRAGMA busy_timeout=5000");
        exec(schemaSql);
    }

    /// Close the connection; idempotent .
    @trusted void close()
    {
        if (conn !is null)
        {
            sqlite3_close(conn);
            conn = null;
        }
    }

    /// Hit returns the stored assistant message; miss returns an empty Nullable.
    @trusted Nullable!CacheHit get(const JSONValue request)
    {
        auto st = prepare("SELECT response FROM cache WHERE key = ?");
        scope (exit)
            sqlite3_finalize(st);
        bindText(st, 1, cacheKey(request));
        const rc = sqlite3_step(st);
        if (rc == SQLITE_DONE)
            return Nullable!CacheHit.init;
        if (rc != SQLITE_ROW)
            throw dbError("select");
        auto data = parseJSON(columnText(st, 0));
        CacheHit hit;
        hit.message = data["message"];
        hit.finishReason = data["finish_reason"].str;
        return Nullable!CacheHit(hit);
    }

    /// Store a turn under the request's cache key.
    @trusted void put(const JSONValue request, JSONValue message, string finishReason)
    {
        auto st = prepare(
            "INSERT OR REPLACE INTO cache "
                ~ "(key, request, response, model, created) VALUES (?, ?, ?, ?, ?)");
        scope (exit)
            sqlite3_finalize(st);
        JSONValue[string] fields;
        fields["message"] = message;
        fields["finish_reason"] = finishReason;
        auto response = JSONValue(fields);
        bindText(st, 1, cacheKey(request));
        bindText(st, 2, request.toString());
        bindText(st, 3, response.toString());
        bindText(st, 4, request.type == JSONType.object
                && "model" in request.object() ? request["model"].str : "unknown");
        bindText(st, 5, nowIso());
        stepDone(st, "insert");
    }

    /// Read a meta-table value, or empty when unset.
    @trusted Nullable!string getMeta(string key)
    {
        auto st = prepare("SELECT value FROM meta WHERE key = ?");
        scope (exit)
            sqlite3_finalize(st);
        bindText(st, 1, key);
        const rc = sqlite3_step(st);
        if (rc == SQLITE_DONE)
            return Nullable!string.init;
        if (rc != SQLITE_ROW)
            throw dbError("select meta");
        return Nullable!string(columnText(st, 0));
    }

    /// Write a meta-table value.
    @trusted void setMeta(string key, string value)
    {
        auto st = prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)");
        scope (exit)
            sqlite3_finalize(st);
        bindText(st, 1, key);
        bindText(st, 2, value);
        stepDone(st, "insert meta");
    }

    /// Entry count and database file size.
    @trusted CacheStats stats()
    {
        CacheStats s;
        auto st = prepare("SELECT COUNT(*) FROM cache");
        scope (exit)
            sqlite3_finalize(st);
        if (sqlite3_step(st) == SQLITE_ROW)
            s.entries = sqlite3_column_int64(st, 0);
        if (exists(dbPath))
            s.sizeBytes = cast(long) getSize(dbPath);
        return s;
    }

    /// Drop cached entries, keep meta .
    @trusted void clear()
    {
        auto st = prepare("DELETE FROM cache");
        scope (exit)
            sqlite3_finalize(st);
        stepDone(st, "clear");
    }

    /// Deterministic SHA-256 over the identity fields .
    @trusted static string cacheKey(const JSONValue request)
    {
        auto digest = sha256Of(canonicalKey(request));
        return digest.toHexString!(LetterCase.lower).idup;
    }

    // -- sqlite helpers --

    private @trusted void exec(string sql)
    {
        char* err = null;
        const rc = sqlite3_exec(conn, sql.toStringz, null, null, &err);
        if (rc != SQLITE_OK)
        {
            auto msg = err is null ? "unknown" : fromStringz(err).idup;
            sqlite3_free(err);
            throw new CacheException(msg);
        }
    }

    private @trusted sqlite3_stmt* prepare(string sql)
    {
        if (conn is null)
            throw new CacheException("cache not open");
        sqlite3_stmt* st;
        if (sqlite3_prepare_v2(conn, sql.toStringz, -1, &st, null) != SQLITE_OK)
            throw dbError("prepare");
        return st;
    }

    private @trusted void bindText(sqlite3_stmt* st, int idx, string value)
    {
        // Explicit length: no NUL-termination dependency in bindings.
        auto rc = sqlite3_bind_text(st, idx, value.ptr, cast(int) value.length, null);
        if (rc != SQLITE_OK)
            throw dbError("bind");
    }

    private @trusted void stepDone(sqlite3_stmt* st, string what)
    {
        const rc = sqlite3_step(st);
        if (rc != SQLITE_DONE)
            throw dbError(what);
    }

    private @trusted string columnText(sqlite3_stmt* st, int col)
    {
        auto p = sqlite3_column_text(st, col);
        return p is null ? null : fromStringz(cast(const(char)*) p).idup;
    }

    private @trusted CacheException dbError(string what)
    {
        auto msg = conn is null ? "unknown" : fromStringz(sqlite3_errmsg(conn)).idup;
        return new CacheException(what ~ ": " ~ msg);
    }
}

/// Open an LLMCache under baseDir/.mbaete (or cacheDir).
LLMCache openCache(string baseDir, string cacheDir = null)
{
    auto dir = cacheDir.length ? cacheDir : buildPath(baseDir, runtimeDirName);
    auto cache = new LLMCache(buildPath(dir, cacheDbFileName));
    cache.open();
    return cache;
}

private string nowIso()
{
    import std.datetime.systime : Clock;

    return Clock.currTime.toISOExtString();
}

// -- canonical key serialization --

private string canonicalKey(const JSONValue request) @trusted
{
    auto app = appender!string();
    app.put("{");
    bool first = true;
    if (request.type == JSONType.object)
    {
        const obj = request.object();
        foreach (name; keyFieldNames)
        {
            auto p = name in obj;
            if (p is null)
                continue;
            if (!first)
                app.put(",");
            first = false;
            putString(app, name);
            app.put(":");
            if (name == "messages")
                putMessages(app, *p);
            else
                putValue(app, *p);
        }
    }
    app.put("}");
    return app.data;
}

/// System-role messages are excluded so prompt changes keep cache hits.
private void putMessages(Sc)(ref Sc app, const JSONValue v) @trusted
{
    app.put("[");
    bool first = true;
    foreach (ref const JSONValue m; v.array())
    {
        if (m.type != JSONType.object)
            continue;
        const role = "role" in m.object();
        if (role !is null && role.type == JSONType.string && role.str == "system")
            continue;
        if (!first)
            app.put(",");
        first = false;
        putValue(app, m);
    }
    app.put("]");
}

private void putValue(Sc)(ref Sc app, const JSONValue v) @trusted
{
    final switch (v.type)
    {
    case JSONType.null_:
        app.put("null");
        break;
    case JSONType.true_:
        app.put("true");
        break;
    case JSONType.false_:
        app.put("false");
        break;
    case JSONType.integer:
        app.put(v.integer.to!string);
        break;
    case JSONType.uinteger:
        app.put(v.uinteger.to!string);
        break;
    case JSONType.float_:
        app.put(format("%.17g", v.floating));
        break;
    case JSONType.string:
        putString(app, v.str);
        break;
    case JSONType.array:
        app.put("[");
        bool first = true;
        foreach (ref const JSONValue e; v.array())
        {
            if (!first)
                app.put(",");
            first = false;
            putValue(app, e);
        }
        app.put("]");
        break;
    case JSONType.object:
        auto obj = v.object();
        string[] keys;
        foreach (k; obj.keys)
            keys ~= k;
        keys.sort();
        app.put("{");
        foreach (i, k; keys)
        {
            if (i)
                app.put(",");
            putString(app, k);
            app.put(":");
            putValue(app, obj[k]);
        }
        app.put("}");
        break;
    }
}

/// JSON-quoted, escaped string (std.json escaping rules).
private void putString(Sc)(ref Sc app, string s)
{
    app.put(JSONValue(s).toString());
}

version (unittest)
{
    @("cache roundtrip ignores system prompt")
    unittest
    {
        import std.file : rmdirRecurse, tempDir;
        import std.uuid : randomUUID;

        auto dir = buildPath(tempDir(), "mbaete-" ~ randomUUID().toString);
        scope (exit)
            if (exists(dir))
                rmdirRecurse(dir);
        auto cache = openCache(dir);
        scope (exit)
            cache.close();

        auto request = parseJSON(`{"model":"m","temperature":0.7,`
                ~ `"messages":[{"role":"system","content":"A"},`
                ~ `{"role":"user","content":"hi"}]}`);
        auto message = parseJSON(`{"role":"assistant","content":"4"}`);
        assert(cache.get(request).isNull);
        cache.put(request, message, "stop");

        // Same key when only the system message differs .
        auto again = parseJSON(`{"model":"m","temperature":0.7,`
                ~ `"messages":[{"role":"system","content":"B"},`
                ~ `{"role":"user","content":"hi"}]}`);
        auto hit = cache.get(again);
        assert(!hit.isNull);
        assert(hit.get.message["content"].str == "4");
        assert(hit.get.finishReason == "stop");

        // Different user content misses.
        auto other = parseJSON(
            `{"model":"m","temperature":0.7,`
                ~ `"messages":[{"role":"user","content":"other"}]}`);
        assert(cache.get(other).isNull);
    }

    @("meta, stats, clear")
    unittest
    {
        import std.file : rmdirRecurse, tempDir;
        import std.uuid : randomUUID;

        auto dir = buildPath(tempDir(), "mbaete-" ~ randomUUID().toString);
        scope (exit)
            if (exists(dir))
                rmdirRecurse(dir);
        auto cache = openCache(dir);
        scope (exit)
            cache.close();

        cache.setMeta("schema", "1");
        assert(cache.getMeta("schema").get == "1");
        assert(cache.getMeta("absent").isNull);

        cache.put(parseJSON(`{"model":"m"}`), parseJSON(`{"content":"x"}`), "stop");
        assert(cache.stats().entries == 1);
        assert(cache.stats().sizeBytes > 0);

        cache.clear();
        assert(cache.stats().entries == 0);
        assert(cache.getMeta("schema").get == "1"); // meta survives clear
        cache.close();
        cache.close(); // idempotent
        assert(!cache.isOpen);
    }
}
