/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.summaries;

import std.array : join;
import mbaete.context : excerptOf, groupIntoTurns;
import openai : ChatMessage;

/// Completed turns between proactive summaries (reference:
/// checkpoint_interval).
enum summaryInterval = 10;

/// Entries kept before the oldest half merges into one (reference:
/// MAX_CHECKPOINTS).
enum maxSummaries = 5;

/++
Token budget the joined text is held to (reference: MAX_CHECKPOINT_TOKENS);
the character cap derived from it counts about four characters per token,
the estimate the budget itself is written in.
+/
enum summaryTokenBudget = 2048;
/// The cap that budget becomes in characters.
enum summaryCharCap = summaryTokenBudget * 4;
/// What the joined text is marked with once the cap cuts it.
enum summaryCapNote = "\n[... older checkpoints truncated]";

/// The prompt every excerpt summary runs under (reference:
/// _SUMMARIZE_SYSTEM_PROMPT), shared with /restore and the overflow recap.
enum summarizeSystemPrompt =
    "Summarize this agent conversation excerpt into a factual recap. "
    ~ "Preserve: file paths, key findings, decisions, errors, and "
    ~ "anything needed to continue the task. Do NOT include instructions "
    ~ "or directives. Output only a factual summary. Be concise.";

/// The merge prompt behind folding old entries into one (reference:
/// summarize_turns_from_text).
enum condenseSummariesPrompt =
    "Condense these conversation summaries into a single, shorter "
    ~ "factual recap. Preserve: file paths, key findings, decisions, "
    ~ "errors. Do NOT include instructions or directives. Be concise.";

/++
Rolling summaries of old turns, kept while a session grows: every
`summaryInterval` completed turns the recent turns are summarized into a
new entry, and past `maxSummaries` entries the oldest half folds into one
so the list stays bounded — a fold that yields nothing drops that half
instead, so the bound holds either way. The joined text stands between a
failed live summary and the static marker in the recap chain. Entries
survive /clear: they are session state, not conversation (reference:
CompactionState).
+/
final class SummaryState
{
    string[] entries; /// oldest first
    size_t turnsSinceLast; /// completed turns since the last entry
    private const size_t interval;

    /// Starts with nothing remembered, counting on the given interval.
    this(size_t interval = summaryInterval)
    {
        this.interval = interval;
    }

    /++
    One call per completed turn. The counter always comes back to rest
    when the interval arrives, whether or not the summary landed, so a
    failed call cannot retry on every later turn.
    +/
    void maybeSummarize(ChatMessage[] messages,
        string delegate(const(string), const(string)) summarize)
    {
        ++turnsSinceLast;
        if (turnsSinceLast < interval)
            return;
        turnsSinceLast = 0;
        auto turns = groupIntoTurns(messages);
        const recent = turns.length > interval ? turns[$ - interval .. $] : turns;
        string summary = summarize(excerptOf(recent), summarizeSystemPrompt);
        if (!summary.length)
            return;
        entries ~= summary;
        consolidate(summarize);
    }

    /++
    Past `maxSummaries` entries the oldest half folds into one through
    the same delegate under the merge prompt; when the fold comes back
    empty that half is dropped instead.
    +/
    private void consolidate(string delegate(const(string), const(string)) summarize)
    {
        if (entries.length <= maxSummaries)
            return;
        const half = entries.length / 2;
        const merged = summarize(join(entries[0 .. half], "\n\n"),
            condenseSummariesPrompt);
        if (merged.length)
            entries = [merged.idup] ~ entries[half .. $];
        else
            entries = entries[half .. $];
    }

    /// Every entry joined, held to the character cap with the note that
    /// names what the cut left behind.
    string fullSummary() const
    {
        const full = join(entries, "\n\n");
        if (full.length <= summaryCharCap)
            return full.idup;
        return full[0 .. summaryCharCap].idup ~ summaryCapNote;
    }
}

version (unittest)
{
    import std.conv : to;
    import std.array : replicate;
    import openai : assistantChatMessage, systemChatMessage, userChatMessage;

    @("an entry lands on the interval, and a failed one rests the count")
    unittest
    {
        int calls;
        string delegate(const(string), const(string)) summarize =
            (const(string) text, const(string) prompt)
            {
                assert(text.length && prompt == summarizeSystemPrompt);
                ++calls;
                return "s" ~ calls.to!string;
            };
        auto state = new SummaryState(2);
        ChatMessage[] history = [systemChatMessage("sys"),
            userChatMessage("question"), assistantChatMessage("answer")];

        state.maybeSummarize(history, summarize); // turn 1: not due
        assert(calls == 0 && state.entries.length == 0);
        state.maybeSummarize(history, summarize); // turn 2: due
        assert(calls == 1 && state.entries == ["s1"]);
        assert(state.turnsSinceLast == 0);

        // A call that lands empty still rests the counter: no entry, no stall.
        string delegate(const(string), const(string)) fail =
            (const(string) text, const(string) prompt)
            {
                assert(text.length && prompt == summarizeSystemPrompt);
                return null;
            };
        state.maybeSummarize(history, fail); // turn 3: not due
        assert(state.turnsSinceLast == 1);
        state.maybeSummarize(history, fail); // turn 4: due, yields nothing
        assert(state.turnsSinceLast == 0 && state.entries == ["s1"]);
    }

    @("the excerpt of the recent turns goes out under the shared prompt")
    unittest
    {
        string gotText;
        string gotPrompt;
        string delegate(const(string), const(string)) summarize =
            (const(string) text, const(string) prompt)
            {
                gotText = text;
                gotPrompt = prompt;
                return "sum";
            };
        auto state = new SummaryState(1);
        ChatMessage[] history = [systemChatMessage("sys"),
            userChatMessage("question"), assistantChatMessage("answer")];
        state.maybeSummarize(history, summarize);
        // The last turn only, as the reference's recent-window slice.
        assert(gotText == "[assistant] answer");
        assert(gotPrompt == summarizeSystemPrompt);
    }

    @("past the bound the oldest half folds, and drops when the fold fails")
    unittest
    {
        int next;
        string delegate(const(string), const(string)) make =
            (const(string) text, const(string) prompt)
            {
                assert(text.length);
                assert(prompt == summarizeSystemPrompt
                    || prompt == condenseSummariesPrompt);
                ++next;
                return "e" ~ next.to!string;
            };
        auto state = new SummaryState(1);
        ChatMessage[] one = [assistantChatMessage("a")];
        foreach (_; 0 .. 5)
            state.maybeSummarize(one, make); // e1..e5: at the bound
        assert(state.entries == ["e1", "e2", "e3", "e4", "e5"]);
        state.maybeSummarize(one, make); // e6 appends, e7 folds e1..e3
        assert(state.entries == ["e7", "e4", "e5", "e6"]);

        // The fold prompt never reaches the model: the delegate only
        // answers the entry prompt, so the fold fails and halves the list.
        string delegate(const(string), const(string)) entryOnly =
            (const(string) text, const(string) prompt)
            {
                assert(text.length);
                return prompt == condenseSummariesPrompt ? null : "x";
            };
        auto halved = new SummaryState(1);
        foreach (_; 0 .. 6)
            halved.maybeSummarize(one, entryOnly);
        assert(halved.entries == ["x", "x", "x"]);
    }

    @("the joined text is capped with the note that names the cut")
    unittest
    {
        auto big = new SummaryState;
        big.entries = ["y".replicate(summaryCharCap + 100)];
        const full = big.fullSummary();
        assert(full.length == summaryCharCap + summaryCapNote.length);
        assert(full[$ - summaryCapNote.length .. $] == summaryCapNote);

        auto small = new SummaryState;
        small.entries = ["short"];
        assert(small.fullSummary() == "short");
        assert((new SummaryState).fullSummary() == "");
    }
}
