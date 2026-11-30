module mbaete.app;

import std.format : format;
import std.json : JSONValue, parseJSON;
import std.process : environment;
import std.stdio;
import std.file : getcwd;
import std.string : indexOf, strip;
import std.net.curl : HTTPStatusException;
import openai;
import mbaete.cache : openCache;
import mbaete.context : FittedRequest, budgetFor, estimateBytes, fitRequest;
import mbaete.cli : CliError, CliOptions, helpText, parseCli, taskFromInput;
import mbaete.config : findProjectRoot, loadConfig;
import mbaete.loopguard : LoopGuard, isMutatingTool;
import mbaete.provider;
import mbaete.sanitize : sanitizeThinking, stripLeakedHeads;
import mbaete.session : appendHistory, formatContinuePrompt, loadContinue, writeContinue;
import mbaete.tools : ToolContext, dispatch, expandTilde, realPathOf, toolSchemas;

enum systemPrompt = "You are AI-assistant, a terse CLI coding assistant.";
enum resultPreviewChars = 200;
/// A refused request retries once at a quarter of the budget, leaving
/// fitRequest room to cut before it sends again.
enum contextRetryDivisor = 4;
/// REPL prompt prefix for model text; task mode uses none.
enum echoPrefix = "model> ";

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

    // Input surface first: piped stdin is the task unless --repl asks
    // for the interactive session. An empty stream exits before any
    // state (config, continue file) is touched.
    auto piped = opts.repl || stdinIsTty() ? null : readStdinTask();
    auto task = taskFromInput(opts.positional, piped, opts.repl);
    if (task !is null && !task.length)
        return 0;

    auto cfg = loadConfig(getcwd());
    auto modelArg = opts.model.length ? opts.model : environment.get(modelEnv, cfg.model);
    auto provider = Provider(modelArg, opts.baseUrl.length ? opts.baseUrl : cfg.baseUrl,
        opts.apiKey.length ? opts.apiKey : cfg.apiKey);
    provider.temperature = pickTemperature(opts.temperature, cfg.temperature);
    // Either source turns the aggressive sanitizer on; the light head pass
    // always runs inside runTurns.
    const cleanThinking = pickSanitize(opts.sanitizeThinking, cfg.sanitizeThinking);
    const contextBudget = budgetFor(cfg.contextWindow);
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

    // The response cache opens once per run. One that will not open must
    // not stop the run: the failure only disables caching.
    if (!opts.noCache && cfg.cache)
    {
        try
            provider.cache = openCache(ctx.baseDir, cfg.cacheDir);
        catch (Exception e)
            stderr.writeln("cache disabled: ", e.msg);
    }
    scope (exit)
        if (provider.cache !is null)
            provider.cache.close();
    // A continue file from a previous run loads once and is deleted, so
    // its state rides in the system prompt for this session only.
    auto resume = loadContinue(ctx.baseDir);
    auto systemText = resume.length
        ? systemPrompt ~ "\n\n" ~ formatContinuePrompt(resume) : systemPrompt;
    ChatMessage[] messages = [systemChatMessage(systemText)];

    if (task !is null)
        return runTask(task, provider, messages, schemas, ctx, opts.maxTurns,
            contextBudget, TurnView(stderr, "", cleanThinking));

    writeln("mbaete [", provider.model, "] (Ctrl-D to quit)");

    while (true)
    {
        write("user> ");
        stdout.flush();
        auto line = readln();
        if (line is null || line.length == 0)
        {
            // Exit carries the session state into the next start.
            if (messages.length > 1)
                writeContinue(ctx.baseDir, messages);
            return 0;
        }
        auto question = line.strip;
        if (!question.length)
            continue;

        messages ~= userChatMessage(question);
        try
        {
            auto answer = runTurns(provider, messages, schemas, ctx,
                opts.maxTurns, contextBudget, TurnView(stdout, echoPrefix, cleanThinking));
            if (answer.length)
            {
                writeln("model> ", answer);
                appendHistory(ctx.baseDir, question, answer);
            }
            else
                writeContinue(ctx.baseDir, messages); // turn cap: no answer
        }
        catch (Exception e)
            writeln("error: ", e.msg);
    }
}

/++
Where a run reports progress, how model text is echoed, and whether the
aggressive sanitizer runs. Bundled so runTurns takes one typed argument
instead of three positional ones that say nothing at the call site.
+/
struct TurnView
{
    /// Where tool and intermediate lines go (stderr in task mode).
    File progress;
    /// Prefix on echoed model text; empty in task mode.
    string echoPrefix;
    /// Run the full sanitizer instead of the light head pass.
    bool cleanThinking;
}

/++
One-shot run: progress (tool lines, intermediate text, errors) goes to
stderr and only the final answer reaches stdout, so the result pipes
cleanly into other commands. Exits 1 when no answer came back.
+/
private int runTask(const(string) task, ref Provider provider,
    ref ChatMessage[] messages, JSONValue schemas, const ToolContext ctx,
    uint maxTurns, size_t contextBudget, TurnView view)
{
    messages ~= userChatMessage(task);
    string answer;
    try
        answer = runTurns(provider, messages, schemas, ctx, maxTurns, contextBudget, view);
    catch (Exception e)
    {
        stderr.writeln("error: ", e.msg);
        return 1;
    }
    if (!answer.length)
    {
        writeContinue(ctx.baseDir, messages);
        return 1;
    }
    appendHistory(ctx.baseDir, task, answer);
    writeln(answer);
    return 0;
}

/++
Drive the model until it answers without tool calls or the turn cap hits.
Assistant text is sanitized on the way in, so neither history nor the
printed answer carries leaked markers. Every requested tool runs through
dispatch, and both the assistant turn and each tool result land in the
history the next request sends. A repeat-loop guard spans this request
only: the third identical call comes back as an error result instead of
running. Every request is first sized to contextBudget; what one
request holds back is still history for the next. Progress goes to
view.progress (view.echoPrefix prefixes
intermediate text); the final answer is returned unprinted, or empty when
the cap hit first.
+/
private string runTurns(ref Provider provider, ref ChatMessage[] messages,
    JSONValue schemas, const ToolContext ctx, uint maxTurns,
    size_t contextBudget, TurnView view)
{
    LoopGuard guard;
    foreach (turn; 0 .. maxTurns)
    {
        auto reply = chatWithRetry(provider, messages, schemas, contextBudget, view);
        reply.content = view.cleanThinking ? sanitizeThinking(reply.content)
            : stripLeakedHeads(reply.content);

        if (reply.toolCalls.length == 0)
        {
            messages ~= assistantChatMessage(reply.content);
            return reply.content; // caller prints, per its stream
        }

        if (reply.content.length)
            view.progress.writeln(view.echoPrefix, reply.content);

        ChatMessage assistant;
        assistant.role = "assistant";
        assistant.content = ChatMessageContent(reply.content);
        foreach (call; reply.toolCalls)
            assistant.toolCalls ~= ChatMessageToolCall(call.id,
                ChatMessageFunctionCall(call.name, call.arguments));
        messages ~= assistant;

        foreach (call; reply.toolCalls)
        {
            const verdict = guard.inspect(call.name, call.arguments,
                isMutatingTool(call.name));
            auto result = verdict.suppress ? verdict.reason : runTool(call, ctx);
            view.progress.writeln("tool> ", call.name, ":", previewOf(result));
            messages ~= toolChatMessage(call.name, result, call.id);
        }
    }
    view.progress.writeln("error: stopped after ", maxTurns, " turns with tool calls");
    return "";
}

/++
One chat call with its sizing. A refusal (400/413/422: a prompt longer
than the window among the reasons) is sent once more at a quarter of the
budget, which holds back more turns and shrinks what is left. When that
view sizes the same as the refused one there is nothing left to cut, so
the refusal surfaces instead of being repeated.
+/
private ChatReply chatWithRetry(ref Provider provider, ChatMessage[] messages,
    JSONValue schemas, size_t contextBudget, TurnView view)
{
    void report(const FittedRequest fitted)
    {
        if (fitted.prunedResults || fitted.droppedMessages || !fitted.fits)
            view.progress.writeln("context> ", fitted.prunedResults,
                " tool results pruned, ", fitted.droppedMessages,
                " messages held back", fitted.fits ? "" : "; still over budget");
    }

    auto request = fitRequest(messages, contextBudget);
    report(request);
    try
        return provider.chat(request.messages, schemas);
    catch (HTTPStatusException e)
    {
        if (!isRejectedRequest(e.status))
            throw e;
        auto smaller = fitRequest(messages, contextBudget / contextRetryDivisor);
        if (estimateBytes(smaller.messages) == estimateBytes(request.messages))
            throw e; // nothing left to cut; the refusal would repeat
        report(smaller);
        view.progress.writeln("context> request refused (", e.status,
            "), one retry with a smaller view");
        return provider.chat(smaller.messages, schemas);
    }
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

version (Posix)
{
    import core.sys.posix.unistd : STDIN_FILENO, isatty;

    /// Piped stdin means "the task comes from it"; a terminal means REPL.
    private bool stdinIsTty()
    {
        return isatty(STDIN_FILENO) != 0;
    }
}
else
{
    private bool stdinIsTty()
    {
        return true;
    }
}

/// Whole stdin as one task text; empty when nothing was piped.
private string readStdinTask()
{
    string all = "";
    while (true)
    {
        auto line = readln();
        if (line is null)
            break;
        all ~= line;
    }
    return all;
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
