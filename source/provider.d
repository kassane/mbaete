/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.provider;

import std.algorithm : canFind;
import std.math : isNaN;
import std.net.curl : CurlException, HTTPStatusException, HTTP;
import core.time : dur, minutes, seconds, Duration, MonoTime;
import core.thread : Thread;
import std.json : JSONType, JSONValue, parseJSON, toJSON;
import std.process : environment;
import std.random : uniform01;
import std.array : join;
import std.format : format;
import std.string : indexOf, lastIndexOf, splitLines;
import std.exception : collectException;
import mir.ser.json : serializeJson;
import openai;
import mbaete.cache : CacheException, CacheHit, LLMCache;
import mbaete.modelprefs : ModelPrefs, favoritesFor, recentsFor;
import mbaete.sanitize : stripControls;
import mbaete.secrets : SecretShield;

/// The socket a request is blocked on, -1 when none is in flight.
private int requestSocket = -1;

/// Set when Ctrl-C lands with no request on the wire (a retry sleep);
/// the retry loop reads it and gives up instead of re-sending.
private bool requestAbandoned = false;

/// Shut down the receive side only.
enum shutRead = 0;

/// POSIX shutdown(2): close one or both directions of a socket.
extern (C) int shutdown(int fd, int how);

/++
Close the read side of the socket the current request waits on, so a
Ctrl-C reaches a model that has not answered yet: curl's wait wakes with
POLLHUP, perform returns an error, and the caller turns that into an
interrupted turn. A handler that only sets a flag would leave the
request stalled, because curl retries its interrupted reads. The fd
leaves the record with the shutdown: curl closes it on the way out and
the number can already name something else by the next interrupt.
+/
void abortInFlightRequest()
{
    requestAbandoned = true;
    if (requestSocket >= 0)
    {
        cast(void) shutdown(requestSocket, shutRead);
        requestSocket = -1;
    }
}

/// Env var that names the API key.
enum apiKeyEnv = "OPENAI_API_KEY";
/// Env var that names the provider base URL.
enum apiBaseEnv = "OPENAI_API_BASE";
/// Env var that names the model.
enum modelEnv = "MBAETE_MODEL";
/// Base URL used when nothing else sets one.
enum defaultApiBase = "http://127.0.0.1:8080/v1";
/// Key sent when no real one is configured.
enum localApiKey = "local";
/// Model used when nothing else sets one.
enum defaultModel = "qwen3.6-35b-a3b";
/// Completion cap used when nothing else sets one.
enum defaultMaxTokens = 4096;
/// Sampling temperature used when nothing else sets one.
enum defaultTemperature = 0.7;
/// Path appended to the base URL for chat completions.
enum completionPath = "/chat/completions";
/// Phobos defaults to 2 minutes of connection silence, which a cold model
/// load (2+ quiet minutes) trips. Keep both clocks generous instead.
enum idleTimeout = minutes(10);
/// Whole-request deadline; a stream slower than this is abandoned.
enum requestTimeout = minutes(30);
/// Transient-status retries: attempts after the first, so 3 sends worst case.
enum maxTransientRetries = 2;
/// First wait between transient retries; each retry doubles it up to the cap.
enum initialRetryDelay = dur!"msecs"(500);
/// Cap on the wait between transient retries.
enum maxRetryDelay = dur!"msecs"(8000);

/// What a reasoning effort may be, in the order /reasoning lists them.
/// `immutable` rather than an enum: the list is built once, not on use.
immutable string[] reasoningLevels = ["none", "minimal", "low", "medium", "high", "xhigh", "default"];
/// The effort that means "no effort": shown like any other, never sent.
enum defaultEffort = "default";
/// The model list hangs off the same base as the chat completions path.
enum modelsPath = "/models";
/// Rows the /model listing prints before the overflow line.
enum size_t modelListLimit = 30;
/// Models the not-found answer lists before it stops; the reference's
/// own cap for that list.
enum size_t modelMatchLimit = 20;
/// How long a fetched model catalog counts as current; the cache itself
/// is read at any age, this only gates the next fetch.
enum modelCatalogTTL = dur!"seconds"(300);
/// A hung catalog must not stall the command that asked for it.
enum modelFetchTimeout = dur!"seconds"(6);

/// One tool call the model asked for; arguments is the raw JSON text.
struct ToolCall
{
    /// Call id the provider assigned.
    string id;
    /// Name of the tool to run.
    string name;
    /// Raw JSON text of the call's arguments.
    string arguments;
}

/// One assistant turn: its text plus any tool calls it requested.
struct ChatReply
{
    /// Answer text of the turn.
    string content;
    /// Tool calls requested alongside the text.
    ToolCall[] toolCalls;
    /// Prompt tokens the provider reported, 0 when it reported none.
    long promptTokens;
    /// Prompt tokens served from the provider's cache.
    long cachedTokens;
}

/++
OpenAI-compatible chat provider. Defaults to local llama-swap when the
OPENAI_* env vars are unset, so mbaete runs offline out of the box.
POSTs directly instead of OpenAIClient.chatCompletion because openai-d's
response deserialization hard-requires fields local servers omit
(usage.audio_tokens).
+/
struct Provider
{
    /// Base URL of the provider, trailing path included.
    string apiBase;
    /// Key sent in the Authorization header.
    string apiKey;
    /// Model identifier requested per turn.
    string model;
    /// Completion cap per request.
    uint maxTokens = defaultMaxTokens;
    /// Sampling temperature per request.
    double temperature = defaultTemperature;
    /// Reasoning effort for the session; empty sends none and the
    /// provider's own default applies.
    string reasoningEffort;
    /// Response cache; null means every turn goes to the network.
    LLMCache cache;
    /// Masks credential tokens on the way out and undoes them on the way
    /// in; null sends everything in the clear and reads everything back.
    SecretShield shield;

    /// Empty overrides fall back to env vars, then local defaults; idup
    /// stores immutable copies that legally escape the scope parameters.
    this(scope const(string) model, scope const(string) baseUrl, scope const(string) key)
    {
        apiBase = baseUrl.length ? baseUrl.idup : environment.get(apiBaseEnv, defaultApiBase).idup;
        apiKey = key.length ? key.idup : environment.get(apiKeyEnv, localApiKey).idup;
        this.model = model.length ? model.idup : defaultModel;
    }

    /++
    One completion turn; caller owns the message history. A non-empty
    toolsJson array is attached as the request "tools", so the model can
    answer with tool calls.
    +/
    ChatReply chat(scope ChatMessage[] messages, JSONValue toolsJson = JSONValue.init)
    {
        // A shielded turn masks the tokens on a copy: the caller's history
        // keeps the real values, the provider sees the fakes.
        auto payload = shield is null ? messages.dup : shield.encryptMessages(messages);
        auto wire = chatCompletionRequest(model, payload, maxTokens, temperature);
        // An unset effort, and the level that means the same thing, stay
        // off the wire: the field defaults to "" and the serializer skips
        // empty defaults.
        if (reasoningEffort.length && reasoningEffort != defaultEffort)
            wire.reasoningEffort = reasoningEffort;
        auto requestJson = serializeJson(wire);
        auto request = parseJSON(requestJson);
        if (toolsJson.type == JSONType.array)
            request["tools"] = toolsJson;

        // A vision request never touches the cache: its key and its row
        // would both carry the base64 payload.
        const cacheable = shield is null
            && requestJson.indexOf(imageContentMarker) < 0;

        // A broken cache must not brick a run: a failed lookup, like a
        // miss, falls through to the network.
        if (cache !is null && cacheable)
        {
            try
            {
                auto found = cache.get(request);
                if (!found.isNull && cacheHitIsUsable(found.get))
                    return parseReply(replyEnvelope(found.get.message,
                            found.get.finishReason));
            }
            catch (CacheException)
            {
            }
        }

        auto http = HTTP();
        http.method = HTTP.Method.post;
        http.dataTimeout = idleTimeout;
        http.operationTimeout = requestTimeout;
        http.addRequestHeader("Authorization", "Bearer " ~ apiKey);
        http.addRequestHeader("Content-Type", "application/json");
        http.handle.onSocketOption(delegate(s, t) {
            requestSocket = cast(int) s;
            return 0;
        });
        char[] response = postWithRetry(() {
            requestAbandoned = false; // this send starts fresh
            scope (exit)
                requestSocket = -1;
            return rawPost(apiBase ~ completionPath, toJSON(request), http);
        });
        auto value = parseJSON(response);
        if (cache !is null && cacheable)
        {
            auto message = messageOf(value);
            if (message.type == JSONType.object)
            {
                try
                    cache.put(request, message, finishOf(value));
                catch (CacheException)
                {
                }
            }
        }
        auto reply = parseReply(value);
        if (shield !is null)
            decryptReply(shield, reply);
        return reply;
    }
}

/// The catalog behind /model and Tab: what the last fetch reported.
/// Reads never go to the network; only a listing or a switch fetches.
private string[] modelCatalogIds;
private MonoTime modelCatalogStamp; /// init marks "never fetched"

/// Read-only view for the completer: the ids the last fetch returned,
/// empty until something has fetched them.
string[] cachedModelIds()
{
    return modelCatalogIds;
}

/++
The provider's model ids: the cache when it was fetched within the TTL,
a fresh `GET {base}/models` otherwise. The TTL only gates the fetch, so
a cache at any age still answers a read. A failed fetch leaves the
cache as it was and raises, so a caller with a fallback (a typed id)
still has one.
+/
string[] listModelIds(const Provider provider)
{
    const fresh = modelCatalogIds.length
        && MonoTime.currTime - modelCatalogStamp < modelCatalogTTL;
    if (!fresh)
    {
        modelCatalogIds = fetchModelIds(provider);
        modelCatalogStamp = MonoTime.currTime;
    }
    return modelCatalogIds;
}

/++
The plain-text catalog listing /model prints with no picker to show:
the ids the server reports in the order the picker ranks them --
favorites first with a star, then the current one, then recents in
switch order, then the rest as the server listed them -- with the
current one marked and how many more there were once the rows run past
the limit. A prefs file that could not be parsed says so up top.
+/
string formatModelListing(const(string) apiBase, const(string)[] ids,
    const(string) current, ModelPrefs prefs)
{
    const favs = favoritesFor(prefs, apiBase);
    const recents = recentsFor(prefs, apiBase);

    // The picker's order: favorites, the current one, recents newest
    // first, then the catalog as the server listed it.
    string[] ranked;
    bool[string] placed;
    void place(const string id)
    {
        if (id !in placed)
        {
            placed[id] = true;
            ranked ~= id;
        }
    }
    foreach (const id; ids)
        if (canFind(favs, id))
            place(id);
    if (canFind(ids, current))
        place(current);
    foreach (const id; recents)
        if (canFind(ids, id))
            place(id);
    foreach (const id; ids)
        place(id);

    string[] lines;
    if (prefs.warning.length)
        lines ~= prefs.warning;
    lines ~= "models from " ~ apiBase ~ ":";
    size_t shown = ranked.length;
    if (shown > modelListLimit)
        shown = modelListLimit;
    foreach (const id; ranked[0 .. shown])
    {
        const mark = canFind(favs, id) ? "★" : " ";
        lines ~= "  " ~ mark ~ " " ~ id ~ (id == current ? " (current)" : "");
    }
    if (ranked.length > shown)
        lines ~= "  … " ~ format("%s", ranked.length - shown) ~ " more";
    lines ~= "switch with /model <id>";
    return lines.join("\n");
}

/++
Ask the provider which models it serves, reading `data[].id` out of the
reply. Anything but a 2xx or a body with no ids raises, which the
caller turns into its own message.
+/
private string[] fetchModelIds(const Provider provider)
{
    auto http = HTTP();
    http.method = HTTP.Method.get;
    http.dataTimeout = modelFetchTimeout;
    http.operationTimeout = modelFetchTimeout;
    http.addRequestHeader("Authorization", "Bearer " ~ provider.apiKey);
    char[] body;
    try
        body = rawGet(provider.apiBase ~ modelsPath, http);
    catch (CurlException e)
        throw new Exception(stableCurlText(e.msg)); // no handle address in a message
    auto value = parseJSON(body);
    auto data = optField(value, "data");
    if (data is null || data.type != JSONType.array)
        throw new Exception("no model list from " ~ provider.apiBase);
    string[] ids;
    foreach (const item; data.array)
    {
        auto id = optField(item, "id");
        if (id !is null && id.type == JSONType.string)
            ids ~= id.str;
    }
    if (!ids.length)
        throw new Exception("no model list from " ~ provider.apiBase);
    return ids;
}

/// Put the real values back into a reply, so tool dispatch and the
/// history see what the model was actually handed.
private void decryptReply(SecretShield shield, ref ChatReply reply)
{
    reply.content = shield.reverseKnown(reply.content);
    foreach (ref call; reply.toolCalls)
        call.arguments = shield.reverseKnown(call.arguments);
}

/++
Curl's error text ends in the handle address (`... on handle 7F3A...`),
which changes every run and tells a reader nothing; keep the reason.
+/
private string stableCurlText(const(string) msg)
{
    const at = msg.lastIndexOf(" on handle ");
    return at < 0 ? msg : msg[0 .. at];
}

/// What the serializers emit for an image part, wherever it sits in a
/// message's content.
enum imageContentMarker = `"type":"image_url"`;

/// Note left on a message whose image payload was dropped.
enum imageStrippedNote = " [image data removed: the model rejected it]";

/// True when any message carries an image part.
bool hasImageContent(const(ChatMessage)[] messages)
{
    foreach (const m; messages)
        if (serializeJson(m).indexOf(imageContentMarker) >= 0)
            return true;
    return false;
}

/// Index of the newest image-carrying message, -1 when there is none.
private long lastImageIndex(const(ChatMessage)[] messages)
{
    for (long i = cast(long) messages.length - 1; i >= 0; --i)
        if (serializeJson(messages[i]).indexOf(imageContentMarker) >= 0)
            return i;
    return -1;
}

/// True when an attached image has no assistant reply after it yet.
bool imagePending(const(ChatMessage)[] messages)
{
    const at = lastImageIndex(messages);
    if (at < 0)
        return false;
    foreach (m; messages[at + 1 .. $])
        if (m.role == "assistant")
            return false;
    return true;
}

/// Replace the newest image-carrying message with plain text, so an image
/// the model never got to answer still tells it what happened.
void replaceLastImageMessage(ref ChatMessage[] messages, const(string) text)
{
    const at = lastImageIndex(messages);
    if (at < 0)
        return;
    messages[at].role = "user";
    messages[at].content = ChatMessageContent(text);
}

/// Text parts of one message's content. The library helper is `const`
/// and its array-form visitor cannot bind there, so it returns nothing
/// for an image message; this reads mutable content instead, which is
/// what every caller holds.
private string allTextOf(ref ChatMessage m)
{
    import mir.algebraic : optionalMatch;
    import std.array : Appender;

    Appender!string appender;
    m.content.optionalMatch!(
        (string text) { appender.put(text); },
        (ChatUserMessageContentItem[] items)
        {
            foreach (item; items)
                item.optionalMatch!(
                    (ChatUserMessageTextContent textContent)
                    {
                        appender.put(textContent.text);
                    }
                );
        },
    );
    return appender.data;
}

/// Drop every image part, leaving the text and a note saying why.
void stripImageContent(ref ChatMessage[] messages, const(string) note)
{
    foreach (ref m; messages)
        if (serializeJson(m).indexOf(imageContentMarker) >= 0)
            m.content = ChatMessageContent(allTextOf(m) ~ note);
}

/// Statuses worth another send (openai-python recipe). The 400/413/422
/// refusals are not here: chatWithRetry answers those with a smaller view.
bool isTransientStatus(int status)
{
    return status == 408 || status == 409 || status == 429 || status >= 500;
}

/// Exponential backoff with 0-25% jitter, capped. Phobos exposes only the
/// status on a failed request, so a server's Retry-After cannot be honored.
Duration retryDelay(int attempt)
{
    long ms = initialRetryDelay.total!"msecs" * (1L << attempt);
    if (ms > maxRetryDelay.total!"msecs")
        ms = maxRetryDelay.total!"msecs";
    ms = cast(long)(ms * (0.75 + 0.25 * uniform01()));
    return dur!"msecs"(ms);
}

/++
POST with the body fed by a reader and the reply collected as raw bytes.

Phobos's `post()` transcodes the reply through the charset read off the
headers, defaulting to ISO-8859-1, so a JSON reply that carries no
`charset=` has its UTF-8 bytes re-encoded into mojibake. The API always
answers UTF-8, so the bytes are taken as they arrive.
+/
private char[] rawPost(const string url, const(char)[] body, HTTP http)
{
    char[] reply;
    auto remaining = body;
    http.contentLength = body.length;
    http.onSend = (void[] buf) {
        const take = buf.length < remaining.length ? buf.length : remaining.length;
        if (take == 0)
            return 0;
        buf[0 .. take] = cast(void[]) remaining[0 .. take]; // as Phobos's own sender does
        remaining = remaining[take .. $];
        return take;
    };
    http.onReceive = (ubyte[] chunk) {
        reply ~= cast(char[]) chunk;
        return chunk.length;
    };
    http.url = url;
    http.perform();
    ensureSuccess(http.statusLine.code, reply);
    return reply;
}

/++
GET with the reply collected as raw bytes. The charset rule rawPost
documents holds here too: a JSON reply with no `charset=` header would
otherwise be re-encoded into mojibake.
+/
private char[] rawGet(const string url, HTTP http)
{
    char[] reply;
    http.onReceive = (ubyte[] chunk) {
        reply ~= cast(char[]) chunk;
        return chunk.length;
    };
    http.url = url;
    http.perform();
    ensureSuccess(http.statusLine.code, reply);
    return reply;
}

/// Characters of a refusal body the exception carries; overflow
/// classification reads it, so a huge error page cannot bury the phrase
/// that matters (reference caps per-message content the same way).
enum refusalBodyCap = 2000;

/++
Raise when the reply was not a 2xx, naming the status the way the
caller's own message does and carrying up to `refusalBodyCap` characters
of the body, so a caller can tell an overflow refusal from any other
rejection without a second request.
+/
private void ensureSuccess(const int code, const(char)[] body = null)
{
    if (code < 200 || code > 299)
    {
        auto msg = "HTTP request returned status code " ~ format("%s", code);
        if (body !is null && body.length)
        {
            const take = body.length < refusalBodyCap ? body.length : refusalBodyCap;
            msg ~= ": " ~ stripControls(body[0 .. take].idup);
        }
        throw new HTTPStatusException(code, msg);
    }
}

/// Send once, retrying transient statuses. Ctrl-C (requestAbandoned)
/// cuts the wait short: an interrupted turn must not re-send. `pause`
/// is injectable so the wait window is testable.
private char[] postWithRetry(scope char[]delegate() send,
    void delegate(Duration) pause = null)
{
    if (pause is null)
        pause = (Duration total) {
            // Sliced so a Ctrl-C during the wait wakes within a beat.
            const until = MonoTime.currTime + total;
            while (!requestAbandoned && MonoTime.currTime < until)
                Thread.sleep(dur!"msecs"(50));
        };
    for (int attempt = 0;; ++attempt)
    {
        HTTPStatusException failure;
        try
            return send();
        catch (HTTPStatusException e)
            failure = e;
        catch (CurlException e)
            throw new Exception(stableCurlText(e.msg));
        if (requestAbandoned || attempt >= maxTransientRetries
            || !isTransientStatus(failure.status))
            throw failure;
        pause(retryDelay(attempt));
        if (requestAbandoned) // Ctrl-C landed during the wait
            throw failure;
    }
}

/// Flag beats config; the built-in default survives when neither is set.
/// NaN marks "unset" on both inputs.
double pickTemperature(double flag, double configValue)
{
    if (!isNaN(flag))
        return flag;
    if (!isNaN(configValue))
        return configValue;
    return defaultTemperature;
}

/// Either source turns the aggressive sanitizer on.
bool pickSanitize(bool flag, bool configValue)
{
    return flag || configValue;
}

/// Refusal statuses: the request itself was turned down.
private enum httpBadRequest = 400;
private enum httpPayloadTooLarge = 413;
private enum httpUnprocessableEntity = 422;

/++
True when the server refused the request itself, a prompt longer than the
model window among the reasons. Worth one attempt at a smaller size; the
response body is not read on failure, so the refusal is taken at face
value. Authentication, rate limits and server errors are not this.
+/
bool isRejectedRequest(int status)
{
    return status == httpBadRequest || status == httpPayloadTooLarge
        || status == httpUnprocessableEntity;
}

/++
A refusal that blames the request rather than its size, so one retry
with the images taken out is worth trying. A 413 is left to the context
sizing: an oversized prompt is not fixed by dropping an image.
+/
bool isImageStrippableRejection(int status)
{
    return status == httpBadRequest || status == httpUnprocessableEntity;
}

/++
Shape a stored assistant message back into a completion body, so a cache
hit goes through the same parse path as a live response.
+/
private JSONValue replyEnvelope(JSONValue message, const string finishReason)
{
    JSONValue[string] choice;
    choice["message"] = message;
    choice["finish_reason"] = JSONValue(finishReason);
    JSONValue[string] body;
    body["choices"] = JSONValue([JSONValue(choice)]);
    return JSONValue(body);
}

/// A hit is usable when it carries an object message; anything else reads
/// as a miss.
private bool cacheHitIsUsable(const CacheHit hit)
{
    return hit.message.type == JSONType.object;
}

/// The assistant message to store; null-typed when the body has none.
private JSONValue messageOf(JSONValue value)
{
    if (value.type != JSONType.object)
        return JSONValue.init;
    auto choices = "choices" in value.object;
    if (choices is null || choices.type != JSONType.array || choices.array.length == 0)
        return JSONValue.init;
    if (choices.array[0].type != JSONType.object)
        return JSONValue.init;
    auto message = "message" in choices.array[0].object;
    return message is null ? JSONValue.init : *message;
}

/// finish_reason as text; empty when the provider omits it.
private string finishOf(const JSONValue value)
{
    auto choices = optField(value, "choices");
    if (choices is null || choices.type != JSONType.array || choices.array.length == 0)
        return "";
    auto reason = optField(choices.array[0], "finish_reason");
    return reason !is null && reason.type == JSONType.string ? reason.str : "";
}

/// Optional field lookup: null when absent, so absent keys read as
/// "not provided" instead of throwing like direct indexing does.
private const(JSONValue)* optField(const(JSONValue) v, const(string) key)
{
    if (v.type != JSONType.object)
        return null;
    auto map = v.object;
    return key in map;
}

/// Pick text and tool calls out of a chat completion body. Malformed or
/// empty bodies raise JSONException/RangeError, which the REPL reports.
private ChatReply parseReply(const(JSONValue) value)
{
    ChatReply reply;
    // A gateway can answer 200 with an error object instead of choices;
    // its own first line beats the cryptic missing-choices key.
    if (auto err = optField(value, "error"))
    {
        const detail = err.type == JSONType.object ? optField(*err, "message") : err;
        if (detail !is null && detail.type == JSONType.string)
            throw new Exception("provider error: " ~ detail.str.splitLines[0]);
    }
    auto message = value["choices"][0]["message"];
    if (message.type != JSONType.object)
        return reply;

    // Usage is advisory: a gateway that omits it leaves both counts at 0,
    // which the caller reads as "not reported".
    auto usage = optField(value, "usage");
    if (usage !is null && usage.type == JSONType.object)
    {
        const prompt = optField(*usage, "prompt_tokens");
        if (prompt !is null && prompt.type == JSONType.integer)
            reply.promptTokens = prompt.integer;
        const details = optField(*usage, "prompt_tokens_details");
        if (details !is null && details.type == JSONType.object)
        {
            const cached = optField(*details, "cached_tokens");
            if (cached !is null && cached.type == JSONType.integer)
                reply.cachedTokens = cached.integer;
        }
    }

    auto content = optField(message, "content");
    if (content !is null && content.type == JSONType.string)
        reply.content = content.str;

    auto calls = optField(message, "tool_calls");
    if (calls !is null && calls.type == JSONType.array)
        foreach (call; calls.array)
        {
            ToolCall toolCall;
            auto id = optField(call, "id");
            if (id !is null && id.type == JSONType.string)
                toolCall.id = id.str;
            auto fn = optField(call, "function");
            if (fn !is null && fn.type == JSONType.object)
            {
                const fnName = optField(*fn, "name");
                if (fnName !is null && fnName.type == JSONType.string)
                    toolCall.name = fnName.str;
                const args = optField(*fn, "arguments");
                if (args !is null && args.type == JSONType.string)
                    toolCall.arguments = args.str;
            }
            reply.toolCalls ~= toolCall;
        }
    return reply;
}

version (unittest)
{
    @("isRejectedRequest flags refusals, not other failures")
    unittest
    {
        assert(isRejectedRequest(httpBadRequest));
        assert(isImageStrippableRejection(httpBadRequest)
            && isImageStrippableRejection(httpUnprocessableEntity));
        assert(!isImageStrippableRejection(httpPayloadTooLarge));
        assert(isRejectedRequest(httpPayloadTooLarge));
        assert(isRejectedRequest(httpUnprocessableEntity));
        assert(!isRejectedRequest(401) && !isRejectedRequest(404));
        assert(!isRejectedRequest(429) && !isRejectedRequest(500));
    }

    @("image parts are found, tracked and stripped")
    unittest
    {
        ChatMessage[] messages = [
            systemChatMessage("sys"),
            userChatMessageWithImages("[image] describe",
                ["data:image/png;base64,AAAA"]),
        ];
        assert(hasImageContent(messages));
        assert(!hasImageContent([userChatMessage("plain")]));
        assert(imagePending(messages)); // nothing has answered it yet
        messages ~= assistantChatMessage("a red square");
        assert(!imagePending(messages));

        // An answered image keeps its place; only the payload goes.
        stripImageContent(messages, imageStrippedNote);
        assert(!hasImageContent(messages));
        assert(allTextOf(messages[1]) == "[image] describe" ~ imageStrippedNote);
        assert(allTextOf(messages[2]) == "a red square");

        // A pending one is replaced outright, so the model learns why.
        ChatMessage[] pending = [
            userChatMessageWithImages("[image] describe", ["data:image/png;base64,AAAA"]),
        ];
        replaceLastImageMessage(pending, "[image] the provider refused it");
        assert(!hasImageContent(pending));
        assert(pending[0].role == "user");
        assert(allTextOf(pending[0]) == "[image] the provider refused it");
        assert(!imagePending(pending));
    }

    @("a 200 body with an error object reports the provider's own line")
    unittest
    {
        import std.algorithm.searching : canFind;
        auto body = parseJSON(`{"error": {"message": "model not found\nsecond line"}}`);
        auto e = collectException!Exception(parseReply(body));
        assert(e !is null && e.msg.canFind("model not found"));
        assert(!e.msg.canFind("second line"));
    }

    @("parseReply reads content and tool calls")
    unittest
    {
        auto textOnly = parseJSON(
            `{"choices":[{"message":{"role":"assistant","content":"hi"}}]}`);
        const r1 = parseReply(textOnly);
        assert(r1.content == "hi");
        assert(r1.toolCalls.length == 0);

        auto withCalls = parseJSON(`{"choices":[{"message":{`
                ~ `"role":"assistant","content":null,`
                ~ `"tool_calls":[`
                ~ `{"id":"call_1","type":"function",`
                ~ `"function":{"name":"read_file","arguments":"{\"file_path\":\"a.txt\"}"}},`
                ~ `{"id":"call_2","type":"function",`
                ~ `"function":{"name":"grep","arguments":"{}"}}]}}]}`);
        auto r2 = parseReply(withCalls);
        assert(r2.content == "");
        assert(r2.toolCalls.length == 2);
        assert(r2.toolCalls[0].id == "call_1");
        assert(r2.toolCalls[0].name == "read_file");
        assert(r2.toolCalls[0].arguments == `{"file_path":"a.txt"}`);
        assert(r2.toolCalls[1].name == "grep");
    }

    @("parseReply reads usage, and absent usage stays zero")
    unittest
    {
        auto withUsage = parseJSON(`{"choices":[{"message":{`
                ~ `"role":"assistant","content":"ok"}}],`
                ~ `"usage":{"prompt_tokens":1200,"completion_tokens":40,`
                ~ `"prompt_tokens_details":{"cached_tokens":900}}}`);
        const r = parseReply(withUsage);
        assert(r.content == "ok");
        assert(r.promptTokens == 1200);
        assert(r.cachedTokens == 900);

        const bare = parseReply(parseJSON(
            `{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`));
        assert(bare.promptTokens == 0);
        assert(bare.cachedTokens == 0);

        const noDetails = parseReply(parseJSON(
            `{"choices":[{"message":{"role":"assistant","content":"ok"}}],`
            ~ `"usage":{"prompt_tokens":50}}`));
        assert(noDetails.promptTokens == 50);
        assert(noDetails.cachedTokens == 0);
    }

    @("a cache hit replays through the live parse path")
    unittest
    {
        JSONValue message;
        message["role"] = JSONValue("assistant");
        message["content"] = JSONValue("cached answer");
        const hit = parseReply(replyEnvelope(message, "stop"));
        assert(hit.content == "cached answer");
        assert(hit.toolCalls.length == 0);
        assert(cacheHitIsUsable(CacheHit(message, "stop")));
        assert(!cacheHitIsUsable(CacheHit.init));
        assert(messageOf(JSONValue.init).type == JSONType.null_);
    }

    @("sampling settings resolve flag over config over default")
    unittest
    {
        assert(pickTemperature(0.2, 0.5) == 0.2);
        assert(pickTemperature(double.nan, 0.5) == 0.5);
        assert(pickTemperature(double.nan, double.nan) == defaultTemperature);
        assert(pickSanitize(true, false) && pickSanitize(false, true));
        assert(!pickSanitize(false, false));
    }

    @("aborting a request shuts its socket down")
    unittest
    {
        import std.socket : socketPair;

        auto pair = socketPair(); // shutdown() needs a socket, not a pipe
        requestSocket = cast(int) pair[0].handle;
        scope (exit)
        {
            requestSocket = -1;
            pair[0].close();
            pair[1].close();
        }
        abortInFlightRequest();
        assert(requestSocket == -1); // the shutdown spent the fd
        char[8] buf;
        assert(pair[0].receive(buf) == 0); // EOF: read side shut
        abortInFlightRequest(); // idle: nothing shut, nothing recorded
        assert(requestSocket == -1);
        requestAbandoned = false; // this test exercised shutdown, not the retry flag
    }

    @("parseReply tolerates a null content with no tool calls")
    unittest
    {
        const r = parseReply(parseJSON(`{"choices":[{"message":{}}]}`));
        assert(r.content == "");
        assert(r.toolCalls.length == 0);
    }

    @("transient statuses are 408, 409, 429 and 5xx only")
    unittest
    {
        assert(isTransientStatus(408) && isTransientStatus(409));
        assert(isTransientStatus(429) && isTransientStatus(500));
        assert(isTransientStatus(503) && isTransientStatus(599));
        assert(!isTransientStatus(400) && !isTransientStatus(413));
        assert(!isTransientStatus(422) && !isTransientStatus(404));
        assert(!isTransientStatus(301) && !isTransientStatus(200));
    }

    @("retry backoff grows exponentially with jitter and a cap")
    unittest
    {
        auto ms0 = retryDelay(0).total!"msecs";
        auto ms1 = retryDelay(1).total!"msecs";
        assert(ms0 >= 375 && ms0 <= 500, format("%s", ms0));
        assert(ms1 >= 750 && ms1 <= 1000, format("%s", ms1));
        auto ms9 = retryDelay(9).total!"msecs";
        assert(ms9 >= 6000 && ms9 <= 8000, format("%s", ms9)); // cap 8s x jitter 0.75..1
    }

    @("transient failures retry until the send succeeds")
    unittest
    {
        int calls;
        auto got = postWithRetry(() {
            if (++calls < 3)
                throw new HTTPStatusException(503, "unavailable");
            return cast(char[]) "ok";
        });
        assert(got == "ok");
        assert(calls == 3);
    }

    @("a refusal is thrown on the first attempt")
    unittest
    {
        int calls;
        auto e = collectException!HTTPStatusException(postWithRetry(() {
                ++calls;
                throw new HTTPStatusException(400, "bad request");
                return cast(char[]) null; // types the delegate; unreachable
            }));
        assert(e !is null && e.status == 400);
        assert(calls == 1);
    }

    @("ctrl-c during the backoff wait prevents the re-send")
    unittest
    {
        int calls;
        auto e = collectException!HTTPStatusException(postWithRetry(() {
                ++calls;
                throw new HTTPStatusException(503, "unavailable");
                return cast(char[]) null;
            }, (Duration) { requestAbandoned = true; }));
        assert(e !is null && e.status == 503);
        assert(calls == 1, "the wait saw Ctrl-C, so no second send");
        requestAbandoned = false;
    }

    @("an abandoned request is never re-sent")
    unittest
    {
        int calls;
        auto e = collectException!HTTPStatusException(postWithRetry(() {
                ++calls;
                requestAbandoned = true; // Ctrl-C lands during the wait
                throw new HTTPStatusException(429, "slow down");
                return cast(char[]) null; // types the delegate; unreachable
            }));
        assert(e !is null && e.status == 429);
        assert(calls == 1);
        requestAbandoned = false; // leave the module clean for other tests
    }

    @("a reply's UTF-8 bytes reach the parser untouched")
    unittest
    {
        import std.socket : InternetAddress, TcpSocket;
        import std.conv : to;
        import core.thread : Thread;

        // A server that answers with raw UTF-8 and no charset= header.
        immutable payload = "A \xe2\x80\x94 B";
        immutable body = "{\"content\":\"" ~ payload ~ "\"}";
        auto listener = new TcpSocket;
        listener.bind(new InternetAddress("127.0.0.1", 0));
        listener.listen(1);
        const port = (cast(InternetAddress) listener.localAddress).port;
        auto worker = new Thread({
            scope (exit)
                listener.close();
            auto client = listener.accept();
            scope (exit)
                client.close();
            char[4096] buf;
            string request;
            while (request.length < 4096)
            {
                const got = client.receive(buf);
                if (got <= 0)
                    break;
                request ~= buf[0 .. got];
                const headerEnd = request.indexOf("\r\n\r\n");
                if (headerEnd < 0)
                    continue;
                // Stop once the whole body has arrived.
                const declared = request.indexOf("Content-Length: ");
                if (declared >= 0
                    && request.length >= headerEnd + 4
                        + request[declared .. $].splitLines[0]["Content-Length: ".length .. $].to!size_t)
                    break;
            }
            immutable head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                ~ "Content-Length: " ~ body.length.to!string ~ "\r\nConnection: close\r\n\r\n";
            client.send(cast(const(void)[]) (head ~ body));
        });
        worker.start();
        scope (exit)
            worker.join();

        auto http = HTTP();
        http.method = HTTP.Method.post;
        const reply = rawPost("http://127.0.0.1:" ~ port.to!string ~ "/v1/chat/completions",
            "{}", http);
        assert(reply.length == body.length, "the reply was transcoded or truncated");
        assert(reply == body, "expected raw UTF-8, got mojibake");
    }
}

version (unittest)
{
    import std.conv : to;
    import std.socket : InternetAddress, TcpSocket;

    /++
    A one-shot stub server for the tests below: it binds an ephemeral
    port, answers the next request with `reply`, and keeps the request
    it received. Start it, read `port`, make the call, then `join` --
    which is safe to call twice so a failing test can still wait on it.
    +/
    private final class StubServer
    {
        ushort port; /// where the stub listens
        string request; /// headers and body, as they arrived
        private Thread worker;
        private bool joined;

        this(const string reply)
        {
            auto listener = new TcpSocket;
            listener.bind(new InternetAddress("127.0.0.1", 0));
            listener.listen(1);
            port = (cast(InternetAddress) listener.localAddress).port;
            worker = new Thread({
                scope (exit)
                    listener.close();
                auto client = listener.accept();
                scope (exit)
                    client.close();
                char[8192] buf;
                while (true)
                {
                    const got = client.receive(buf);
                    if (got <= 0)
                        break;
                    request ~= buf[0 .. got];
                    const headerEnd = request.indexOf("\r\n\r\n");
                    if (headerEnd < 0)
                        continue;
                    const declared = request.indexOf("Content-Length: ");
                    if (declared < 0)
                        break;
                    const want = request[declared .. $]
                        .splitLines[0]["Content-Length: ".length .. $].to!size_t;
                    if (request.length >= headerEnd + 4 + want)
                        break;
                }
                immutable head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                    ~ "Content-Length: " ~ reply.length.to!string
                    ~ "\r\nConnection: close\r\n\r\n";
                client.send(cast(const(void)[]) (head ~ reply));
            });
            worker.start();
        }

        /// Wait for the exchange to finish; repeat calls are no-ops.
        void join()
        {
            if (joined)
                return;
            joined = true;
            worker.join();
        }
    }

    /// Leave the catalog cache the way a fresh process finds it.
    private void resetModelCatalog()
    {
        modelCatalogIds = null;
        modelCatalogStamp = MonoTime.init;
    }

    @("a set reasoning effort rides on the wire, an unset one never does")
    unittest
    {
        immutable body = `{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`;

        auto withEffort = new StubServer(body);
        scope (exit)
            withEffort.join();
        auto eager = Provider("m", "http://127.0.0.1:" ~ withEffort.port.to!string ~ "/v1", "k");
        eager.reasoningEffort = "high";
        assert(eager.chat([userChatMessage("hi")]).content == "ok");
        withEffort.join();
        assert(withEffort.request.indexOf(`"reasoning_effort":"high"`) >= 0,
            "the effort never reached the request: " ~ withEffort.request);

        auto unset = new StubServer(body);
        scope (exit)
            unset.join();
        auto plain = Provider("m", "http://127.0.0.1:" ~ unset.port.to!string ~ "/v1", "k");
        assert(plain.chat([userChatMessage("hi")]).content == "ok");
        unset.join();
        assert(unset.request.indexOf("reasoning_effort") < 0,
            "an unset effort must stay off the wire: " ~ unset.request);
    }

    @("the listing marks the current id and counts what ran past the limit")
    unittest
    {
        import std.algorithm.searching : canFind;

        string[] ids;
        foreach (i; 0 .. modelListLimit + 5)
            ids ~= format("m%s", i);
        const text = formatModelListing("http://127.0.0.1:8080/v1", ids, "m3",
            ModelPrefs.init);
        assert(text.canFind("models from http://127.0.0.1:8080/v1:"));
        assert(text.canFind("    m3 (current)"));
        assert(text.canFind("    m29"), "rows are printed up to the limit");
        assert(!text.canFind("m30"), "the rows past the limit are not printed");
        assert(text.canFind("  … 5 more"));
        assert(text.canFind("switch with /model <id>"));

        // A short list has neither an overflow line nor a stray marker.
        assert(formatModelListing("http://x/v1", ["a", "b"], "",
                ModelPrefs.init)
            == "models from http://x/v1:\n    a\n    b\n"
            ~ "switch with /model <id>");
    }

    @("the listing pins favorites with a star, then current, then recents")
    unittest
    {
        const base = "http://p/v1";
        ModelPrefs prefs;
        prefs.favorites[base] = ["gamma"];
        prefs.recents[base] = ["delta", "alpha"];

        const text = formatModelListing(base,
            ["alpha", "beta", "gamma", "delta", "epsilon"], "beta", prefs);
        assert(text == "models from http://p/v1:\n"
            ~ "  ★ gamma\n"
            ~ "    beta (current)\n"
            ~ "    delta\n"
            ~ "    alpha\n"
            ~ "    epsilon\n"
            ~ "switch with /model <id>", text);

        // A prefs file that could not be parsed says so above the rows.
        prefs.warning = "ignoring malformed /tmp/models.toml: bad";
        assert(formatModelListing(base, ["gamma"], "gamma", prefs)
            .indexOf("ignoring malformed") == 0);
    }

    @("the catalog is fetched once and read from the cache after that")
    unittest
    {
        resetModelCatalog();
        auto server = new StubServer(`{"data":[{"id":"alpha"},{"id":"beta"}]}`);
        scope (exit)
            server.join();
        auto provider = Provider("m", "http://127.0.0.1:" ~ server.port.to!string ~ "/v1", "k");

        assert(listModelIds(provider) == ["alpha", "beta"]);
        server.join();
        assert(server.request.indexOf("GET /v1/models HTTP/") >= 0, server.request);
        assert(server.request.indexOf("Authorization: Bearer k") >= 0, server.request);
        assert(cachedModelIds() == ["alpha", "beta"], "the listing filled the cache");

        // The next read comes from the cache, so the dead server does not
        // matter: a refetch would raise instead of answering.
        assert(listModelIds(provider) == ["alpha", "beta"]);
    }

    @("a failed catalog fetch leaves the cache it already had")
    unittest
    {
        resetModelCatalog();
        // A port nothing is listening on, so the fetch is refused outright.
        auto probe = new TcpSocket;
        probe.bind(new InternetAddress("127.0.0.1", 0));
        const dead = (cast(InternetAddress) probe.localAddress).port;
        probe.close();
        auto provider = Provider("m", "http://127.0.0.1:" ~ dead.to!string ~ "/v1", "k");

        assert(collectException!Exception(listModelIds(provider)) !is null);
        assert(!cachedModelIds().length, "a failed fetch stores nothing");

        // A fresh cache answers anyway: the TTL gates fetching, not reading.
        modelCatalogIds = ["seed"];
        modelCatalogStamp = MonoTime.currTime;
        assert(listModelIds(provider) == ["seed"]);
    }

    @("a refusal carries its body, clipped and stripped, for classification")
    unittest
    {
        import std.array : replicate;

        // The overflow classification reads this body off the message.
        const overflow = collectException!HTTPStatusException(
            ensureSuccess(httpPayloadTooLarge,
                `{"error":{"message":"This model's maximum context length is 8192 tokens"}}`));
        assert(overflow !is null && overflow.status == httpPayloadTooLarge);
        assert(overflow.msg.indexOf("maximum context length") >= 0);

        // Control characters cannot reach a terminal through the message.
        const dirty = collectException!HTTPStatusException(
            ensureSuccess(httpBadRequest, "bad\x1b[31mrequest\r\n"));
        assert(dirty.msg.indexOf('\x1b') < 0 && dirty.msg.indexOf('\r') < 0);

        // A body past the cap is cut to it; no body stays status-only.
        const prefix = "HTTP request returned status code 400: ";
        const over = collectException!HTTPStatusException(
            ensureSuccess(httpBadRequest, "y".replicate(refusalBodyCap + 50)));
        assert(over.msg.length == prefix.length + refusalBodyCap);
        assert(collectException!HTTPStatusException(ensureSuccess(404)).msg
            == "HTTP request returned status code 404");
    }
}
