/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.app;

import std.algorithm : any, canFind, sort, startsWith;
import std.array : join, replicate, split;
import std.conv : ConvException, to;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.process : environment;
import std.stdio;

import core.stdc.errno : EINTR, errno;
import core.stdc.stdlib : exit;
import core.sys.posix.fcntl : F_GETFL, F_SETFL, O_NONBLOCK, fcntl;
import core.sys.posix.signal : SIGINT, SIGTERM, sigaction, sigaction_t;
import core.sys.posix.termios : TCIFLUSH, tcflush;
import core.sys.posix.unistd : STDIN_FILENO, read;
import core.atomic : atomicLoad, atomicStore;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs;
import std.file : getcwd, isDir;
import std.path : buildPath;
import std.string : indexOf, splitLines, strip, toLower;
import std.net.curl : HTTPStatusException;
import std.datetime : Clock, DayOfWeek;
import std.datetime.stopwatch : AutoStart, StopWatch;
import openai;
import mbaete.cache : openCache;
import mbaete.command : copyToClipboard, resolveCommands, runCommandCall,
    runShellToolName;
import mbaete.completer : completions;
import mbaete.snapshot : SnapshotState;
import mbaete.spinner : Spinner;
import mbaete.context : FittedRequest, budgetFor, bytesPerToken, compactHistory,
    dropMiddleTurns, estimateBytes, fitRequest, looksLikeContextOverflow;
import mbaete.customcmd : runCustomCommand;
import mbaete.goal : GoalState, GoalStatus, completeGoalTool,
    goalCompletedText, goalDefaultMaxTurns, handleGoal;
import mbaete.cli : CliError, CliOptions, commandsAll, commandsNone, defaultMaxTurns,
    helpText, parseCli, productName, taskFromInput, versionString;
import mbaete.config : Config, LlmSnapshot, Profile, effectiveLlm,
    findProjectRoot, llmSnapshot, loadConfig, profileCliSource,
    profileListText, profileSwitchText, profileUnknownText, resolveProfile,
    runtimeDirName;
import mbaete.secrets : SecretShield;
import mbaete.input : CommandOutcome, ParsedInput, SimplifyLens, btwAbortText, btwCommand,
    btwNeedsTty, btwUsage, commandHelp, compactDropFlag, continueCommand,
    continueHistoryLabel, goalCommand, initAbortText, initCommand, initEnrichPrompt,
    initPassLabel, initPrompt, initRetryAbortText, initRetryLabel,
    initRetryPrompt, initWritePrompt, isCommandScript, learnCommand,
    learnPrompt, loopCommand, parseInputLine, replOnlyCommand, replOnlyText,
    simplifyAbortText, simplifyCommand, simplifyLenses, simplifyMainPrompt,
    simplifyReportsText, simplifyReviewerMaxTurns, simplifyReviewerPrompt,
    simplifyReviewerSystem, simplifyReviewerTools, trimSimplifyReport,
    unknownCommandText;
import mbaete.lineedit : LineReader, ReadEnd, inputHistoryPath;
import mbaete.loopguard : LoopGuard, isMutatingTool;
import mbaete.loops : LoopPlan, LoopRegistration, doubleTapWindowMs,
    formatLoopDuration, loopErrorText, loopFastIntervalSeconds,
    loopHourSeconds, loopPromptPreview, loopSlashBodyError, loopTag,
    maxActiveLoops, parseLoopArgs;
import mbaete.memory : loadMemory;
import mbaete.mcp : McpClient, cleanupStaleOutputs, normalizeRoots, workspaceRoots;
import mbaete.modelprefs : completionPool, favoriteToggleText, loadPrefs,
    recordRecent, toggleFavorite;
import mbaete.provider;
import mbaete.sanitize : sanitizeThinking, stripControls, stripEscapes,
    stripLeakedHeads;
import mbaete.skills : SkillInfo, discoverSkills, formatSkillCatalog, injectSkillMentions;
import mbaete.skills_cli : runSkillsCli, skillsCliCommand;
import mbaete.summaries : SummaryState, summarizeSystemPrompt;
import mbaete.thinking : ThinkingState;
import mbaete.todo : TodoState;
import mbaete.session : agentsFileName, appendHistory, buildSystemPrompt,
    clearContinue, InstructionLoadError, loadContinue, loadInstructions,
    rememberConvention, rememberCommand, validateAgentsMd, writeContinue;
import mbaete.tracker : FileAccessTracker;
import mbaete.tools : FilesMode, ImageStash, ToolContext, dispatch, expandTilde,
    goalOf, imageDefaultQuestion, imageStashOf, imageSyntheticPrefix, realPathOf,
    setGoalTool, shellGateError, snapshotOf, summariesOf,
    toolDenied, toolSchemas;
import mbaete.ui : TurnView, answerBlock, animateBanner, colorFor,
    colorPolicy, consoleWrites, errorBlock,
    escapeKey, header, hintLine, interruptedLine, isTerminal, prompt,
    promptEcho, quitHintText, turnRule, warningBlock;

/// A refused request retries once at a quarter of the budget, leaving
/// fitRequest room to cut before it sends again.
enum contextRetryDivisor = 4;

/// Set by the SIGINT handler: the loop turns it into an interrupted
/// turn or an abandoned line, never a killed process.
private bool interruptRequested;

/// Ctrl-C lands here instead of killing the run: the flag records it,
/// and closing the request's socket makes a model that has not answered
/// yet fail fast. A blocked read wakes with EINTR either way, and the
/// loop decides what the signal means.
extern (C) private void interruptHandler(int)
{
    interruptRequested = true;
    abortInFlightRequest();
}

/// Set by the SIGTERM handler below: the iteration in flight finishes,
/// then the loop stops. It stays set until the next one-shot loop
/// starts, so the second signal sees it.
private bool termRequested;

/// One-shot `/loop` installs this: the first SIGTERM asks the loop to
/// stop after the iteration, the second one leaves at once with the
/// status one-shot shutdown promises.
extern (C) private void loopTermHandler(int)
{
    if (termRequested)
        exit(143);
    termRequested = true;
}

/++ Input the driver queued while no one was reading — typed during a
turn or the banner. A complete line is a question the user meant to ask
and is kept for the next prompt; a partial line is stale echo from the
middle of the output and would only steal the first erases at the fresh
prompt, so the queue is told to drop it.
+/
private void drainQueuedInput(ref string[] pending, ref bool atEof)
{
    const saved = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (saved < 0 || fcntl(STDIN_FILENO, F_SETFL, saved | O_NONBLOCK) < 0)
        return; // the mode cannot be borrowed: leave the queue alone
    scope (exit)
        fcntl(STDIN_FILENO, F_SETFL, saved);

    auto buffer = new char[512]; // heap: the pointer leaves this scope
    string partial; // bytes of a line already read but not yet terminated
    while (true)
    {
        const got = read(STDIN_FILENO, &buffer[0], buffer.length);
        if (got > 0)
        {
            // One read can hand back only part of a long line, so keep
            // the tail and queue each complete line as it closes.
            partial ~= buffer[0 .. got];
            for (ptrdiff_t nl; (nl = indexOf(partial, '\n')) >= 0;)
            {
                auto line = partial[0 .. nl];
                pending ~= (line.length && line[$ - 1] == '\r'
                    ? line[0 .. $ - 1] : line).idup;
                partial = partial[nl + 1 .. $];
            }
            continue;
        }
        if (got == 0)
        {
            // Ctrl-D on a half line delivers what is typed as a line.
            if (partial.length)
                pending ~= partial.idup;
            atEof = true;
            break;
        }
        if (errno == EINTR)
            continue;
        partial = null; // EAGAIN: no complete line, drop the tail
        break;
    }
    tcflush(STDIN_FILENO, TCIFLUSH); // the partial line, if any
}

/++
What `/model -` and `/reasoning -` put back: the value each held before
its last change, and the endpoint the model was picked against, so a
revert never lands a model on a provider that does not serve it. Empty
means there is nothing to revert to yet.
+/
struct RevertState
{
    string lastReasoning; /// the effort the last change replaced
    string lastModel; /// the model id the last change replaced
    string lastModelBase; /// the endpoint that id belongs to
}

/++
What /profile switches between: the tables as loaded, the profile in
force, and the two snapshots a switch starts from -- the config's own
keys for a set, whatever startup resolved to for a revert.
+/
struct ProfileState
{
    Profile[string] profiles; /// the tables as loaded, by name
    string startupName; /// the profile the session started under ("" = none)
    string currentName; /// the profile in force right now
    LlmSnapshot pre; /// the config's LLM keys before any overlay
    LlmSnapshot startup; /// what the startup overlay resolved to
}

/++
Run one parsed command against the session. Every handler answers in
text; only a stop answer ends the session, and a name the registry does
not have is refused here rather than handed to the model. `provider`
takes the session's model and effort, `revert` remembers what the last
change replaced, `ctx`/`opts` are mutated in place by the grants and
the turn cap, and `/profile` rewrites `view`, the budget and `profiles`
under the turns that follow it.
+/
private CommandOutcome runCommand(const ParsedInput parsed,
    ref Provider provider, ref ChatMessage[] messages, ref JSONValue schemas,
    ref ToolContext ctx, ref CliOptions opts, ref TurnView view,
    ref size_t contextBudget, ref ProfileState profiles,
    ref RevertState revert, const bool oneshot)
{
    if (parsed.cmd == "!!")
    {
        if (!parsed.cmdArg.length)
            return CommandOutcome("usage: !! <command>", true);
        if (!ctx.shellAllowed)
            return CommandOutcome(shellGateError, true);
        JSONValue args;
        args["command"] = parsed.cmdArg;
        return CommandOutcome(runCommandCall(runShellToolName, args, ctx));
    }

    switch (parsed.cmd)
    {
    case "/exit", "/quit":
        return CommandOutcome(null, false, true);

    case "/help":
        return CommandOutcome(commandHelp());

    case "/model":
        return modelCommand(parsed.cmdArg, provider, revert);

    case "/reasoning":
        return reasoningCommand(parsed.cmdArg, provider, revert);

    case "/profile":
        return profileCommand(parsed.cmdArg, provider, profiles, view,
            contextBudget, opts);

    case "/add-dir":
    case "/add-dir-ro":
    {
        string granted;
        CommandOutcome outcome;
        if (parsed.cmd == "/add-dir")
            outcome = addDirGrant(parsed.cmd, parsed.cmdArg,
                    ctx.extraWriteRoots, "whitelist", granted);
        else
            outcome = addDirGrant(parsed.cmd, parsed.cmdArg,
                    ctx.extraReadRoots, "read-only whitelist", granted);
        // A new write grant also reaches the servers: the handshake told
        // them to watch the list.
        if (granted.length && ctx.mcp !is null)
            ctx.mcp.addRoot(granted);
        return outcome;
    }

    case "/extend":
        return extendCommand(parsed.cmdArg, opts, goalOf(ctx));

    case goalCommand:
    {
        // Reading or moving the goal is all this does: the caller runs
        // the turn when one was set, and takes the tools back off when
        // nothing is in flight any more.
        const outcome = handleGoal(parsed.cmdArg, goalOf(ctx), oneshot);
        if (outcome.disableTools)
            teardownGoal(schemas, opts, ctx);
        CommandOutcome result = CommandOutcome(outcome.text, outcome.isError);
        result.launch = outcome.launch;
        result.historyLabel = outcome.historyLabel;
        return result;
    }

    case "/copy":
    {
        const failure = copyToClipboard(lastAssistantText(messages));
        if (failure.length)
            return CommandOutcome(failure, true);
        return CommandOutcome("copied to clipboard.");
    }

    case "/save":
        return saveCheckpointCommand(parsed.cmdArg, messages.length, ctx.snapshot);

    case "/unsave":
        return unsaveCheckpointCommand(ctx.snapshot);

    case "/restore":
        return restoreCollapseCommand(messages, provider, ctx);

    case "/compact":
        return compactCommand(parsed.cmdArg, messages, provider, ctx);

    case "/clear", "/new":
    {
        const msg = clearConversation(messages, ctx);
        // The goal went with the conversation, so its tool and the turn
        // cap it raised go too.
        teardownGoal(schemas, opts, ctx);
        return CommandOutcome(msg);
    }

    case "/status":
        return CommandOutcome(statusText(provider, messages, schemas, opts,
                contextBudget, ctx));

    case "/tools":
        return CommandOutcome(toolsText(schemas));

    case "/loops":
        return CommandOutcome(ctx.loops.tableText());

    case "/unloop":
    {
        const arg = parsed.cmdArg.strip;
        if (!arg.length)
            return CommandOutcome("usage: /unloop <id|all>", true);
        if (arg == "all")
        {
            const gone = ctx.loops.clear();
            return CommandOutcome(format("cancelled %s loop%s", gone,
                    gone == 1 ? "" : "s"));
        }
        size_t id;
        try
            id = to!size_t(arg);
        catch (ConvException)
            return CommandOutcome(format(
                    "error: /unloop expected an id or 'all', got '%s'", arg), true);
        if (ctx.loops.remove(id))
            return CommandOutcome(format("cancelled loop %s", id));
        return CommandOutcome(format("error: no loop with id %s", id), true);
    }

    case rememberCommand:
    {
        const said = rememberConvention(ctx.baseDir, parsed.cmdArg);
        return CommandOutcome(said.message, said.isError);
    }

    default:
        return CommandOutcome(unknownCommandText(parsed.cmd), true);
    }
}

/++
The shared body of /add-dir and /add-dir-ro: validate the argument, then
append the resolved directory to `roots`. Returns the message to show and
whether it is an error; `granted` receives the resolved directory only
when this call is what added it, so the caller can propagate the grant
without parsing the argument again.
+/
private CommandOutcome addDirGrant(const(string) cmd, const(string) arg,
    ref string[] roots, const(string) label, out string granted)
{
    const pathStr = arg.strip;
    if (!pathStr.length)
        return CommandOutcome(format("%s requires a path argument", cmd), true);

    string resolved;
    bool isDirectory;
    try
    {
        resolved = realPathOf(expandTilde(pathStr));
        // Phobos's isDir cenforces the stat, so a missing path throws
        // instead of reading false: it belongs inside the same catch.
        isDirectory = resolved.isDir;
    }
    catch (Exception)
    {
        resolved = null;
        isDirectory = false;
    }
    if (!resolved.length || !isDirectory)
        return CommandOutcome(format("not a directory: %s", pathStr), true);
    if (resolved == "/")
        return CommandOutcome("cannot add filesystem root", true);
    if (roots.canFind(resolved))
        return CommandOutcome(format("already in %s: %s", label, resolved));

    roots ~= resolved;
    granted = resolved;
    return CommandOutcome(format("added to %s: %s", label, resolved));
}

/++
/extend: no argument doubles the turn cap, one sets it. The reference
parses unbounded ints; a value past long lands in the same refusal as
any other malformed number.
+/
private CommandOutcome extendCommand(const(string) arg, ref CliOptions opts,
    GoalState goal)
{
    const trimmed = arg.strip;
    if (!trimmed.length)
    {
        const old = cast(long) opts.maxTurns;
        const doubled = old * 2;
        opts.maxTurns = cast(uint) doubled;
        // The cap is the user's from here: a goal's saved one must not
        // pull it back when the goal ends.
        if (goal !is null)
            goal.previousMaxTurns = 0;
        return CommandOutcome(format("max turns doubled: %s -> %s", old, doubled));
    }
    long n;
    try
        n = to!long(trimmed);
    catch (ConvException)
        return CommandOutcome(format("invalid number: %s", trimmed), true);
    if (n < 1)
        return CommandOutcome("max turns must be at least 1", true);
    opts.maxTurns = cast(uint) n;
    if (goal !is null)
        goal.previousMaxTurns = 0;
    return CommandOutcome(format("max turns set to %s", n));
}

/++
The content of the most recent assistant message that has any text, or
null when the session has none yet — /copy's source, per the reference.
+/
private string lastAssistantText(const ChatMessage[] messages)
{
    for (auto i = messages.length; i != 0; --i)
    {
        const m = messages[i - 1];
        if (m.role != "assistant")
            continue;
        const content = m.getAllTextContent();
        if (content.length)
            return content;
    }
    return null;
}

/// Characters of an excerpt the /restore recap call reads before cutting.
enum summaryTextCap = 8000;
/// The recap call runs short (512 tokens) and cold (temperature 0).
enum summaryMaxTokens = 512;
/++
The model call every short summary makes — /restore's recap, the
overflow condensation, the proactive entries: two messages (the prompt
caller passes and the excerpt), truncated past `summaryTextCap`
characters, running short and cold regardless of the session's own
settings — the provider copy keeps the swap off the live request. Any
failure reads as null, which each caller turns into its own fallback.
+/
private string summarizeExcerpt(Provider provider, const(string) text,
    const(string) systemPrompt = summarizeSystemPrompt)
{
    string excerpt = text;
    if (excerpt.length > summaryTextCap)
        excerpt = excerpt[0 .. summaryTextCap] ~ "\n[... truncated for summary call]";

    provider.maxTokens = summaryMaxTokens;
    provider.temperature = 0;
    try
    {
        ChatMessage[] prompt = [
            systemChatMessage(systemPrompt),
            userChatMessage(excerpt),
        ];
        return provider.chat(prompt).content;
    }
    catch (Exception)
        return null;
}

/++
/save: pin a checkpoint at the current end of the history, the label
defaulting the way the reference's does. An error string loses its
"error: " marker before it is shown, per the reference's removeprefix.
+/
private CommandOutcome saveCheckpointCommand(const(string) arg,
    const size_t messageCount, SnapshotState snap)
{
    if (snap is null)
        return CommandOutcome("snapshot not available", true);
    const trimmed = arg.strip;
    const label = trimmed.length ? trimmed : "user-checkpoint";
    if (snap.explicitActive)
        return CommandOutcome(format(
                "checkpoint already active (label='%s'). Cancel it first with /unsave.",
                snap.explicitLabel), true);
    auto err = snap.saveAtIndex(label, messageCount);
    if (err !is null)
        return CommandOutcome(
            err.startsWith("error: ") ? err["error: ".length .. $] : err, true);
    return CommandOutcome(format("checkpoint saved: %s", label));
}

/++
/unsave: drop the active checkpoint. The cancel answer is JSON like the
tool's; a parse failure shows it verbatim, exactly as the reference does.
+/
private CommandOutcome unsaveCheckpointCommand(SnapshotState snap)
{
    if (snap is null)
        return CommandOutcome("snapshot not available", true);
    const result = snap.cancelCheckpoint();
    JSONValue data;
    try
        data = parseJSON(result);
    catch (Exception)
        return CommandOutcome(result);
    if ("status" in data && data["status"].type == JSONType.string
            && data["status"].str == "no_checkpoint")
        return CommandOutcome("no active checkpoint to cancel", true);
    string label = "?";
    if ("label" in data && data["label"].type == JSONType.string)
        label = data["label"].str;
    return CommandOutcome(format("checkpoint cancelled: %s", label));
}

/++
/restore: collapse the conversation since the last boundary into a model
recap. Error-hood is read off the raw result the way the reference does,
quirk and all — the inner "nothing to collapse" that a resolved scope can
still yield is not an error.
+/
private CommandOutcome restoreCollapseCommand(ref ChatMessage[] messages,
    ref Provider provider, ref ToolContext ctx)
{
    if (ctx.snapshot is null)
        return CommandOutcome("snapshot not available", true);
    if (messages.length <= 1)
        return CommandOutcome("nothing to collapse", true);

    Provider summarizer = provider;
    string delegate(const(string)) summarize = (const(string) text)
        => summarizeExcerpt(summarizer, text);
    const result = ctx.snapshot.restoreForRepl(ctx.messagesBox, summarize);
    return CommandOutcome(result, result.startsWith("error:"));
}

/++
/reasoning: show the effort and the levels, take one, or put the
previous one back. An unset effort reads as the default level, which
the wire never carries -- `Provider.chat` drops it the way the
reference does before it builds the request.
+/
private CommandOutcome reasoningCommand(const string arg, ref Provider provider,
    ref RevertState revert)
{
    const current = provider.reasoningEffort.length
        ? provider.reasoningEffort : defaultEffort;
    const said = arg.strip.toLower;

    if (!said.length)
        return CommandOutcome(format("reasoning effort: %s\nlevels: %s",
                current, reasoningLevels.join(", ")));

    string chosen;
    if (said == "-")
    {
        if (!revert.lastReasoning.length)
            return CommandOutcome("no previous reasoning effort to revert to", true);
        chosen = revert.lastReasoning;
    }
    else if (reasoningLevels.canFind(said))
        chosen = said;
    else
        return CommandOutcome(format("unknown reasoning effort '%s' (one of: %s)",
                said, reasoningLevels.join(", ")), true);

    if (chosen == current)
        return CommandOutcome(format("reasoning effort already %s", current));

    // What it was is what a later `-` asks for.
    revert.lastReasoning = current;
    provider.reasoningEffort = chosen;
    return CommandOutcome(format("reasoning effort: %s (was %s)", chosen, current));
}

/++
/model: list what the server reports, switch to one of them, or put the
previous one back. The catalog is fetched once and then read from its
cache, so a typed id is matched against what the server actually calls
its models -- and when no listing can be had, the id is taken as typed
and the first turn validates it.
+/
private CommandOutcome modelCommand(const string arg, ref Provider provider,
    ref RevertState revert)
{
    const said = arg.strip;

    // --fav [id]: toggle the favorite for the given id, or the current
    // model when none is given.
    if (said == "--fav" || said.startsWith("--fav "))
    {
        const id = said == "--fav" ? provider.model : said["--fav".length .. $].strip;
        if (!id.length)
            return CommandOutcome("no model to favorite (usage: /model --fav [id])", true);
        bool nowFavorite;
        try
            nowFavorite = toggleFavorite(provider.apiBase, id);
        catch (Exception e)
            return CommandOutcome(format("could not save favorites: %s", e.msg), true);
        return CommandOutcome(favoriteToggleText(provider.apiBase, id, nowFavorite));
    }
    if (said.startsWith("--"))
        return CommandOutcome(format("unknown option '%s' (supported: --fav)",
                said.split(" ")[0]), true);

    if (said == "-")
    {
        if (!revert.lastModel.length || revert.lastModelBase != provider.apiBase)
            return CommandOutcome("no previous model to revert to", true);
        return switchModel(revert.lastModel, provider, revert);
    }

    if (!said.length)
    {
        string[] ids;
        try
            ids = listModelIds(provider);
        catch (Exception e)
            return CommandOutcome("cannot list models: " ~ e.msg, true);
        return CommandOutcome(formatModelListing(provider.apiBase, ids,
                provider.model, loadPrefs()));
    }

    string[] ids;
    bool haveCatalog;
    try
    {
        ids = listModelIds(provider);
        haveCatalog = true;
    }
    catch (Exception)
        haveCatalog = false; // no listing: the call itself will validate
    if (haveCatalog)
    {
        foreach (const id; ids)
            if (id.toLower == said.toLower)
                return switchModel(id, provider, revert);
        return CommandOutcome(modelNotFoundText(said, ids), true);
    }
    return switchModel(said, provider, revert);
}

/// Commit a model to the session. The id it replaces is what a later
/// `-` puts back, recorded against the endpoint it was picked on.
private CommandOutcome switchModel(const string newModel, ref Provider provider,
    ref RevertState revert)
{
    if (newModel == provider.model)
        return CommandOutcome(format("already using %s", newModel));
    revert.lastModel = provider.model;
    revert.lastModelBase = provider.apiBase;
    provider.model = newModel;
    try
        recordRecent(provider.apiBase, newModel);
    catch (Exception)
    {
        // A prefs file that cannot be rewritten must not undo a switch
        // that already happened.
    }
    return CommandOutcome(format("model: %s", newModel));
}

/++
Put a snapshot on the session the way startup put the config's values
on it: the flags keep the say they had, the snapshot fills the rest,
and the budget and the sanitizer follow the profile into the turns
after this one.
+/
private void applyLlm(const LlmSnapshot s, ref Provider provider,
    const CliOptions opts, ref size_t contextBudget, ref TurnView view)
{
    const model = opts.model.length ? opts.model
        : environment.get(modelEnv, s.model);
    provider.model = model.length ? model : defaultModel;
    provider.apiBase = opts.baseUrl.length ? opts.baseUrl
        : s.baseUrl.length ? s.baseUrl
            : environment.get(apiBaseEnv, defaultApiBase);
    provider.apiKey = opts.apiKey.length ? opts.apiKey
        : s.apiKey.length ? s.apiKey
            : environment.get(apiKeyEnv, localApiKey);
    provider.temperature = pickTemperature(opts.temperature, s.temperature);
    provider.reasoningEffort = s.reasoningEffort;
    contextBudget = budgetFor(s.contextWindow);
    view.cleanThinking = pickSanitize(opts.sanitizeThinking, s.sanitizeThinking);
}

/++
/profile: list the tables, switch to one, or put back what startup
resolved. A switch re-derives the session's model stack from the
config's own snapshot under the chosen table, so a profile that names
only a model still runs on the config's endpoint and key.
+/
private CommandOutcome profileCommand(const string arg, ref Provider provider,
    ref ProfileState state, ref TurnView view, ref size_t contextBudget,
    const CliOptions opts)
{
    const said = arg.strip;
    if (!said.length)
        return CommandOutcome(profileListText(state.profiles, state.currentName));

    const(Profile)* chosen;
    LlmSnapshot target;
    if (said == "-")
        target = state.startup;
    else
    {
        chosen = said in state.profiles;
        if (chosen is null)
            return CommandOutcome(profileUnknownText(said, state.profiles), true);
        target = effectiveLlm(state.pre, *chosen);
    }
    applyLlm(target, provider, opts, contextBudget, view);
    state.currentName = said == "-" ? state.startupName : said;
    // The name reported is the one whose provider belongs on the line:
    // the table just picked, or the one startup resolved to.
    const(Profile)* shown = state.currentName in state.profiles;
    return CommandOutcome(profileSwitchText(state.currentName,
        shown !is null ? shown.provider : "", provider.model, provider.apiBase));
}

/++
The answer to an id the server does not have: what was asked for, then
what it does report, capped the way the reference caps that list. The
reference's "did you mean" suggestions are left out -- they come from a
fuzzy matcher this port does not carry.
+/
private string modelNotFoundText(const string asked, const(string)[] ids)
{
    string[] lines = [format("model '%s' was not found on the server.", asked), ""];
    if (ids.length > modelMatchLimit)
        lines ~= format("The server reports %s models; closest matches:", ids.length);
    else
        lines ~= "Available models:";
    size_t shown = ids.length;
    if (shown > modelMatchLimit)
        shown = modelMatchLimit;
    foreach (const id; ids[0 .. shown])
        lines ~= "  • " ~ id;
    return lines.join("\n");
}

/++
/clear and /new: keep the system prompt and drop everything after it,
forget the scratchpad, the checklist, the checkpoints and the file
guard, cancel the registered loops, and take the resume file away so
the next start cannot bring the old conversation back.
+/
private string clearConversation(ref ChatMessage[] messages, ref ToolContext ctx)
{
    size_t kept;
    while (kept < messages.length && messages[kept].role == "system")
        kept++;
    const dropped = messages.length - kept;
    messages = messages[0 .. kept];
    if (ctx.thinking !is null)
    {
        ctx.thinking.history = null;
        ctx.thinking.branchIds = null;
        ctx.thinking.lastError = null;
    }
    if (ctx.todo !is null)
        ctx.todo.items = null;
    if (ctx.snapshot !is null)
        ctx.snapshot.reset();
    if (ctx.goal !is null)
        ctx.goal.reset();
    if (ctx.tracker !is null)
        ctx.tracker.reset();
    clearContinue(ctx.baseDir);
    const cancelled = ctx.loops.clear();
    if (cancelled)
        stdout.writeln(hintLine(format("[loops] cancelled %s", cancelled),
            colorFor(stdout)));
    return format("context cleared (%s messages removed)", dropped);
}

/++
The deterministic goal recap a compaction leaves behind, so an objective
survives the turns that carried it. Empty when the session has no goal,
which is what the callers pass on to mean "splice nothing".
+/
private string goalRecapOf(const ToolContext ctx)
{
    GoalState goal = goalOf(ctx);
    return goal is null ? "" : goal.recapText();
}

/++
A launch raises the default turn cap so a goal has the room to run in;
the cap it replaced comes back when the goal ends. A cap the user chose
for themselves is never touched.
+/
private void raiseGoalTurnCap(ref CliOptions opts, GoalState goal)
{
    if (goal is null || goal.previousMaxTurns || opts.maxTurns != defaultMaxTurns)
        return;
    goal.previousMaxTurns = opts.maxTurns;
    opts.maxTurns = goalDefaultMaxTurns;
}

/++
What one successful call cost the goal: the tokens it pushed past the
provider's cache, and the wall clock it took. A gateway that reports no
usage falls back to the byte estimate the gauge uses, so a budget still
moves. Charging is always an estimate — the provider never reports a
goal's share of a prompt — and the record says as much.
+/
private void chargeGoal(GoalState goal, const ChatReply reply,
    const Duration elapsed, const ChatMessage[] messages)
{
    if (goal is null)
        return;
    const long prompt = reply.promptTokens ? reply.promptTokens
        : cast(long)(estimateBytes(messages) / bytesPerToken);
    const long used = prompt > reply.cachedTokens
        ? prompt - reply.cachedTokens : 0;
    goal.account(used, elapsed.total!"msecs" / 1000.0);
}

/++
The cap an isolated fork runs under: a goal's raised cap belongs to the
goal's own run, so a side question or a loop iteration goes back to the
one it replaced. Forks get their own empty goal state and no goal tool,
so nothing in here can spend or close the session's objective.
+/
private uint forkMaxTurns(const CliOptions opts, const ToolContext ctx)
{
    GoalState goal = goalOf(ctx);
    return goal !is null && goal.previousMaxTurns
        ? goal.previousMaxTurns : opts.maxTurns;
}

/++
The goal tool and the raised turn cap come back off as soon as nothing
is in flight: no goal left, or one the model completed. Runs after every
turn, after /clear, and after /goal clear; a goal still asking for work
leaves both exactly as they are.
+/
private void teardownGoal(ref JSONValue schemas, ref CliOptions opts,
    ToolContext ctx)
{
    GoalState goal = goalOf(ctx);
    if (goal is null)
        return;
    const rec = goal.current;
    if (rec !is null && rec.status != GoalStatus.complete)
        return;
    setGoalTool(schemas, false);
    if (goal.previousMaxTurns)
    {
        opts.maxTurns = goal.previousMaxTurns;
        goal.previousMaxTurns = 0;
    }
}

/++
The /init passes: the conversation goes first, then the scan, the trim
and the write as three turns on fixed prompts, a structure check on what
the write left, one retry when it fails, and finally the instructions
the new file brings into the live prompt. Every pass that answers is
rowed in the transcript under its own label; what comes back is the last
answer, which is all the caller shows.
+/
private string runInitPasses(const(string) arg, ref Provider provider,
    ref ChatMessage[] messages, JSONValue schemas, ref ToolContext ctx,
    const uint maxTurns, TurnView view, ref size_t contextBudget,
    string delegate() reloadPrompt)
{
    if (arg.strip.length)
        stderr.writeln(warningBlock(
            format("/init takes no arguments, ignoring '%s'", arg.strip),
            colorFor(stderr)));
    // /init is a fresh scan of the project, so the conversation goes
    // first: what the passes ask for is not what the session was doing.
    view.line(hintLine(clearConversation(messages, ctx), view.color));

    string last; /// the last pass that answered
    bool stopped; /// a pass was cut short: the rest does not run

    /// One pass: its prompt joins the history, the loop runs it, and an
    /// answer is rowed under the label the pass came in with.
    string pass(const(string) prompt, const(string) label,
        const(string) abortText)
    {
        messages ~= userChatMessage(prompt);
        string answer;
        try
            answer = runTurns(provider, messages, schemas, ctx, maxTurns,
                contextBudget, view);
        catch (Exception e)
        {
            if (interruptRequested)
            {
                interruptRequested = false;
                stderr.writeln(warningBlock(abortText, colorFor(stderr)));
                writeContinue(ctx.baseDir, messages);
            }
            else
                stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
            stopped = true;
            return "";
        }
        if (answer.length)
            appendHistory(ctx.baseDir, prompt, answer, label);
        return answer;
    }

    const prompts = [initPrompt(), initEnrichPrompt, initWritePrompt()];
    foreach (i, prompt; prompts)
    {
        const answer = pass(prompt, initPassLabel(i + 1), initAbortText);
        if (stopped)
            return last;
        if (!answer.length)
        {
            writeContinue(ctx.baseDir, messages); // the cap ended the pass
            break;
        }
        last = answer;
    }

    const agentsPath = buildPath(ctx.baseDir, agentsFileName);
    string reason = validateAgentsMd(agentsPath);
    if (reason.length)
    {
        const answer = pass(initRetryPrompt(reason), initRetryLabel,
            initRetryAbortText);
        if (stopped)
            return last;
        if (answer.length)
            last = answer;
        reason = validateAgentsMd(agentsPath);
        if (reason.length)
            stderr.writeln(warningBlock(
                format("AGENTS.md still invalid after retry: %s", reason),
                colorFor(stderr)));
    }
    const why = reloadPrompt();
    if (why.length)
        stderr.writeln(warningBlock(format(
            "AGENTS.md written, but not active in this session: %s.", why),
            colorFor(stderr)));
    return last;
}

/++
/compact: the history itself shrinks, which no request does, since a fit
only ever changes the view it sends. The recap call runs on a by-value
provider copy like every other short summary, and the checkpoints lose
their index behind the rewrite so a restore cannot address a stale
position. `--drop` is the flag that lets the middle turns leave too.
+/
private CommandOutcome compactCommand(const(string) arg, ref ChatMessage[] messages,
    ref Provider provider, ref ToolContext ctx)
{
    Provider summarizer = provider;
    string delegate(const(string)) summarize = (const(string) text)
        => summarizeExcerpt(summarizer, text);
    const fallback = ctx.summaries !is null ? ctx.summaries.fullSummary() : null;
    const report = compactHistory(messages, arg.strip == compactDropFlag,
            summarize, fallback, goalRecapOf(ctx));
    if (ctx.snapshot !is null)
        ctx.snapshot.invalidateIndexCheckpoint();
    return CommandOutcome(report);
}

/++
What /status shows: the session as it stands. The token count is the
same estimate the turn gauge uses, so the two never disagree.
+/
private string statusText(const Provider provider, const ChatMessage[] messages,
    const JSONValue schemas, const CliOptions opts, const size_t contextBudget,
    const ToolContext ctx)
{
    const limit = contextBudget / bytesPerToken;
    const used = estimateBytes(messages) / bytesPerToken;
    size_t turns;
    size_t talked;
    foreach (const m; messages)
    {
        if (m.role == "system")
            continue;
        talked++;
        if (m.role == "assistant")
            turns++;
    }
    string[] lines = [
        format("%s: %s", productName, versionString),
        "model: " ~ provider.model,
        "endpoint: " ~ provider.apiBase,
        format("context: %s / %s tokens (%s%%)", used, limit,
            limit ? used * 100 / limit : 0),
        format("messages: %s  |  turns: %s", talked, turns),
        format("tools: %s available", schemas.array.length),
        format("mode: files=%s  commands=%s", filesModeName(opts.filesMode),
            opts.commands.length ? opts.commands : commandsAll),
    ];
    // The goal sits with the other session state, its full block
    // underneath when one is live.
    GoalState goal = goalOf(ctx);
    const goalLine = goal is null ? "" : goal.summaryLine();
    const goalBlock = goal !is null && goal.current !is null
        ? goal.statusBlock() : "";
    if (goalLine.length)
        lines ~= goalLine;
    if (ctx.summaries !is null && ctx.summaries.entries.length)
        lines ~= format("checkpoints: %s", ctx.summaries.entries.length);
    if (ctx.loops.length)
        lines ~= format("loops: %s active", ctx.loops.length);
    if (goalBlock.length)
    {
        lines ~= "";
        lines ~= goalBlock;
    }
    return lines.join("\n");
}

/++
/tools: every tool the session advertises, name beside description and
sorted, with a long description hung under its name.
+/
private string toolsText(const JSONValue schemas)
{
    string[] entries;
    size_t col;
    foreach (const tool; schemas.array)
    {
        if (tool.type != JSONType.object || "function" !in tool)
            continue;
        const fn = tool["function"];
        if (fn.type != JSONType.object || "name" !in fn
            || fn["name"].type != JSONType.string)
            continue;
        const name = fn["name"].str;
        string desc;
        if ("description" in fn && fn["description"].type == JSONType.string)
            desc = fn["description"].str;
        if (name.length > col)
            col = name.length;
        entries ~= name ~ "\t" ~ desc;
    }
    entries.sort;
    string[] lines;
    foreach (const entry; entries)
    {
        const cut = entry.indexOf('\t');
        const name = entry[0 .. cut];
        const desc = entry[cut + 1 .. $];
        const hang = " ".replicate(col + 4);
        if (!desc.length)
        {
            lines ~= "  " ~ name;
            continue;
        }
        const lead = "  " ~ name ~ " ".replicate(col - name.length + 2);
        foreach (i, const part; desc.splitLines)
            lines ~= (i ? hang : lead) ~ part;
    }
    return lines.join("\n");
}

/// The file mode as /status prints it.
private string filesModeName(const FilesMode mode)
{
    final switch (mode)
    {
    case FilesMode.unrestricted:
        return "unrestricted";
    case FilesMode.sandbox:
        return "sandbox";
    case FilesMode.runtime:
        return "runtime";
    }
}

int main(string[] args)
{
    // Management commands are dispatched before the task parser, so a
    // skill operation can never be mistaken for a task to run.
    if (args.length >= 2 && args[1] == skillsCliCommand)
        return runSkillsCli(args[2 .. $]);

    CliOptions opts;
    try
        opts = parseCli(args);
    catch (CliError e)
    {
        stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
        stderr.writeln("run 'mbaete --help' for usage");
        return 1;
    }
    colorPolicy(opts.color, opts.noColor);
    if (opts.versionRequested)
    {
        writeln(productName ~ " " ~ versionString);
        return 0;
    }
    if (opts.helpRequested)
    {
        writeln(helpText);
        return 0;
    }

    // --list-profiles answers from the raw config before any overlay or
    // input handling, so the marker shows what startup would pick. The
    // lines go to stdout; an empty catalog is a note on stderr.
    if (opts.listProfiles)
    {
        Config listed;
        try
            listed = loadConfig(getcwd(), opts.mcpProject, opts.mcpConfig);
        catch (Exception e)
        {
            stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
            return 1;
        }
        const activeName = opts.profile.length ? opts.profile
            : listed.activeProfile;
        const source = opts.profile.length ? profileCliSource
            : listed.activeProfileSource;
        auto sink = listed.profiles.length ? stdout : stderr;
        sink.writeln(stripControls(
                profileListText(listed.profiles, activeName, source)));
        return 0;
    }

    // Input surface first: piped stdin is the task unless --repl asks
    // for the interactive session. An empty stream exits before any
    // state (config, continue file) is touched.
    auto piped = opts.repl || stdinIsTty() ? null : readStdinTask();
    auto task = taskFromInput(opts.positional, piped, opts.repl);
    if (task !is null && !task.length)
        return 0;

    Config cfg;
    try
        cfg = loadConfig(getcwd(), opts.mcpProject, opts.mcpConfig);
    catch (Exception e)
    {
        // Config text is file-controlled: one clean line, controls stripped.
        stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
        return 1;
    }
    ProfileState profiles;
    profiles.pre = llmSnapshot(cfg);
    try
        resolveProfile(cfg, opts.profile);
    catch (Exception e)
    {
        stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
        return 1;
    }
    profiles.profiles = cfg.profiles;
    profiles.startupName = cfg.activeProfile;
    profiles.currentName = cfg.activeProfile;
    profiles.startup = llmSnapshot(cfg);
    auto modelArg = opts.model.length ? opts.model : environment.get(modelEnv, cfg.model);
    auto provider = Provider(modelArg, opts.baseUrl.length ? opts.baseUrl
            : cfg.baseUrl,
        opts.apiKey.length ? opts.apiKey : cfg.apiKey);
    provider.temperature = pickTemperature(opts.temperature, cfg.temperature);
    provider.reasoningEffort = cfg.reasoningEffort;
    // Opt-in, in precedence order: --no-encrypt-secrets beats everything,
    // then the flag, then whatever loadConfig resolved (environment over
    // config file). A key from any source implies the feature, because a
    // key nobody reads protects nothing.
    try
    {
        const encryptOn = opts.noEncryptSecrets ? false
            : opts.encryptSecrets || cfg.encryptSecrets
                || opts.encryptSecretsKey.length;
        if (encryptOn)
            provider.shield = new SecretShield(opts.encryptSecretsKey.length
                    ? opts.encryptSecretsKey : cfg.encryptSecretsKey,
                cfg.encryptSecretsTweak, cfg.encryptSecretPatterns);
    }
    catch (Exception e)
    {
        // Key and pattern text is file- or flag-controlled: one clean line.
        stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
        return 1;
    }
    scope (exit) // at function level: the key dies with the run
        if (provider.shield !is null)
            provider.shield.destroy();
    // Either source turns the aggressive sanitizer on; the light head pass
    // always runs inside runTurns.
    const cleanThinking = pickSanitize(opts.sanitizeThinking, cfg.sanitizeThinking);
    size_t contextBudget = budgetFor(cfg.contextWindow);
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

    // One tracker per session: the guard remembers what this run has read,
    // and either no_read_guard flag switches it off entirely.
    if (!opts.noReadGuard && !cfg.noReadGuard)
        ctx.tracker = new FileAccessTracker;

    // think and todo keep their state outside the message history, so
    // request pruning never drops the scratchpad or the checklist.
    ctx.thinking = new ThinkingState;
    ctx.todo = new TodoState;
    // The goal is session state too: what the run is driving at, and what
    // it has spent on it. Isolated forks carry a fresh empty one.
    ctx.goal = new GoalState;
    // view_image parks its payload here; the loop attaches it after the
    // batch that loaded it.
    ctx.images = new ImageStash;
    // Proactive summaries are opt-in: without the config key no state
    // exists and nothing ever asks for one.
    ctx.summaries = cfg.proactiveSummaries ? new SummaryState : null;

    // Skills load once: the catalog rides in the prompt and the tool
    // list, and every skill outside the project joins the read roots so
    // its body is readable without widening the write roots.
    SkillInfo[string] skills;
    if (!opts.noSkills && !cfg.noSkills)
    {
        string[] extraDirs;
        foreach (dir; opts.skillsDirs ~ cfg.skillsDir)
            extraDirs ~= realPathOf(expandTilde(dir));
        skills = discoverSkills(ctx.baseDir, extraDirs);
        foreach (skill; skills)
            if (!skill.isLocal && !ctx.extraReadRoots.canFind(skill.path))
                ctx.extraReadRoots ~= skill.path;
        ctx.skills = skills;
    }
    // Command mode: unrestricted runs anything, none refuses everything,
    // and anything else is a whitelist resolved once, before the first
    // turn, so a bad name fails the run instead of a call.
    bool commandsUnrestricted = opts.commands.strip.length == 0
        || opts.commands == commandsAll;
    string[string] resolvedCommands;
    if (!commandsUnrestricted && opts.commands != commandsNone)
    {
        string[] names;
        foreach (const entry; split(opts.commands, ','))
            if (entry.strip.length)
                names ~= entry.strip;
        if (names.length == 0)
            commandsUnrestricted = true; // "--commands ," names nothing
        else
        {
            try
                resolvedCommands = resolveCommands(names, ctx.baseDir);
            catch (Exception e)
            {
                stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
                return 1;
            }
        }
    }
    ctx.commandsUnrestricted = commandsUnrestricted;
    // Whitelist and none keep the shell out; only the full mode has it.
    ctx.shellAllowed = commandsUnrestricted;
    ctx.resolvedCommands = resolvedCommands;

    auto schemas = toolSchemas(opts.maxOutputLines, skills, commandsUnrestricted,
        ctx.shellAllowed, resolvedCommands);

    // Stale spill files from earlier runs go before this one starts and
    // once more on the way out, the reference's startup/exit sweep.
    const scratchDir = buildPath(ctx.baseDir, runtimeDirName);
    cleanupStaleOutputs(scratchDir);
    scope (exit)
        cleanupStaleOutputs(scratchDir);

    // MCP servers connect before any turn: their tools join the catalog
    // and their calls route through ctx.mcp. A server that fails to
    // start is skipped; the flags opt out entirely.
    McpClient mcpClient;
    if (!opts.noMcp && !cfg.noMcp && cfg.mcpServers.length)
    {
        auto roots = normalizeRoots(workspaceRoots(
                opts.filesMode != FilesMode.runtime, ctx.baseDir, ctx.extraWriteRoots));
        mcpClient = new McpClient(cfg.mcpServers, productName, versionString,
            ctx.baseDir, cfg.flattenMcpSchemas, roots);
        mcpClient.connectAll();
        foreach (schema; mcpClient.schemas())
            schemas.array ~= schema;
    }
    scope (exit)
        if (mcpClient !is null)
            mcpClient.close();
    ctx.mcp = mcpClient;

    // The response cache opens once per run. One that will not open must
    // not stop the run: the failure only disables caching.
    if (!opts.noCache && cfg.cache)
    {
        try
            provider.cache = openCache(ctx.baseDir, cfg.cacheDir);
        catch (Exception e)
            stderr.writeln(errorBlock("cache disabled: " ~ e.msg, colorFor(stderr)));
    }
    scope (exit)
        if (provider.cache !is null)
            provider.cache.close();
    // Instruction files load once, before the first request: rules the
    // run must carry. A set that will not load whole stops the run; a
    // file that cannot be read at all is reported and treated as absent.
    string instructions;
    if (!opts.noInstructions && !cfg.noInstructions)
    {
        try
        {
            const set = loadInstructions(ctx.baseDir, cfg.configDir, getcwd());
            foreach (msg; set.skipped)
                stderr.writeln("instruction file not loaded: ", stripControls(msg));
            instructions = set.text;
        }
        catch (InstructionLoadError e)
        {
            stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
            return 1;
        }
    }
    // Auto-memory loads with the instructions, once per run: the notes
    // from past sessions go into the prompt with the standing note that
    // keeps them fed. The budgeted pick ranks against the task; without
    // one it takes the entries in file order.
    string memoryBlock;
    const bool memoryEnabled = !opts.noMemory && !cfg.noMemory;
    if (memoryEnabled)
        memoryBlock = loadMemory(ctx.baseDir, opts.memoryFull || cfg.memoryFull, task);
    // A continue file from a previous run loads once and is deleted, so
    // its state rides in the system prompt for this session only.
    const resume = loadContinue(ctx.baseDir);
    const skillCatalog = formatSkillCatalog(skills);
    auto systemText = buildSystemPrompt(resume, ctx.mode, instructions,
        skillCatalog, memoryEnabled, memoryBlock);
    ChatMessage[] messages = [systemChatMessage(systemText)];
    // Snapshot keeps its checkpoint state outside the history; the box lets
    // a restore splice this array in place through dispatch.
    ctx.snapshot = new SnapshotState;
    ctx.messagesBox = boxAddressOf(messages);
    /++
    Put the instruction files as they now stand into the live system
    prompt, so a file /init just wrote reaches this session. Returns why
    it could not, empty when the prompt carries them; every other outcome
    leaves the prompt exactly as it was.
    +/
    string reloadInstructions()
    {
        if (opts.noInstructions || cfg.noInstructions)
            return "instruction loading is off for this session";
        if (!messages.length || messages[0].role != "system")
            return "this session has no system prompt";
        try
        {
            const set = loadInstructions(ctx.baseDir, cfg.configDir, getcwd());
            foreach (msg; set.skipped)
                stderr.writeln("instruction file not loaded: ", stripControls(msg));
            instructions = set.text;
        }
        catch (InstructionLoadError e)
            return "some instruction files could not be read: " ~ e.msg;
        messages[0] = systemChatMessage(buildSystemPrompt(resume, ctx.mode,
                instructions, skillCatalog, memoryEnabled, memoryBlock));
        return "";
    }

    if (task !is null)
    {
        auto view = TurnView(stderr, cleanThinking, colorFor(stderr));
        const script = isCommandScript(task);
        if (script && (opts.oneshotCommands || cfg.oneshotCommands))
            return runInputScript(task, provider, messages, schemas, ctx, opts,
                contextBudget, view, profiles, &reloadInstructions);
        // Piped input comes from somewhere else, so a script stays a
        // prompt unless the flag says otherwise.
        if (script)
            stderr.writeln(warningBlock(scriptNeedsFlag, colorFor(stderr)));
        return runTask(task, provider, messages, schemas, ctx, opts.maxTurns,
            contextBudget, view);
    }

    // Chrome (wordmark, header, prompt) goes where a person can see it:
    // stdout when that is a terminal, otherwise stderr. The session
    // transcript is stdout either way.
    File chrome = isTerminal(stdout) ? stdout : stderr;
    if (consoleWrites(chrome))
    {
        animateBanner(chrome, colorFor(chrome));
        chrome.writeln(header(provider.model, contextBudget / bytesPerToken,
                colorFor(chrome)));
    }

    // The terminal driver echoes typed input, so the submitted line is
    // printed back only when that echo will not land on stdout. EOF is
    // the only exit; an empty line just asks again.
    const interactive = stdinIsTty();
    const echoedOnStdout = interactive && isTerminal(stdout);
    // What /model - and /reasoning - can put back: this session's own
    // changes, and nothing an earlier run left behind.
    RevertState revert;
    // The session's view: /profile flips its sanitizer flag under the
    // turns that follow it.
    auto view = TurnView(stdout, cleanThinking, colorFor(stdout));
    string[] pendingInput; // complete lines typed while the model worked
    bool queuedEof;        // Ctrl-D arrived among them
    bool ctrlCArmed;       // the first Ctrl-C on an empty prompt was spent
    // The editor keeps its own recall stack, fed from the lines this
    // project has already typed.
    LineReader reader;
    if (interactive)
    {
        reader = LineReader(inputHistoryPath(ctx.baseDir));
        // The /model pool leads with the favorites and recents this
        // endpoint has, then the cached catalog; it never fetches.
        reader.completer = (const(char)[] before) => completions(before, skills,
            () => completionPool(loadPrefs(), provider.apiBase,
                cachedModelIds()));
    }
    if (interactive)
    {
        sigaction_t act;
        act.sa_handler = &interruptHandler;
        sigaction(SIGINT, &act, null);
    }
    while (true)
    {
        if (interactive)
        {
            drainQueuedInput(pendingInput, queuedEof);
            if (pendingInput.length || queuedEof)
            {
                chrome.write(prompt(colorFor(chrome)));
                chrome.flush();
            }
        }
        string line;
        ReadEnd ended = ReadEnd.submitted;
        try
        {
            if (pendingInput.length)
            {
                line = pendingInput[0];
                pendingInput = pendingInput[1 .. $];
            }
            else if (queuedEof)
                line = null; // Ctrl-D while busy: the session ends
            else if (interactive)
            {
                reader.readTimeoutMs = ctx.loops.nextFireDelayMs();
                const got = reader.read(prompt(colorFor(chrome)), chrome);
                ended = got.end;
                line = got.text;
            }
            else
                line = readln();
        }
        catch (StdioException e)
        {
            // An interrupted read leaves stdin's error flag set, and a
            // flagged stream makes every later readln throw without ever
            // blocking; clear it or the prompt spins on "interrupted".
            stdin.clearerr();
            debug stderr.writefln("[debug] readln failed: errno=%s", e.errno);
            if (e.errno != EINTR)
            {
                // Not Ctrl-C: a stream that keeps failing cannot be read.
                stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
                return 1;
            }
            // Ctrl-C interrupts the read: the typed line is abandoned
            // and the prompt asks again. Only Ctrl-D ends the session.
            interruptRequested = false;
            chrome.writeln(interruptedLine(colorFor(chrome)));
            continue;
        }
        if (ended == ReadEnd.timedOut)
        {
            // The idle prompt's deadline passed: what is due fires here,
            // between commands, and the prompt asks again.
            if (fireDueLoops(provider, messages, schemas, ctx,
                    forkMaxTurns(opts, ctx), contextBudget, view))
            {
                // An iteration was cut short: the interrupt already spoke.
            }
            continue;
        }
        if (ended == ReadEnd.interrupted)
        {
            // Ctrl-C at the prompt. Half-typed text is abandoned and the
            // prompt asks again. On an empty prompt with a conversation
            // behind it the first press only asks for confirmation.
            interruptRequested = false;
            if (line.length)
            {
                ctrlCArmed = false;
                chrome.writeln(interruptedLine(colorFor(chrome)));
                continue;
            }
            if (!ctrlCArmed && messages.length > 1)
            {
                ctrlCArmed = true;
                chrome.writeln(hintLine(quitHintText, colorFor(chrome)));
                continue;
            }
            if (interactive)
                chrome.writeln();
            if (messages.length > 1)
                writeContinue(ctx.baseDir, messages);
            return 0;
        }
        if (line !is null && interactive && line.strip() == escapeKey)
        {
            // Esc then Enter abandons the line too.
            chrome.writeln(interruptedLine(colorFor(chrome)));
            continue;
        }
        if (line is null)
        {
            if (interactive)
                chrome.writeln(); // the shell starts on its own line
            // Exit carries the session state into the next start.
            if (messages.length > 1)
                writeContinue(ctx.baseDir, messages);
            return 0;
        }
        auto question = line.strip;
        if (!question.length)
            continue;
        // A command runs here and never reaches the model; a name the
        // registry does not have is said so instead of being passed on,
        // so a path or a sentence that opens with "/" is refused too.
        const parsed = parseInputLine(line);
        // A custom command runs here: its output becomes the next user
        // message, its status line stands in for the echo, and the
        // transcript rows it by the line that asked for it.
        string label;
        bool skipEcho;
        bool skipMessage; // /continue asks nothing new of the history
        bool goalLaunch; // a /goal set opens its turn with the start prompt
        // The line as typed is what the echo shows; a turn that runs on
        // another prompt still answers to the line that asked for it.
        const typed = question;
        if (parsed.isCustom)
        {
            auto run = runCustomCommand(parsed.raw, ctx.baseDir, provider.model,
                estimateBytes(messages), contextBudget);
            if (run.error.length)
            {
                stderr.writeln(errorBlock(run.error, colorFor(stderr)));
                continue;
            }
            if (run.relay.length)
                stderr.writeln(stripControls(stripEscapes(run.relay)));
            if (run.note.length)
            {
                stdout.writeln(hintLine(run.note, colorFor(stdout)));
                continue;
            }
            if (run.warning.length)
            {
                stderr.writeln(warningBlock(run.warning, colorFor(stderr)));
                if (!run.content.length)
                    continue;
            }
            stdout.writeln(hintLine(run.status, colorFor(stdout)));
            question = run.content;
            label = run.historyLabel;
            skipEcho = true;
        }
        else if (parsed.isCommand && parsed.cmd == learnCommand)
        {
            // /learn runs the session over the fixed prompt that keeps
            // the notes fed; the echo still shows the line typed.
            question = learnPrompt;
            label = learnCommand;
        }
        else if (parsed.isCommand && parsed.cmd == simplifyCommand)
        {
            // The reviewers run here, before the turn: their reports are
            // the task the session then answers as one turn, so the echo
            // lands first and the batch gets the line to itself.
            if (!echoedOnStdout)
                stdout.writeln(promptEcho(typed, colorFor(stdout)));
            skipEcho = true;
            interruptRequested = false; // an interrupt spent last turn is not owed
            ctrlCArmed = false;
            bool interrupted;
            string prepared;
            try
            {
                prepared = prepareSimplify(parsed.cmdArg, provider, schemas,
                    ctx, contextBudget, view, interrupted);
            }
            catch (Exception e)
            {
                stderr.writeln(errorBlock("error: simplify failed: " ~ e.msg,
                    colorFor(stderr)));
                continue;
            }
            if (interrupted)
            {
                interruptRequested = false; // the warning already said it
                continue;
            }
            question = prepared;
            label = simplifyCommand;
        }
        else if (parsed.isCommand && parsed.cmd == initCommand)
        {
            // /init clears the conversation and runs its passes here
            // rather than as one turn; the last pass answers for all of
            // them, which is all that is shown.
            if (!echoedOnStdout)
                stdout.writeln(promptEcho(typed, colorFor(stdout)));
            interruptRequested = false; // an interrupt spent last turn is not owed
            ctrlCArmed = false; // a submitted line disarms Ctrl-C
            const answer = runInitPasses(parsed.cmdArg, provider, messages,
                schemas, ctx, forkMaxTurns(opts, ctx), view,
                contextBudget, &reloadInstructions);
            // /init clears the conversation, and the goal went with it.
            teardownGoal(schemas, opts, ctx);
            if (answer.length)
                stdout.writeln(answerBlock(answer, colorFor(stdout), stdout));
            continue;
        }
        else if (parsed.isCommand && parsed.cmd == btwCommand)
        {
            // /btw answers off to the side: its fork carries the question
            // and the session keeps neither the messages nor the answer.
            if (!interactive)
            {
                stderr.writeln(errorBlock(btwNeedsTty, colorFor(stderr)));
                continue;
            }
            if (!parsed.cmdArg.strip.length)
            {
                stderr.writeln(errorBlock(btwUsage, colorFor(stderr)));
                continue;
            }
            interruptRequested = false; // a line submitted starts clean
            ctrlCArmed = false;
            runSideTurn(provider, messages, parsed.cmdArg, schemas, ctx,
                forkMaxTurns(opts, ctx), contextBudget, view.cleanThinking);
            continue;
        }
        else if (parsed.isCommand && parsed.cmd == continueCommand)
        {
            // The history already holds the ask; the loop runs it again
            // with no new message in the way. A paused goal comes back
            // with it, and a continuation the model answered with plain
            // text gets one more chance to act on.
            GoalState goal = goalOf(ctx);
            if (goal !is null)
            {
                const rec = goal.current;
                if (rec !is null && rec.status == GoalStatus.paused)
                    goal.resume();
                goal.rearmContinuation();
            }
            stdout.writeln(hintLine("continuing agent loop...",
                colorFor(stdout)));
            label = continueHistoryLabel;
            skipMessage = true;
        }
        else if (parsed.isCommand && parsed.cmd == loopCommand)
        {
            // The loop registers here and its first iteration runs on a
            // fork, the way a side question does: the answer prints in
            // place and the session keeps neither.
            LoopPlan plan;
            string failure;
            if (!parseLoopArgs(parsed.cmdArg, plan, failure))
            {
                stderr.writeln(errorBlock(failure, colorFor(stderr)));
                continue;
            }
            const body = parseInputLine(plan.prompt);
            if (!body.raw.length)
            {
                stderr.writeln(errorBlock(
                    "error: /loop prompt parsed as empty", colorFor(stderr)));
                continue;
            }
            if (body.isCommand || body.isCustom)
            {
                stderr.writeln(errorBlock(loopSlashBodyError, colorFor(stderr)));
                continue;
            }
            if (!interactive)
            {
                // The non-tty reader waits on a line with no deadline,
                // so a registered loop would never be fired again.
                stderr.writeln(errorBlock(
                    "error: /loop needs an interactive session; it fires between prompts",
                    colorFor(stderr)));
                continue;
            }
            LoopRegistration reg;
            if (!ctx.loops.register(plan.seconds, plan.prompt, reg))
            {
                stderr.writeln(errorBlock(format(
                    "error: already %s active loops, /unloop one first",
                    maxActiveLoops), colorFor(stderr)));
                continue;
            }
            stdout.writeln(hintLine(format(
                "[loop %s registered] interval=%s prompt='%s'", reg.id,
                formatLoopDuration(plan.seconds),
                loopPromptPreview(plan.prompt)), colorFor(stdout)));
            if (plan.seconds < loopFastIntervalSeconds)
                stderr.writeln(warningBlock(format(
                    "[loop %s] interval is below %ss, will fire ~%s times per hour",
                    reg.id, loopFastIntervalSeconds,
                    loopHourSeconds / plan.seconds), colorFor(stderr)));
            interruptRequested = false; // the line submitted starts clean
            ctrlCArmed = false;
            if (fireLoopIteration(reg, provider, messages, schemas, ctx,
                    forkMaxTurns(opts, ctx), contextBudget, view))
            {
                // The first iteration was cut short: Ctrl-C already spoke.
            }
            continue;
        }
        else if (parsed.isCommand)
        {
            const outcome = runCommand(parsed, provider, messages, schemas,
                ctx, opts, view, contextBudget, profiles, revert, false);
            if (outcome.text.length)
            {
                // A launch states what it set as a note: the answer of
                // the turn that follows is the session's answer.
                if (outcome.launch)
                    stdout.writeln(hintLine(outcome.text, colorFor(stdout)));
                else
                {
                    const failed = outcome.isError;
                    auto sink = failed ? stderr : stdout;
                    sink.writeln(failed
                        ? errorBlock(outcome.text, colorFor(sink))
                        : answerBlock(outcome.text, colorFor(sink)));
                }
            }
            if (outcome.stop)
            {
                // The session ends carrying its state into the next start,
                // the way Ctrl-D does.
                if (messages.length > 1)
                    writeContinue(ctx.baseDir, messages);
                return 0;
            }
            if (!outcome.launch)
                continue;
            // A goal was set: its tool joins the list, the turn cap goes
            // up, and the start prompt is the question this turn answers.
            setGoalTool(schemas, true);
            raiseGoalTurnCap(opts, goalOf(ctx));
            question = goalOf(ctx).startPrompt();
            label = outcome.historyLabel.length
                ? outcome.historyLabel : goalCommand;
            goalLaunch = true;
        }
        if (!skipEcho && !echoedOnStdout)
            stdout.writeln(promptEcho(typed, colorFor(stdout)));

        interruptRequested = false; // an interrupt spent last turn is not owed
        ctrlCArmed = false; // a submitted line disarms Ctrl-C
        if (!skipMessage)
            messages ~= userChatMessage(question);
        try
        {
            auto answer = runTurns(provider, messages, schemas, ctx,
                opts.maxTurns, contextBudget, view, LoopExtras.init, goalLaunch);
            if (answer.length)
            {
                stdout.writeln(answerBlock(answer, colorFor(stdout), stdout));
                appendHistory(ctx.baseDir, question, answer, label);
            }
            else
                writeContinue(ctx.baseDir, messages); // turn cap: no answer
        }
        catch (Exception e)
        {
            if (interruptRequested)
            {
                // Ctrl-C mid-turn: the request or a tool failed on the
                // signal. Keep the state so the next start resumes.
                interruptRequested = false;
                stdout.writeln(interruptedLine(colorFor(stdout)));
                writeContinue(ctx.baseDir, messages);
            }
            else
                stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
        }
        // Whatever the turn did with the goal, its tool and the turn cap
        // it raised come back off the moment nothing is in flight.
        teardownGoal(schemas, opts, ctx);
    }
}

/// What a script-looking task gets when the flag that would dispatch it
/// was not passed: it stays a prompt, and the run says so on stderr.
enum scriptNeedsFlag = "input looks like a command script but "
    ~ "--oneshot-commands was not set; treating as plain text.";

/++
One-shot command script: each line runs through the handlers the prompt
uses, and only the last line that produced output reaches stdout, so a
pipe sees one answer. What a step says on the way there (a custom
command's status, an error a later line supersedes) goes to stderr. A
stop answer ends the script; a failed turn ends it too, with no answer.
Exits 1 when the last step failed, 2 when the turn cap ended a run
before an answer, else 0.
+/
private int runInputScript(const(string) text, ref Provider provider,
    ref ChatMessage[] messages, JSONValue schemas, ref ToolContext ctx,
    ref CliOptions opts, ref size_t contextBudget, ref TurnView view,
    ref ProfileState profiles, string delegate() reloadPrompt)
{
    string lastText; /// the last step that produced output
    bool lastError; /// whether that step failed
    bool exhausted; /// the turn cap ended a run before an answer
    RevertState revert; // nothing an earlier run left behind
    foreach (rawLine; text.splitLines)
    {
        const parsed = parseInputLine(rawLine);
        if (!parsed.raw.length)
            continue;
        string question = parsed.raw;
        string label;
        if (parsed.isCustom)
        {
            // The command's output becomes this turn's prompt; everything
            // it says on the way goes to stderr, so stdout stays the answer.
            auto run = runCustomCommand(parsed.raw, ctx.baseDir, provider.model,
                estimateBytes(messages), contextBudget);
            if (run.error.length)
            {
                stderr.writeln(errorBlock(run.error, colorFor(stderr)));
                continue;
            }
            if (run.relay.length)
                stderr.writeln(stripControls(stripEscapes(run.relay)));
            if (run.note.length)
            {
                stderr.writeln(hintLine(run.note, colorFor(stderr)));
                continue;
            }
            if (run.warning.length)
            {
                stderr.writeln(warningBlock(run.warning, colorFor(stderr)));
                if (!run.content.length)
                    continue;
            }
            stderr.writeln(hintLine(run.status, colorFor(stderr)));
            question = run.content;
            label = run.historyLabel;
        }
        else if (parsed.isCommand && parsed.cmd == learnCommand)
        {
            // The same fixed prompt the REPL runs; a script prints no
            // echo, only what the turn answers.
            question = learnPrompt;
            label = learnCommand;
        }
        else if (parsed.isCommand && parsed.cmd == simplifyCommand)
        {
            // The reviewers run here too; a batch that fails ends the
            // script the way a failed turn does, and one cut short
            // leaves the script to its next line.
            bool interrupted;
            string prepared;
            try
            {
                prepared = prepareSimplify(parsed.cmdArg, provider, schemas,
                    ctx, contextBudget, view, interrupted);
            }
            catch (Exception e)
            {
                view.error("error: simplify failed: " ~ e.msg);
                return 1;
            }
            if (interrupted)
            {
                interruptRequested = false;
                continue;
            }
            question = prepared;
            label = simplifyCommand;
        }
        else if (parsed.isCommand && parsed.cmd == initCommand)
        {
            // The passes run here too, with the same stderr progress and
            // the same rule: only the last answer reaches the pipe, and a
            // run that answered nothing ends the script.
            const answer = runInitPasses(parsed.cmdArg, provider, messages,
                schemas, ctx, forkMaxTurns(opts, ctx), view,
                contextBudget, reloadPrompt);
            teardownGoal(schemas, opts, ctx); // /init cleared the goal too
            if (!answer.length)
            {
                exhausted = true;
                break;
            }
            lastText = answer;
            lastError = false;
            continue;
        }
        else if (parsed.isCommand && parsed.cmd == loopCommand)
        {
            // A script runs the cadence until it is interrupted: each
            // iteration prints as it goes and the step leaves the
            // script's last answer alone.
            runLoopScript(provider, messages, schemas, ctx, opts, view,
                contextBudget, parsed.cmdArg);
            continue;
        }
        else if (parsed.isCommand)
        {
            // The prompt keeps a few commands for itself; a script refuses
            // them by name rather than running them here.
            if (replOnlyCommand(parsed.cmd))
            {
                lastText = replOnlyText(parsed.cmd);
                lastError = true;
                continue;
            }
            const outcome = runCommand(parsed, provider, messages, schemas,
                ctx, opts, view, contextBudget, profiles, revert, true);
            // An answer here is the step's visible output: kept, not printed,
            // until the script has run out of lines.
            if (outcome.text.length)
            {
                lastText = outcome.text;
                lastError = outcome.isError;
            }
            if (outcome.stop)
                break;
            continue;
        }
        messages ~= userChatMessage(question);
        string answer;
        try
        {
            answer = runTurns(provider, messages, schemas, ctx, opts.maxTurns,
                contextBudget, view);
        }
        catch (Exception e)
        {
            view.error("error: " ~ e.msg); // the rest of the script is skipped
            return 1;
        }
        teardownGoal(schemas, opts, ctx);
        if (!answer.length)
        {
            writeContinue(ctx.baseDir, messages); // turn cap: no answer
            exhausted = true;
            break;
        }
        lastText = answer;
        lastError = false;
        appendHistory(ctx.baseDir, question, answer, label);
    }
    // A terminal gets inert text, a pipe gets the bytes as produced.
    if (lastText.length)
        writeln(isTerminal(stdout) ? stripControls(lastText) : lastText);
    if (lastError)
        return 1;
    if (exhausted)
        return 2;
    return 0;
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
        view.error("error: " ~ e.msg);
        return 1;
    }
    if (!answer.length)
    {
        // Exhausted, not failed: the reference exits 2 when the turn cap
        // ends a run before an answer.
        writeContinue(ctx.baseDir, messages);
        return 2;
    }
    appendHistory(ctx.baseDir, task, answer);
    // A terminal gets inert text, a pipe gets the bytes as produced.
    writeln(isTerminal(stdout) ? stripControls(answer) : answer);
    return 0;
}

/++
What a caller outside the normal session path needs from a run: a flag
another thread raises to stop it, and where to report the turn cap.
+/
private struct LoopExtras
{
    shared(bool)* cancel; /// polled at turn boundaries; null = none
    bool* exhausted; /// set when the cap ends the run; null = none

    /// True once the cancel flag this run carries was raised.
    bool cancelled()
    {
        return cancel !is null && atomicLoad(*cancel);
    }
}

/++
Drive the model until it answers without tool calls or the turn cap hits.
Assistant text is sanitized on the way in, so neither history nor the
printed answer carries leaked markers. Every requested tool runs through
dispatch, and both the assistant turn and each tool result land in the
history the next request sends. A repeat-loop guard spans this request
only: the third identical call comes back as an error result instead of
running. Every request is first sized to contextBudget; what one
request holds back is still history for the next. Progress goes to the
view (a left bar on intermediate text); the final answer is returned
unprinted, or empty when the cap hit first.

An active goal keeps the loop going: every call is charged to it, the
last turn it gets says so first, and a reply that stops without calling
a tool earns one more nudge — a wrap-up instead once the budget is gone.
`goalLaunch` marks the turn that opens on a goal's start prompt, so a
model that answers it with plain text is left alone rather than nudged
into the same text again.
+/
private string runTurns(ref Provider provider, ref ChatMessage[] messages,
    JSONValue schemas, const ToolContext ctx, uint maxTurns,
    size_t contextBudget, TurnView view, LoopExtras extras = LoopExtras.init,
    const bool goalLaunch = false)
{
    // A $skill-name in the newest user message activates its skills as a
    // synthetic tool-call turn before the model sees the request.
    injectSkillMentions(messages, ctx.skills);
    LoopGuard guard;
    GoalState goal = goalOf(ctx);
    // A new user message is a scope boundary: a goal the model stalled
    // on gets to try again on this one.
    if (goal !is null && messages.length && messages[$ - 1].role == "user")
        goal.rearmContinuation();
    // A launch opens on the start prompt, so a first reply with no tool
    // call is the model declining to start rather than finishing.
    bool continuationPending = goalLaunch;
    string finalAttemptFor; /// goal the last-turn prompt was injected for
    foreach (turn; 0 .. maxTurns)
    {
        if (interruptRequested || extras.cancelled())
        {
            // Ctrl-C landed while a tool ran: the batch already landed in
            // history, so stop before the next request. The caller turns
            // the flag into one "interrupted" line. A run carrying a
            // cancel flag stops the same way when its watcher raises it.
            debug stderr.writeln("[debug] interrupt stops the turn");
            throw new Exception("interrupted");
        }
        // The turn a goal gets last says so before the model spends it,
        // once per goal however many runs reach the cap.
        if (goal !is null)
        {
            goal.turnStarted();
            const rec = goal.current;
            if (turn + 1 == maxTurns && rec !is null
                    && (rec.status == GoalStatus.active
                        || rec.status == GoalStatus.budgetLimited)
                    && finalAttemptFor != rec.goalId)
            {
                messages ~= userChatMessage(
                        goal.finalAttemptPrompt(maxTurns));
                finalAttemptFor = rec.goalId;
            }
        }
        injectSnapshotHistory(messages, snapshotOf(ctx));
        view.line(turnRule(turn + 1, estimateBytes(messages) / bytesPerToken,
                contextBudget / bytesPerToken, view.color));
        if (view.onEvent !is null)
            view.onEvent(turn + 1, null);
        // The request spinner rides on stderr while the model thinks; a
        // turn that throws still takes its line away. A quiet view runs
        // without one: an outside spinner owns the line instead.
        auto spinner = view.quiet ? null : new Spinner;
        scope (exit) if (spinner !is null) spinner.stop();
        if (spinner !is null)
            spinner.start(format("Thinking (turn %s/%s)", turn + 1, maxTurns));
        const summaryFallback = ctx.summaries !is null
            ? ctx.summaries.fullSummary() : null;
        auto requestWatch = StopWatch(AutoStart.yes);
        auto reply = chatWithRetry(provider, messages, schemas, contextBudget,
            summaryFallback, goalRecapOf(ctx), view);
        chargeGoal(goal, reply, requestWatch.peek, messages);
        reply.content = view.cleanThinking ? sanitizeThinking(reply.content) : stripLeakedHeads(
            reply.content);

        if (reply.toolCalls.length == 0)
        {
            // The goal keeps the loop going while turns remain: a budget
            // that ran out asks for a wrap-up once, an active goal asks
            // for the next step until the model stops answering with
            // plain text or says it cannot go on.
            string nudge;
            string nudgeKind;
            if (goal !is null && turn + 1 < maxTurns)
            {
                const rec = goal.current;
                if (rec !is null && rec.status == GoalStatus.budgetLimited
                        && goal.budgetLimitReportedGoalId != rec.goalId)
                {
                    nudgeKind = "budget_limit";
                    nudge = goal.budgetLimitPrompt();
                    goal.budgetLimitReportedGoalId = rec.goalId;
                }
                else if (rec !is null && rec.status == GoalStatus.active
                        && !goal.continuationSuppressed && !continuationPending)
                {
                    nudgeKind = "continuation";
                    nudge = goal.continuationPrompt();
                }
                if (nudge.length)
                    goal.recordNextStep(reply.content);
            }
            if (nudge.length)
            {
                messages ~= assistantChatMessage(reply.content);
                messages ~= userChatMessage(nudge);
                continuationPending = nudgeKind == "continuation";
                continue;
            }
            // A continuation that came back as plain text is the model
            // saying it is done talking: asking again would loop on it.
            if (goal !is null && continuationPending)
                goal.continuationSuppressed = true;
            if (goal !is null && reply.content.length)
                goal.recordBlocker(reply.content);
            messages ~= assistantChatMessage(reply.content);
            return reply.content; // caller prints, per its stream
        }

        if (reply.content.length)
            view.answer(reply.content);

        ChatMessage assistant;
        assistant.role = "assistant";
        assistant.content = ChatMessageContent(reply.content);
        foreach (call; reply.toolCalls)
            assistant.toolCalls ~= ChatMessageToolCall(call.id,
                ChatMessageFunctionCall(call.name, call.arguments));
        messages ~= assistant;
        // These calls asked for work, so whatever the reply to the last
        // nudge said, this one is not a decline to act.
        continuationPending = false;

        bool goalCompleted; /// the model closed the goal with its tool
        foreach (call; reply.toolCalls)
        {
            // A restricted context refuses anything outside its list even
            // when the model invents the call without a schema for it.
            const denied = ctx.allowedTools.length
                && !ctx.allowedTools.canFind(call.name);
            const verdict = guard.inspect(call.name, call.arguments,
                isMutatingTool(call.name)
                    || (ctx.mcp !is null && ctx.mcp.isMutating(call.name)));
            view.toolCall(call.name, call.arguments);
            if (view.onEvent !is null)
                view.onEvent(0, call.name);
            auto elapsed = StopWatch(AutoStart.yes);
            auto result = denied ? toolDenied(call.name, ctx.allowedTools)
                : verdict.suppress ? verdict.reason : runTool(call, ctx);
            if (!denied && !verdict.suppress && ctx.snapshot !is null)
                snapshotOf(ctx).markDirty(call.name);
            view.toolResult(call.name, elapsed.peek, result);
            messages ~= toolChatMessage(call.name, result, call.id);
            if (call.name == completeGoalTool && goal !is null
                    && !result.startsWith("error: "))
            {
                const rec = goal.current;
                goalCompleted = rec !is null && rec.status == GoalStatus.complete;
            }
        }
        if (goalCompleted)
            return goalCompletedText;
        injectImages(messages, imageStashOf(ctx));
        checkpointTurn(provider, ctx, messages);
        if (interruptRequested || extras.cancelled()) // the summarize call swallows its own abort
            throw new Exception("interrupted");
    }
    view.error("warning: max turns reached, agent stopped.");
    if (extras.exhausted !is null)
        *extras.exhausted = true;
    return "";
}

/++
One /btw turn: the history is copied, the copy runs on its own
scratchpad, checklist, file guard and checkpoints, and the answer prints
with no history row and no continue file behind it. `messages` is left
exactly as it was, so the conversation is unchanged whether the turn
answers, hits the cap or is interrupted.
+/
private void runSideTurn(ref Provider provider, ref ChatMessage[] messages,
    const(string) question, JSONValue schemas, ToolContext ctx,
    const uint maxTurns, const size_t contextBudget, const bool cleanThinking)
{
    auto side = messages.dup;
    side ~= userChatMessage(question);
    // The side question sees the session's state and changes only its
    // own copy of it.
    if (ctx.thinking !is null)
    {
        auto thinking = new ThinkingState;
        thinking.history = ctx.thinking.history.dup;
        thinking.branchIds = ctx.thinking.branchIds.dup;
        thinking.lastError = ctx.thinking.lastError;
        ctx.thinking = thinking;
    }
    if (ctx.todo !is null)
    {
        auto todo = new TodoState;
        todo.items = ctx.todo.items.dup;
        ctx.todo = todo;
    }
    if (ctx.tracker !is null)
        ctx.tracker = ctx.tracker.clone();
    // Checkpoints and staged images start over: a restore in here can
    // only address this fork, and a staged image never reaches the session.
    if (ctx.snapshot !is null)
        ctx.snapshot = new SnapshotState;
    ctx.images = new ImageStash;
    // Rolling summaries belong to the session, not to a discarded turn.
    ctx.summaries = null;
    // The goal belongs to the session too: a side question runs on a
    // copy with none, so it can neither spend the budget nor close the
    // objective, and its tool list says so.
    ctx.goal = new GoalState;
    setGoalTool(schemas, false);
    ctx.messagesBox = boxAddressOf(side);
    try
    {
        const answer = runTurns(provider, side, schemas, ctx, maxTurns,
            contextBudget, TurnView(stdout, cleanThinking, colorFor(stdout)));
        if (answer.length)
            stdout.writeln(answerBlock(answer, colorFor(stdout), stdout));
    }
    catch (Exception e)
    {
        if (interruptRequested)
        {
            // The fork dies with the interrupt; the session never saw it.
            interruptRequested = false;
            stderr.writeln(warningBlock(btwAbortText, colorFor(stderr)));
        }
        else
            stderr.writeln(errorBlock("error: " ~ e.msg, colorFor(stderr)));
    }
}

/++
One iteration of a loop's prompt: the history is copied, the copy runs
on fresh scratchpad, checklist, file guard and checkpoints, and what
comes back is the answer, the failure or the interrupt - the caller
prints it. `ctx` arrives by value, so none of the fresh state reaches
the session.
+/
private struct IterationResult
{
    string answer; /// what the model answered, empty when it failed
    string error; /// the failure's reason, empty when it answered
    bool interrupted; /// Ctrl-C cut the iteration short
    bool exhausted; /// the turn cap ended it before an answer
}

private IterationResult runLoopIteration(ref Provider provider,
    ref ChatMessage[] messages, const(string) question, JSONValue schemas,
    ToolContext ctx, const uint maxTurns, const size_t contextBudget,
    TurnView view)
{
    auto side = messages.dup;
    side ~= userChatMessage(question);
    ctx.thinking = new ThinkingState;
    ctx.todo = new TodoState;
    if (ctx.tracker !is null)
        ctx.tracker = new FileAccessTracker;
    if (ctx.snapshot !is null)
        ctx.snapshot = new SnapshotState;
    ctx.images = new ImageStash;
    // The rolling summaries stay: a loop's compaction state carries from
    // one iteration to the next, and only a /btw fork drops it.
    // A fresh goal the way every other fork state starts over: an
    // iteration neither sees the session's objective nor spends it.
    ctx.goal = new GoalState;
    setGoalTool(schemas, false);
    ctx.messagesBox = boxAddressOf(side);
    IterationResult result;
    auto exhausted = new bool;
    try
    {
        result.answer = runTurns(provider, side, schemas, ctx, maxTurns,
            contextBudget, view, LoopExtras(null, exhausted));
    }
    catch (Exception e)
    {
        if (interruptRequested)
        {
            interruptRequested = false;
            result.interrupted = true;
        }
        else
            result.error = format("%s: %s", e.classinfo.name.split('.')[$-1],
                e.msg);
    }
    result.exhausted = *exhausted;
    return result;
}

private immutable string[7] weekDays = ["Sun", "Mon", "Tue", "Wed", "Thu",
    "Fri", "Sat"];

/// The clock a loop line stamps its header with: `Wed 12:34:56`.
private string timeLabel()
{
    const now = Clock.currTime;
    return format("%s %02d:%02d:%02d", weekDays[cast(size_t) now.dayOfWeek],
        now.hour, now.minute, now.second);
}

/// How finely a loop's wait is cut so an interrupt lands promptly.
private enum long sleepSliceMs = 100;

/++
Sleep out an interval in slices so a signal landing during it ends the
wait at once: Ctrl-C stops the loop, SIGTERM stops it after the
iteration that is already running. False when either came.
+/
private bool sleepInterruptible(const uint seconds)
{
    long left = cast(long) seconds * 1000;
    while (left > 0)
    {
        if (interruptRequested || termRequested)
        {
            interruptRequested = false;
            return false;
        }
        const slice = left > sleepSliceMs ? sleepSliceMs : left;
        Thread.sleep(msecs(slice));
        left -= slice;
    }
    return !(interruptRequested || termRequested);
}

/++
Run one registered loop iteration: the header line, the fork, and the
policy around what came back - a failure warns at three and cancels at
six, a success prints the answer. True when Ctrl-C cut it short, which
ends the batch.
+/
private bool fireLoopIteration(const LoopRegistration reg,
    ref Provider provider, ref ChatMessage[] messages, JSONValue schemas,
    ref ToolContext ctx, const uint maxTurns, const size_t contextBudget,
    TurnView view)
{
    const tag = loopTag(reg.id);
    stdout.writeln(hintLine(format("[loop %s %s] %s", reg.id, timeLabel(),
        reg.prompt), colorFor(stdout)));
    const got = runLoopIteration(provider, messages, reg.prompt, schemas, ctx,
        maxTurns, contextBudget, view);
    ctx.loops.markFired(reg.id);
    if (got.interrupted)
    {
        stderr.writeln(warningBlock(tag ~ " interrupted", colorFor(stderr)));
        stdout.writeln(hintLine(format("%s done. next fire >= %s.", tag,
            formatLoopDuration(reg.intervalSeconds)), colorFor(stdout)));
        return true;
    }
    interruptRequested = false; // an interrupt spent this iteration, never the next one
    bool cancelled;
    if (got.error.length)
    {
        const reason = loopErrorText(got.error);
        stderr.writeln(warningBlock(format("%s error: %s", tag, reason),
            colorFor(stderr)));
        string warning;
        cancelled = ctx.loops.applyFailure(reg.id, reason, warning);
        if (warning.length)
            stderr.writeln(warningBlock(warning, colorFor(stderr)));
    }
    else
    {
        if (got.answer.length)
            stdout.writeln(answerBlock(got.answer, colorFor(stdout), stdout));
        else
            stdout.writeln(hintLine(tag ~ " no output", colorFor(stdout)));
        if (got.exhausted)
            stderr.writeln(warningBlock(tag ~ " max turns reached",
                colorFor(stderr)));
        ctx.loops.applySuccess(reg.id);
    }
    if (!cancelled)
        stdout.writeln(hintLine(format("%s done. next fire >= %s.", tag,
            formatLoopDuration(reg.intervalSeconds)), colorFor(stdout)));
    return false;
}

/++
Run every loop whose interval has elapsed, in registration order. A
batch stops the moment an iteration is cut short by Ctrl-C. True when
that happened.
+/
private bool fireDueLoops(ref Provider provider, ref ChatMessage[] messages,
    JSONValue schemas, ref ToolContext ctx, const uint maxTurns,
    const size_t contextBudget, TurnView view)
{
    foreach (const reg; ctx.loops.due())
    {
        if (!ctx.loops.exists(reg.id))
            continue; // an earlier iteration in the batch cancelled it
        if (fireLoopIteration(reg, provider, messages, schemas, ctx, maxTurns,
                contextBudget, view))
            return true;
    }
    return false;
}

/++
One-shot `/loop`: the cadence runs until Ctrl-C, each iteration
printing its progress to stderr and its answer to stdout as it goes.
A second interrupt inside the window ends the loop; one during the
wait between iterations ends it outright.
+/
private void runLoopScript(ref Provider provider, ref ChatMessage[] messages,
    JSONValue schemas, ToolContext ctx, ref CliOptions opts, TurnView view,
    const size_t contextBudget, const(string) cmdArg)
{
    LoopPlan plan;
    string failure;
    if (!parseLoopArgs(cmdArg, plan, failure))
    {
        stderr.writeln(errorBlock(failure, colorFor(stderr)));
        return;
    }
    const body = parseInputLine(plan.prompt);
    if (!body.raw.length)
    {
        stderr.writeln(errorBlock("error: /loop prompt parsed as empty",
            colorFor(stderr)));
        return;
    }
    if (body.isCommand || body.isCustom)
    {
        stderr.writeln(errorBlock(loopSlashBodyError, colorFor(stderr)));
        return;
    }
    interruptRequested = false;
    termRequested = false;
    // Ctrl-C and SIGTERM stop the loop rather than killing the run: the
    // interrupt handler wakes the wait, the term handler lets the
    // iteration in flight finish, and a second SIGTERM leaves at once.
    // The prior dispositions go back when the loop ends.
    sigaction_t intAct;
    intAct.sa_handler = &interruptHandler;
    auto priorInt = new sigaction_t;
    sigaction(SIGINT, &intAct, priorInt);
    sigaction_t termAct;
    termAct.sa_handler = &loopTermHandler;
    auto priorTerm = new sigaction_t;
    sigaction(SIGTERM, &termAct, priorTerm);
    scope (exit)
    {
        sigaction(SIGINT, priorInt, null);
        sigaction(SIGTERM, priorTerm, null);
    }
    const preview = loopPromptPreview(plan.prompt);
    stderr.writeln(hintLine(format("[loop start] interval=%s prompt='%s'",
        formatLoopDuration(plan.seconds), preview), colorFor(stderr)));
    bool hadInterrupt;
    MonoTime lastInterrupt;
    size_t iteration;
    while (true)
    {
        ++iteration;
        stderr.writeln(hintLine(format("[loop iter %s - %s] running: %s",
            iteration, timeLabel(), preview), colorFor(stderr)));
        const got = runLoopIteration(provider, messages, plan.prompt, schemas,
            ctx, forkMaxTurns(opts, ctx), contextBudget, view);
        if (got.interrupted)
        {
            const now = MonoTime.currTime;
            if (hadInterrupt
                && (now - lastInterrupt).total!"msecs" < doubleTapWindowMs)
            {
                stderr.writeln(warningBlock(
                    "[loop] double-tap interrupt, exiting.", colorFor(stderr)));
                break;
            }
            hadInterrupt = true;
            lastInterrupt = now;
            stderr.writeln(warningBlock(format(
                    "[loop iter %s] interrupted; press Ctrl-C again within %ss to exit the loop.",
                    iteration, doubleTapWindowMs / 1000),
                colorFor(stderr)));
            if (!sleepInterruptible(plan.seconds))
                break;
            continue;
        }
        if (got.error.length)
            stderr.writeln(warningBlock(format("[loop iter %s] error: %s",
                iteration, loopErrorText(got.error)), colorFor(stderr)));
        else
        {
            if (got.answer.length)
            {
                stdout.writeln(isTerminal(stdout)
                    ? stripControls(got.answer) : got.answer);
                stdout.writeln();
            }
            if (got.exhausted)
                stderr.writeln(warningBlock(format(
                        "[loop iter %s] max turns reached.", iteration),
                    colorFor(stderr)));
        }
        if (!sleepInterruptible(plan.seconds))
            break;
    }
    stderr.writeln(hintLine(format("loop stopped after %s iteration%s",
        iteration, iteration == 1 ? "" : "s"), colorFor(stderr)));
}

/++
The live status line the reviewers share: one spinner retitled as each
reviewer reports its turns and tools, then done or failed.
+/
private final class ReviewerBoard
{
    private string[] names;
    private string[string] status;
    private size_t[string] turns;
    private Spinner spinner;
    private Mutex lock;

    this(string[] names, Spinner spinner)
    {
        lock = new Mutex;
        this.names = names;
        this.spinner = spinner;
        foreach (const name; names)
            status[name] = "starting";
    }

    /// Fold one reviewer's progress into the shared line.
    void update(const(string) name, const size_t turn, const(string) tool)
    {
        synchronized (lock)
        {
            if (turn)
                turns[name] = turn;
            auto text = format("%s/%s", turns[name], simplifyReviewerMaxTurns);
            if (tool.length)
                text ~= " " ~ tool;
            status[name] = text;
            repaint();
        }
    }

    /// Mark one reviewer done or failed on the shared line.
    void finish(const(string) name, const bool failed)
    {
        synchronized (lock)
        {
            status[name] = failed ? "failed" : "done";
            repaint();
        }
    }

    /// One reviewer's turn count, read once the threads have joined.
    size_t turnsOf(const(string) name)
    {
        synchronized (lock)
            return turns[name];
    }

    private void repaint()
    {
        string line;
        foreach (const name; names)
            line ~= (line.length ? " \u00b7 " : "") ~ name ~ " " ~ status[name];
        spinner.setLabel(format("Reviewing (%s)", line));
    }
}

/++
One reviewer: its own messages, schemas cut to the read-only tools, a
context with fresh scaffolding and no session state, and a quiet view
that feeds the board instead of the terminal. Its report comes back as
`answer`, or as `failure` when the loop threw.
+/
private final class ReviewerJob
{
    string name; /// the lens this reviewer works under
    string brief; /// that lens's brief, for its prompt
    string focus; /// the scope the user asked for, already stripped
    Provider provider; /// a copy: the cache stays off the threads
    JSONValue schemas; /// the read-only cut of the session's tools
    ToolContext ctx; /// fresh scaffolding, no conversation state
    size_t contextBudget; /// the session's byte budget for one request
    ReviewerBoard board; /// where its progress is reported
    shared(bool)* cancel; /// raised when the batch is cut short
    string answer; /// the report, when the loop returned
    string failure; /// the error, when the loop threw
    bool hitCap; /// the turn cap ended the run
    size_t turns; /// turns the loop ran, from the board
    long seconds; /// wall time, rounded to whole seconds

    /// Run the reviewer loop and keep whatever it came back with.
    void run()
    {
        const started = MonoTime.currTime;
        try
        {
            SimplifyLens lens;
            lens.name = name;
            lens.brief = brief;
            ChatMessage[] messages = [
                systemChatMessage(simplifyReviewerSystem),
                userChatMessage(simplifyReviewerPrompt(lens, focus)),
            ];
            TurnView view;
            view.progress = File("/dev/null", "w");
            view.quiet = true;
            view.onEvent = (size_t turn, const(string) tool) =>
                board.update(name, turn, tool);
            answer = runTurns(provider, messages, schemas, ctx,
                simplifyReviewerMaxTurns, contextBudget, view,
                LoopExtras(cancel, &hitCap));
            turns = board.turnsOf(name);
            board.finish(name, false);
        }
        catch (Exception e)
        {
            failure = e.msg;
            board.finish(name, true);
        }
        seconds = cast(long)((MonoTime.currTime - started).total!"msecs"
            / 1000.0 + 0.5);
    }
}

/++
The request the reviewers send: the session's schemas cut to the
read-only tools, so no mutating call ever appears in their context.
+/
private JSONValue filterSimplifySchemas(JSONValue schemas)
{
    if (schemas.type != JSONType.array)
        return schemas;
    JSONValue[] kept;
    foreach (entry; schemas.array)
        if (simplifyReviewerTools.canFind(entry["function"]["name"].str))
            kept ~= entry;
    JSONValue filtered;
    filtered = kept;
    return filtered;
}

/++
/simplify's first half: three read-only reviewers run in parallel over
their own copies of the session's state, their prose reports come back,
and the task the main agent then runs is built from them. Returns null
with `interrupted` set when Ctrl-C cut the batch short.
+/
private string prepareSimplify(const(string) cmdArg, ref Provider provider,
    JSONValue schemas, ToolContext ctx, const size_t contextBudget,
    TurnView view, out bool interrupted)
{
    interrupted = false;
    string focus = cmdArg.strip();
    view.line("simplify: running three read-only reviewers in parallel");
    string[] names;
    foreach (lens; simplifyLenses)
        names ~= lens.name;
    auto spinner = new Spinner;
    auto board = new ReviewerBoard(names, spinner);
    ReviewerJob[] jobs;
    shared(bool) cancel;
    foreach (lens; simplifyLenses)
    {
        auto job = new ReviewerJob;
        job.name = lens.name;
        job.brief = lens.brief;
        job.focus = focus;
        job.provider = provider;
        job.provider.cache = null; // one cache handle is not for threads
        job.schemas = filterSimplifySchemas(schemas);
        // The reviewer sees the session's roots and caps, fresh
        // scaffolding, and none of the conversation's state.
        job.ctx = ctx;
        job.ctx.allowedTools = simplifyReviewerTools;
        job.ctx.mcp = null;
        job.ctx.skills = null;
        job.ctx.tracker = new FileAccessTracker;
        job.ctx.thinking = new ThinkingState;
        job.ctx.todo = new TodoState;
        job.ctx.snapshot = null;
        job.ctx.images = null;
        job.ctx.summaries = null;
        job.ctx.messagesBox = null;
        job.ctx.extraWriteRoots = null;
        job.contextBudget = contextBudget;
        job.board = board;
        job.cancel = addressOfFlag(cancel);
        jobs ~= job;
    }
    spinner.start("Reviewing (simplify: reviewers inspecting the workspace)");
    scope (exit) spinner.stop();
    Thread[] threads;
    foreach (job; jobs)
    {
        auto thread = new Thread(&job.run);
        thread.start();
        threads ~= thread;
    }
    // Ctrl-C reaches the batch through the shared flag: this thread
    // notices its own interrupt, raises the flag, and the reviewers
    // stop at their next turn boundary.
    while (!interruptRequested && threads.any!(t => t.isRunning))
        Thread.sleep(msecs(50));
    if (interruptRequested)
        atomicStore(cancel, true);
    foreach (thread; threads)
        thread.join();
    spinner.stop();
    if (interruptRequested)
    {
        interrupted = true;
        stderr.writeln(warningBlock(simplifyAbortText, colorFor(stderr)));
        return null;
    }
    string[] reports;
    foreach (job; jobs)
    {
        if (job.failure.length)
        {
            reports ~= format("The %s reviewer was unavailable: %s",
                job.name, job.failure);
            stderr.writeln(warningBlock(
                format("simplify: %s reviewer failed: %s",
                    job.name, job.failure), colorFor(stderr)));
            continue;
        }
        auto report = trimSimplifyReport(job.answer);
        if (job.hitCap)
            report ~= "\n[reviewer reached its turn limit]";
        reports ~= report;
        view.line(format("simplify: %s reviewer finished after %s turns in %ss "
                ~ "(%s chars of advice)",
                job.name, job.turns, job.seconds, report.length));
    }
    view.line("simplify: reviewer reports collected; main agent is applying findings");
    return simplifyMainPrompt(focus, simplifyReportsText(reports));
}

/++
One completed turn for the rolling summaries: the state asks for the
recent turns to be summarized when its interval comes up. Nothing sends
when the feature is off or a Ctrl-C already landed — the summarize call
swallows its own abort, so the caller checks the flag after this.
+/
private void checkpointTurn(ref Provider provider, const ToolContext ctx,
    ChatMessage[] messages)
{
    auto state = summariesOf(ctx);
    if (state is null || interruptRequested)
        return;
    Provider summarizer = provider;
    state.maybeSummarize(messages,
        (const(string) text, const(string) prompt) =>
            summarizeExcerpt(summarizer, text, prompt));
}

/++
The overflow path of a refusal: the lowest-importance middle turns drop
behind a model recap and the condensed view comes back ready to send.
False when nothing condensed — no droppable middle, or the recap did not
shrink the request — so the caller falls through to its quarter-budget
retry. The history itself is never rewritten: the recap rides in the
request only, keeping the snapshot generation guards honest about what
the session actually kept.
+/
private bool condenseOverflow(ref Provider provider, ChatMessage[] messages,
    size_t contextBudget, const FittedRequest refused,
    const(string) summaryFallback, const(string) goalRecap,
    out FittedRequest condensed)
{
    Provider summarizer = provider;
    string delegate(const(string)) summarizeRecap =
        (const(string) text) => summarizeExcerpt(summarizer, text);
    auto kept = dropMiddleTurns(messages, summarizeRecap, summaryFallback,
        goalRecap);
    if (kept is null)
        return false;
    condensed = fitRequest(kept, contextBudget);
    return estimateBytes(condensed.messages) < estimateBytes(refused.messages);
}

/++
One chat call with its sizing. An overflow-shaped refusal (its carried
body reads like a context-limit rejection) condenses first: the
lowest-importance middle turns drop behind a model recap and the view is
sent once more at the full budget. Every other refusal (400/413/422: a
prompt longer than the window among the reasons) is sent once more at a
quarter of the budget, which holds back more turns and shrinks what is
left. When a retry view sizes the same as the refused one there is
nothing left to cut, so the refusal surfaces instead of being repeated.
+/
private ChatReply chatWithRetry(ref Provider provider, ChatMessage[] messages,
    JSONValue schemas, size_t contextBudget, const(string) summaryFallback,
    const(string) goalRecap, TurnView view)
{
    void report(const FittedRequest fitted)
    {
        if (fitted.prunedResults || fitted.droppedMessages || !fitted.fits)
            view.context(format("%s tool results pruned, %s messages held back%s",
                    fitted.prunedResults, fitted.droppedMessages,
                    fitted.fits ? "" : "; still over budget"));
    }

    auto request = fitRequest(messages, contextBudget);
    report(request);
    try
        return provider.chat(request.messages, schemas);
    catch (HTTPStatusException e)
    {
        if (!isRejectedRequest(e.status))
            throw e;
        if (interruptRequested) // Ctrl-C raced the refusal: nothing re-sends
            throw new Exception("interrupted");
        // An image in the prompt is the likeliest reason for a refusal:
        // take it out once and send the same view again before cutting
        // anything else. An image nobody has answered yet is replaced by
        // the explanation, so the model knows it never saw one.
        if (hasImageContent(messages) && isImageStrippableRejection(e.status))
        {
            if (imagePending(messages))
                replaceLastImageMessage(messages, format(
                        "[image] The provider rejected the request while the image "
                            ~ "was attached, so it was removed and could not be "
                            ~ "analyzed: HTTP %s. Inform the user; if the model does "
                            ~ "not support image input, suggest a vision-capable model.",
                        e.status));
            stripImageContent(messages, imageStrippedNote);
            view.error("model rejected the image, retrying without it");
            auto withoutImages = fitRequest(messages, contextBudget);
            report(withoutImages);
            return provider.chat(withoutImages.messages, schemas);
        }
        // An overflow-shaped refusal condenses: the lowest-importance
        // middle turns drop behind a model recap and the condensed view
        // goes out once more. History is never rewritten — the recap
        // rides in the request only, so the snapshot generation guards
        // stay honest about what the session actually kept.
        FittedRequest condensed;
        if (looksLikeContextOverflow(e.msg)
                && condenseOverflow(provider, messages, contextBudget,
                    request, summaryFallback, goalRecap, condensed)
                && !interruptRequested) // the summarize call swallows its abort
        {
            view.context(
                "context window exceeded, dropped low-importance middle turns...");
            report(condensed);
            return provider.chat(condensed.messages, schemas);
        }
        if (interruptRequested) // ...and an interrupted turn must not re-send
            throw new Exception("interrupted");
        auto smaller = fitRequest(messages, contextBudget / contextRetryDivisor);
        if (estimateBytes(smaller.messages) == estimateBytes(request.messages))
            throw e; // nothing left to cut; the refusal would repeat
        report(smaller);
        view.context(format("request refused (%s), one retry with a smaller view",
                e.status));
        return provider.chat(smaller.messages, schemas);
    }
}

/++
Address of a stack local for boxing into the context. The cast is
confined here: -preview=safer rejects the escape statically, and the
pointer stays valid because the owner's frame outlives every call that
reads it.
+/
private ChatMessage[]* boxAddressOf(ref ChatMessage[] m) @trusted
{
    return cast(ChatMessage[]*) &m;
}

/++
Address of the batch's cancel flag for the reviewer jobs. Same
confined cast as `boxAddressOf`: the jobs are joined before this frame
dies, so the pointer is read only while it is valid.
+/
private shared(bool)* addressOfFlag(ref shared bool flag) @trusted
{
    return cast(shared(bool)*) &flag;
}

/++
Render snapshot history into the system message each turn, stripping any
prior injection first so repeated turns and queued input never stack it.
+/
private void injectSnapshotHistory(ref ChatMessage[] messages, SnapshotState snap)
{
    if (snap is null || !messages.length || messages[0].role != "system")
        return;
    auto injection = snap.injectIntoPrompt();
    auto base = messages[0].getAllTextContent();
    const marker = "\n\n" ~ SnapshotState.historySentinel;
    auto at = base.indexOf(marker);
    if (at >= 0)
        base = base[0 .. at];
    if (!injection.length && at < 0)
        return; // nothing to add and no stale injection to strip
    messages[0].content = ChatMessageContent(base ~ (injection.length ? marker ~ injection : ""));
}

/// Fold the images view_image staged into the history as one synthetic
/// user turn. Runs after each tool batch, so the model sees them on its
/// next request; an empty stash adds nothing.
private void injectImages(ref ChatMessage[] messages, ImageStash stash)
{
    if (stash is null || !stash.items.length)
        return;
    string[] urls;
    string[] questions;
    foreach (const item; stash.items)
    {
        urls ~= item.dataUrl;
        if (item.question.length)
            questions ~= item.question;
    }
    const text = imageSyntheticPrefix ~ " "
        ~ (questions.length ? join(questions, " ") : imageDefaultQuestion);
    messages ~= userChatMessageWithImages(text, urls);
    stash.items = null;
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
    import core.sys.posix.unistd : isatty; // STDIN_FILENO comes in above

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
