module mbaete.app;

import std.format : format;
import std.json : JSONValue, parseJSON;
import std.process : environment;
import std.stdio;
import std.file : getcwd;
import std.string : indexOf;
import openai;
import mbaete.cli : CliError, CliOptions, helpText, parseCli;
import mbaete.config : findProjectRoot, loadConfig;
import mbaete.provider;
import mbaete.tools : ToolContext, dispatch, expandTilde, realPathOf, toolSchemas;

enum systemPrompt = "You are AI-assistant, a terse CLI coding assistant.";
enum resultPreviewChars = 200;

int main(string[] args)
{
    CliOptions opts;
    try
        opts = parseCli(args);
    catch (CliError e)
        {
            stderr.writeln("error: ", e.msg);
            stderr.writeln("run 'mbaete --help' for usage");
            return 1;
        }
    if (opts.helpRequested)
    {
        writeln(helpText);
        return 0;
    }

    auto cfg = loadConfig(getcwd());
    auto modelArg = opts.model.length ? opts.model : environment.get(modelEnv, cfg.model);
    auto provider = Provider(modelArg, opts.baseUrl.length ? opts.baseUrl : cfg.baseUrl,
        opts.apiKey.length ? opts.apiKey : cfg.apiKey);
    auto schemas = toolSchemas(opts.maxOutputLines);
    auto ctx = ToolContext(findProjectRoot(getcwd()), opts.filesMode);
    ctx.maxOutputBytes = cast(size_t) opts.maxOutputKb * 1024;
    ctx.maxReadLines = opts.maxOutputLines;
    foreach (dir; opts.addDirs)
    {
        auto root = realPathOf(expandTilde(dir));
        ctx.extraReadRoots ~= root;
        ctx.extraWriteRoots ~= root;
    }
    foreach (dir; opts.addDirRo)
        ctx.extraReadRoots ~= realPathOf(expandTilde(dir));
    ChatMessage[] messages = [systemChatMessage(systemPrompt)];
    writeln("mbaete [", provider.model, "] (Ctrl-D to quit)");

    while (true)
    {
        write("user> ");
        stdout.flush();
        auto line = readln();
        if (line is null || line.length == 0)
            return 0;

        messages ~= userChatMessage(line);
        try
            runTurns(provider, messages, schemas, ctx, opts.maxTurns);
        catch (Exception e)
            writeln("error: ", e.msg);
    }
}

/++
Drive the model until it answers without tool calls or the turn cap hits.
Every requested tool runs through dispatch, and both the assistant turn
and each tool result land in the history the next request sends.
+/
private void runTurns(ref Provider provider, ref ChatMessage[] messages,
    JSONValue schemas, const ToolContext ctx, uint maxTurns)
{
    foreach (turn; 0 .. maxTurns)
    {
        auto reply = provider.chat(messages, schemas);

        if (reply.toolCalls.length == 0)
        {
            writeln("model> ", reply.content);
            messages ~= assistantChatMessage(reply.content);
            return;
        }

        if (reply.content.length)
            writeln("model> ", reply.content);

        ChatMessage assistant;
        assistant.role = "assistant";
        assistant.content = ChatMessageContent(reply.content);
        foreach (call; reply.toolCalls)
            assistant.toolCalls ~= ChatMessageToolCall(call.id,
                ChatMessageFunctionCall(call.name, call.arguments));
        messages ~= assistant;

        foreach (call; reply.toolCalls)
        {
            auto result = runTool(call, ctx);
            writeln("tool> ", call.name, ":", previewOf(result));
            messages ~= toolChatMessage(call.name, result, call.id);
        }
    }
    writeln("error: stopped after ", maxTurns, " turns with tool calls");
}

/// Dispatch one call. Malformed argument JSON becomes an error result the
/// model sees, so a bad call costs one turn instead of killing the run.
private string runTool(const ToolCall call, const ToolContext ctx)
{
    JSONValue args;
    if (!call.arguments.length)
        args = parseJSON("{}");
    else
    {
        try
            args = parseJSON(call.arguments);
        catch (Exception e)
            return format("error: tool arguments are not valid JSON: %s", e.msg);
    }
    return dispatch(call.name, args, ctx, call.id);
}

/// First line of a tool result, clipped: enough to follow the run in the
/// terminal without dumping whole files into the scrollback.
private string previewOf(const(string) result)
{
    auto end = indexOf(result, '\n');
    auto first = end < 0 ? result : result[0 .. end];
    if (first.length > resultPreviewChars)
        first = first[0 .. resultPreviewChars] ~ "...";
    return first;
}
