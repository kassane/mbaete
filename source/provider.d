module mbaete.provider;

import std.math : isNaN;
import std.net.curl : post, HTTP;
import core.time : minutes;
import std.json : JSONType, JSONValue, parseJSON, toJSON;
import std.process : environment;
import mir.ser.json : serializeJson;
import openai;
import mbaete.cache : CacheException, CacheHit, LLMCache;

/// The socket a request is blocked on, -1 when none is in flight.
private int requestSocket = -1;

/// Shut down the receive side only.
enum shutRead = 0;

extern (C) int shutdown(int fd, int how);

/++
Close the read side of the socket the current request waits on, so a
Ctrl-C reaches a model that has not answered yet: curl's wait wakes with
POLLHUP, perform returns an error, and the caller turns that into an
interrupted turn. A handler that only sets a flag would leave the
request stalled, because curl retries its interrupted reads.
+/
void abortInFlightRequest()
{
    if (requestSocket >= 0)
        shutdown(requestSocket, shutRead);
}

enum apiKeyEnv = "OPENAI_API_KEY";
enum apiBaseEnv = "OPENAI_API_BASE";
enum modelEnv = "MBAETE_MODEL";
enum defaultApiBase = "http://127.0.0.1:8080/v1";
enum localApiKey = "local";
enum defaultModel = "qwen3.6-35b-a3b";
enum defaultMaxTokens = 4096;
enum defaultTemperature = 0.7;
enum completionPath = "/chat/completions";
/// Phobos defaults to 2 minutes of connection silence, which a cold model
/// load (2+ quiet minutes) trips. Keep both clocks generous instead.
enum idleTimeout = minutes(10);
enum requestTimeout = minutes(30);

/// One tool call the model asked for; arguments is the raw JSON text.
struct ToolCall
{
    string id;
    string name;
    string arguments;
}

/// One assistant turn: its text plus any tool calls it requested.
struct ChatReply
{
    string content;
    ToolCall[] toolCalls;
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
    string apiBase;
    string apiKey;
    string model;
    uint maxTokens = defaultMaxTokens;
    double temperature = defaultTemperature;
    /// Response cache; null means every turn goes to the network.
    LLMCache cache;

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
        auto request = parseJSON(
            serializeJson(chatCompletionRequest(model, messages.dup, maxTokens, temperature)));
        if (toolsJson.type == JSONType.array)
            request["tools"] = toolsJson;

        // A broken cache must not brick a run: a failed lookup, like a
        // miss, falls through to the network.
        if (cache !is null)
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
        char[] response;
        try
            response = post(apiBase ~ completionPath, toJSON(request), http);
        finally
            requestSocket = -1;
        auto value = parseJSON(response);
        if (cache !is null)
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
        return parseReply(value);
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
    auto message = value["choices"][0]["message"];
    if (message.type != JSONType.object)
        return reply;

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
                auto fnName = optField(*fn, "name");
                if (fnName !is null && fnName.type == JSONType.string)
                    toolCall.name = fnName.str;
                auto args = optField(*fn, "arguments");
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
        assert(isRejectedRequest(httpPayloadTooLarge));
        assert(isRejectedRequest(httpUnprocessableEntity));
        assert(!isRejectedRequest(401) && !isRejectedRequest(404));
        assert(!isRejectedRequest(429) && !isRejectedRequest(500));
    }

    @("parseReply reads content and tool calls")
    unittest
    {
        auto textOnly = parseJSON(
            `{"choices":[{"message":{"role":"assistant","content":"hi"}}]}`);
        auto r1 = parseReply(textOnly);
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
        char[8] buf;
        assert(pair[0].receive(buf) == 0); // EOF: read side shut
        abortInFlightRequest(); // idle: nothing to shut
    }

    @("parseReply tolerates a null content with no tool calls")
    unittest
    {
        auto r = parseReply(parseJSON(`{"choices":[{"message":{}}]}`));
        assert(r.content == "");
        assert(r.toolCalls.length == 0);
    }
}
