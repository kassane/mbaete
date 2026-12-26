/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.lineedit;

/++
Raw-mode line editing at the interactive prompt.

The terminal half is `LineReader`. Everything it acts on -- the line
itself, the recall stack, the decoding of a key, where the cursor
lands -- is a plain function or struct that knows nothing about
termios, and those are what the unittests exercise.

The driver owns the terminal only while it is reading: raw mode is
borrowed for one line and handed back on every exit, so a turn running
between prompts sees the ordinary driver echo that the queue drain
relies on.
+/

import std.algorithm : canFind;
import std.format : format;
import std.path : buildPath, dirName;
import std.string : indexOf, splitLines;

import std.file : exists, mkdirRecurse, readText;
import std.stdio : File;

import mbaete.completer : Completion, commonPrefix;
import mbaete.config : runtimeDirName;
import mbaete.sanitize : stripControls, stripEscapes;
import mbaete.ui : fallbackColumns, hintLine;

import core.stdc.errno : EINTR, errno;
import core.sys.posix.poll : POLLIN, nfds_t, poll, pollfd;
import core.sys.posix.sys.ioctl : TIOCGWINSZ, winsize, ioctl;
import core.sys.posix.termios : ECHO, ICANON, ICRNL, IEXTEN, IXON,
    TCSANOW, tcgetattr, tcsetattr, termios, VMIN, VTIME;
import posix = core.sys.posix.unistd;

/// What the lines typed at the prompt are called in the runtime
/// directory: they are input, not the conversation transcript.
enum inputHistoryFileName = "input_history";
/// Lines the history keeps; the oldest go first.
enum uint maxInputHistoryLines = 500;

/// Milliseconds a lone Escape has to prove a sequence follows it.
private enum int escapeTimeoutMs = 50;
/// Reads used to gather one Escape sequence: the first waits for the
/// deadline, the rest only take what the terminal already buffered.
private enum uint escapeReadAttempts = 3;
/// Bytes one Escape sequence may occupy.
private enum size_t sequenceBytes = 32;
/// Scratch for reads; heap, because the pointer leaves the reader.
private enum size_t ioBytes = sequenceBytes;
/// The byte that opens an Escape sequence.
private enum ubyte escapeByte = 0x1B;
/// A lone Escape, as it comes back when no sequence followed it.
private enum string escapeText = "\x1b";
/// The marker ^R draws while a query is being typed.
private enum string searchPrompt = "(reverse-i-search)`%s': ";

/// Letters that end an Escape sequence; digits and ';' run on.
private bool endsSequence(const char c)
{
    return (c >= 'A' && c <= 'Z') || c == '~';
}

/++
How many bytes of `seq` make up a whole Escape sequence, or 0 when none
does: a sequence ends on a letter or on '~', while digits and ';' run on
to it.
+/
private size_t escapeLength(const(char)[] seq)
{
    if (seq.length < 2 || (seq[1] != '[' && seq[1] != 'O'))
        return 0;
    if (seq[1] == 'O')
        return seq.length > 2 ? 3 : 0;
    foreach (size_t i, const char c; seq[2 .. $])
        if (endsSequence(c))
            return i + 3;
    return 0;
}

/// How a read ended.
enum ReadEnd
{
    submitted, /// Enter: `text` holds the line
    eof, /// Ctrl-D on an empty line, or the terminal went away
    interrupted, /// Ctrl-C: `text` holds whatever was half-typed
    timedOut, /// the read deadline passed with the line still empty
}

/// One completed read.
struct ReadResult
{
    ReadEnd end; /// how the read ended
    string text; /// the line, or what was half-typed when Ctrl-C cut in
}

/++
What ^R left the reader with: back to the draft, done with it, or cut
short by Ctrl-C.
+/
private enum Search
{
    editing, /// ^G or Escape: the draft is back and typing continues
    submitted, /// Enter: what ^R recalled is the line
    interrupted, /// Ctrl-C
}

/// Where the lines typed at the prompt are remembered.
string inputHistoryPath(const(string) baseDir)
{
    return buildPath(baseDir, runtimeDirName, inputHistoryFileName);
}

/// A key the terminal delivered.
private enum Key
{
    none, /// nothing usable arrived
    text, /// `Press.text` carries what to insert
    enter,
    newline, /// ^J, or Shift+Enter's own sequences
    backspace,
    deleteChar,
    left,
    right,
    up,
    down,
    home,
    end,
    killToEnd,
    killToStart,
    killWord,
    searchStart, /// ^R: look back through what was typed before
    searchCancel, /// ^G: give up a search and put the draft back
    tab, /// Tab: what the line could become
    eof, /// ^D: delete forward, or end the read when the line is empty
    signalled, /// a signal interrupted the wait
    timedOut, /// the read deadline passed with nothing typed
}

/// One decoded keypress.
private struct Press
{
    Key key;
    string text;
}

/// Rows below the first line and columns from that row's start.
private struct Position
{
    size_t row;
    size_t col;
}

// ---------- the line ----------

/++
The line being edited and where the cursor sits in it.

The cursor is a byte offset that always lands on a code point, so
moving left and right steps over a whole character rather than into
the middle of one.
+/
private struct EditBuffer
{
    private char[] text;
    private size_t cursor;

    @property private bool empty() const
    {
        return text.length == 0;
    }

    private void reset(const(string) s)
    {
        text = s.dup;
        cursor = text.length;
    }

    private void insert(const(char)[] s)
    {
        text = text[0 .. cursor] ~ s ~ text[cursor .. $];
        cursor += s.length;
    }

    /// Put `s` where [from .. to) sits and leave the cursor after it.
    private void replace(const size_t from, const size_t to, const(string) s)
    {
        text = text[0 .. from] ~ s ~ text[to .. $];
        cursor = from + s.length;
    }

    private void backspace()
    {
        if (!cursor)
            return;
        const from = runeStart(text, cursor - 1);
        text = text[0 .. from] ~ text[cursor .. $];
        cursor = from;
    }

    private void del()
    {
        if (cursor >= text.length)
            return;
        const to = runeEnd(text, cursor);
        text = text[0 .. cursor] ~ text[to .. $];
    }

    private void left()
    {
        if (cursor)
            cursor = runeStart(text, cursor - 1);
    }

    private void right()
    {
        if (cursor < text.length)
            cursor = runeEnd(text, cursor);
    }

    private void home()
    {
        cursor = 0;
    }

    private void finish()
    {
        cursor = text.length;
    }

    private void killToEnd()
    {
        text = text[0 .. cursor];
    }

    private void killToStart()
    {
        text = text[cursor .. $];
        cursor = 0;
    }

    /// Drop the word before the cursor, as ^W does: the blanks first,
    /// then the word they separated.
    private void killWord()
    {
        if (!cursor)
            return;
        size_t at = cursor;
        while (at > 0 && isBlank(text[at - 1]))
            at--;
        while (at > 0 && !isBlank(text[at - 1]))
            at = runeStart(text, at - 1);
        text = text[0 .. at] ~ text[cursor .. $];
        cursor = at;
    }
}

private bool isBlank(const char c)
{
    return c == ' ' || c == '\t' || c == '\n';
}

/// The first byte of the code point that byte `i` belongs to.
private size_t runeStart(const(char)[] s, size_t i)
{
    while (i > 0 && (s[i] & 0xC0) == 0x80)
        i--;
    return i;
}

/// The first byte after the code point that starts at `i`.
private size_t runeEnd(const(char)[] s, size_t i)
{
    i++;
    while (i < s.length && (s[i] & 0xC0) == 0x80)
        i++;
    return i;
}

// ---------- recall ----------

/++
Lines typed before this one, newest last.

Up and Down walk them. The line being edited when the walk starts is
kept aside, so reaching the newest end puts it back instead of
leaving the user parked in the history with no way home.
+/
private struct History
{
    private string[] entries;
    private size_t index; /// entries.length while nobody is walking
    private string draft;

    private void add(const(string) line)
    {
        if (!line.length)
            return;
        if (entries.length && entries[$ - 1] == line)
            return;
        entries ~= line;
        if (entries.length > maxInputHistoryLines)
            entries = entries[$ - maxInputHistoryLines .. $];
        index = entries.length;
        draft = null;
    }

    /// One step older; false when the oldest is already showing.
    private bool older(ref EditBuffer buf)
    {
        if (!entries.length || index == 0)
            return false;
        if (index == entries.length)
            draft = buf.text.idup;
        index--;
        buf.reset(entries[index]);
        return true;
    }

    /// One step newer; reaching the newest end restores the draft.
    private bool newer(ref EditBuffer buf)
    {
        if (index >= entries.length)
            return false;
        index++;
        buf.reset(index == entries.length ? draft : entries[index]);
        return true;
    }
}

/++
The newest entry below `above` containing `query`, or entries.length
when nothing does. ^R narrows the walk by lowering `above` past the
match it just showed, so pressing it again steps further back.
+/
private size_t findNewest(const History history, const(string) query,
    const size_t above)
{
    if (!query.length)
        return history.entries.length;
    for (size_t i = above; i > 0; --i)
        if (history.entries[i - 1].canFind(query))
            return i - 1;
    return history.entries.length;
}

/// One history line, written so an embedded newline survives the file.
private string escapeEntry(const(string) s)
{
    string result;
    foreach (const char c; s)
    {
        if (c == '\\')
            result ~= `\\`;
        else if (c == '\n')
            result ~= `\n`;
        else
            result ~= c;
    }
    return result;
}

private string unescapeEntry(const(string) s)
{
    string result;
    for (size_t i = 0; i < s.length; i++)
    {
        if (s[i] != '\\' || i + 1 >= s.length)
        {
            result ~= s[i];
            continue;
        }
        i++;
        result ~= s[i] == 'n' ? '\n' : s[i];
    }
    return result;
}

// ---------- keys ----------

/// ^A, ^E, ^K, ^U and friends, which arrive as single control bytes.
private Press decodeControl(const char b)
{
    switch (b)
    {
    case 0x0D:
        return Press(Key.enter);
    case 0x0A:
        return Press(Key.newline);
    case 0x09:
        return Press(Key.tab);
    case 0x7F, 0x08:
        return Press(Key.backspace);
    case 0x01:
        return Press(Key.home);
    case 0x05:
        return Press(Key.end);
    case 0x0B:
        return Press(Key.killToEnd);
    case 0x15:
        return Press(Key.killToStart);
    case 0x17:
        return Press(Key.killWord);
    case 0x12:
        return Press(Key.searchStart);
    case 0x07:
        return Press(Key.searchCancel);
    case 0x04:
        return Press(Key.eof);
    default:
        // Anything else below 0x20 has no binding here, and a byte at
        // or above 0x20 is text. A lone Escape never reaches this
        // function: the reader takes it down the sequence path and only
        // hands it back as text when nothing followed it in time.
        if (b < 0x20 || b == 0x7F)
            return Press(Key.none);
        return Press(Key.text, [b].idup);
    }
}

/++
An Escape sequence: the arrow keys, Home and End, Delete, and the two
shapes Shift+Enter reaches for.

Anything unrecognised inserts nothing rather than the Escape byte
itself, because the sequence was consumed as a sequence; a genuinely
lone Escape never gets here -- it arrives as text from `decodeControl`.
+/
private Press decodeEscape(const(char)[] seq)
{
    if (seq.length < 2 || (seq[1] != '[' && seq[1] != 'O'))
    {
        return Press(Key.none);
    }

    const auto body = seq[2 .. $];

    // SS3: application cursor keys, ESC O <letter>.
    if (seq[1] == 'O')
    {
        if (body.length == 1)
        {
            switch (body[0])
            {
            case 'A':
                return Press(Key.up);
            case 'B':
                return Press(Key.down);
            case 'C':
                return Press(Key.right);
            case 'D':
                return Press(Key.left);
            case 'H':
                return Press(Key.home);
            case 'F':
                return Press(Key.end);
            default:
                break;
            }
        }
        return Press(Key.none);
    }

    if (!body.length)
        return Press(Key.none);

    // Shift+Enter: the two encodings terminals send for it.
    if (body == "13;2u" || body == "27;2;13~")
        return Press(Key.newline);

    if (body[0] >= '0' && body[0] <= '9')
    {
        // A numeric parameter, then '~' for the numbered keys.
        size_t semi;
        while (semi < body.length && body[semi] != ';' && body[semi] != '~')
            semi++;
        const params = body[0 .. semi];
        const tail = semi < body.length ? body[semi .. $] : null;
        if (tail.length && tail[0] == '~')
        {
            switch (params)
            {
            case "1", "7":
                return Press(Key.home);
            case "3":
                return Press(Key.deleteChar);
            case "4", "8":
                return Press(Key.end);
            default:
                return Press(Key.none);
            }
        }
        return Press(Key.none); // a modified key: nothing to do here
    }

    switch (body[0])
    {
    case 'A':
        return Press(Key.up);
    case 'B':
        return Press(Key.down);
    case 'C':
        return Press(Key.right);
    case 'D':
        return Press(Key.left);
    case 'H':
        return Press(Key.home);
    case 'F':
        return Press(Key.end);
    default:
        return Press(Key.none);
    }
}

// ---------- geometry ----------

/++
Rows below the first and columns from that row's start where `at`
bytes into (prefix ~ text) sit.

A newline starts a fresh row whatever column it lands in, and a row
that fills wraps; a continuation byte shares the column of the code
point it belongs to, so a wide character counts once.
+/
private Position locate(const(char)[] prefix, const(char)[] text,
    const size_t at, const size_t cols)
{
    Position p;
    void walk(const(char)[] s)
    {
        foreach (const char c; s)
        {
            if (c == '\n')
            {
                p.row++;
                p.col = 0;
                continue;
            }
            if ((c & 0xC0) == 0x80)
                continue;
            p.col++;
            if (p.col >= cols)
            {
                p.row++;
                p.col = 0;
            }
        }
    }

    if (at <= prefix.length)
    {
        walk(prefix[0 .. at]);
        return p;
    }
    walk(prefix);
    walk(text[0 .. at - prefix.length]);
    return p;
}

/++
Row the hardware cursor occupies once a position has been written.

A row filled exactly to its last column leaves the terminal holding
the wrap for the next character, so it reports one row above where the
next character would go.
+/
private size_t hardwareRow(const Position p)
{
    if (p.col > 0)
        return p.row;
    return p.row > 0 ? p.row - 1 : 0;
}

/// libc's TIOCGWINSZ: the pointer is handed to the kernel for the
/// call and comes straight back, which is what the safety rules
/// cannot see through a variadic prototype.
private ushort terminalWidth() @trusted
{
    winsize size;
    if (ioctl(posix.STDIN_FILENO, TIOCGWINSZ, &size) == 0)
        return size.ws_col;
    return 0;
}

private size_t terminalColumns()
{
    const cols = terminalWidth();
    return cols ? cols : fallbackColumns;
}

// ---------- the driver ----------

/// What waiting for input came back with.
private enum Ready
{
    ready,
    expired,
    signalled,
    failed,
}

/// Reads one edited line from a terminal in raw mode.
///
/// Holds raw mode only for the length of one `read`, so the terminal
/// is back in its ordinary state the moment the line is handed over,
/// however the read ends.
struct LineReader
{
    private EditBuffer buf;
    private History history;
    private termios saved;
    private bool raw;
    private size_t hwRow;
    private bool colored; /// the prompt came with color in it
    private string prefixShown; /// what stands before the line
    private string prefixPlain; /// its control-free twin, for geometry
    private string promptShown; /// the prompt, put back when ^R ends
    private string promptPlain;
    private File sink;
    private char[] io;
    private char[] backlog; /// keys that arrived alongside a sequence
    private string historyFile;

    /// What Tab offers: the candidates for the text typed so far. The
    /// driver sets it; null leaves Tab with nothing to do.
    Completion[]delegate(const(char)[] before) completer;

    /// How long `read` waits for the next key before it ends with
    /// `ReadEnd.timedOut`; -1 (the default) waits forever.
    int readTimeoutMs = -1;

    /// Load the history file and remember where to write it back.
    this(const(string) historyFile)
    {
        loadHistory(historyFile);
        this.historyFile = historyFile;
    }

    /// Draw `drawn` as the prompt and read a line against it.
    ReadResult read(const(string) drawn, File output)
    {
        sink = output;
        promptShown = drawn;
        promptPlain = stripEscapes(drawn);
        colored = drawn.length != promptPlain.length;
        prefixShown = promptShown;
        prefixPlain = promptPlain;
        buf = EditBuffer.init;
        hwRow = 0;
        backlog.length = 0;
        history.index = history.entries.length;
        if (io is null)
            io = new char[ioBytes];

        enterRaw();
        scope (exit)
            leaveRaw();

        refresh();
        while (true)
        {
            const got = nextKey();
            switch (got.key)
            {
            case Key.enter:
                return conclude(ReadEnd.submitted, buf.text.idup);

            case Key.signalled:
                // Ctrl-C abandons whatever was half-typed; the prompt
                // asks again and nothing reaches the model.
                return conclude(ReadEnd.interrupted, buf.text.idup);

            case Key.eof:
                if (buf.empty)
                    return conclude(ReadEnd.eof, null);
                buf.del();
                refresh();
                break;

            case Key.newline:
                buf.insert("\n");
                refresh();
                break;

            case Key.backspace:
                buf.backspace();
                refresh();
                break;

            case Key.deleteChar:
                buf.del();
                refresh();
                break;

            case Key.left:
                buf.left();
                refresh();
                break;

            case Key.right:
                buf.right();
                refresh();
                break;

            case Key.home:
                buf.home();
                refresh();
                break;

            case Key.end:
                buf.finish();
                refresh();
                break;

            case Key.killToEnd:
                buf.killToEnd();
                refresh();
                break;

            case Key.killToStart:
                buf.killToStart();
                refresh();
                break;

            case Key.killWord:
                buf.killWord();
                refresh();
                break;

            case Key.up:
                if (history.older(buf))
                    refresh();
                break;

            case Key.down:
                if (history.newer(buf))
                    refresh();
                break;

            case Key.tab:
                tabComplete();
                break;

            case Key.searchStart:
                final switch (reverseSearch())
                {
                case Search.editing:
                    break; // ^G: the draft is back, typing carries on
                case Search.submitted:
                    return conclude(ReadEnd.submitted, buf.text.idup);
                case Search.interrupted:
                    return conclude(ReadEnd.interrupted, buf.text.idup);
                }
                break;

            case Key.text:
                if (got.text.length)
                {
                    buf.insert(got.text);
                    refresh();
                }
                break;

            case Key.timedOut:
                // The deadline passed with the line still empty: the
                // caller fires what is due and asks again. Half-typed
                // text keeps waiting, so a pause mid-word never fires.
                if (buf.empty)
                    return conclude(ReadEnd.timedOut, null);
                break;

            default:
                break;
            }
        }
    }

    /++
    ^R, held until it is done with the keys. What is being typed goes
    aside and a query is typed instead: the newest line containing it
    stands in for the draft. ^R again walks back through earlier
    matches, Enter leaves the recalled line where it is, and ^G,
    Escape or an empty Backspace gives the search up and puts the
    draft back.
    ++/
    private Search reverseSearch()
    {
        string query;
        size_t above = history.entries.length; // ^R lowers this to step back
        const draft = buf.text.idup;
        const draftCursor = buf.cursor;

        void backToDraft()
        {
            buf.reset(draft);
            buf.cursor = draftCursor;
            prefixShown = promptShown;
            prefixPlain = promptPlain;
            refresh();
        }

        while (true)
        {
            const at = findNewest(history, query, above);
            buf.reset(at < history.entries.length ? history.entries[at] : null);
            prefixPlain = format(searchPrompt, query);
            prefixShown = hintLine(prefixPlain, colored);
            refresh();

            const got = nextKey();
            switch (got.key)
            {
            case Key.enter:
                prefixShown = promptShown;
                prefixPlain = promptPlain;
                return Search.submitted;

            case Key.signalled: // Ctrl-C abandons the search and the line
                backToDraft();
                return Search.interrupted;

            case Key.searchStart: // ^R again: step past this match
                // Only when there is an older one to show; at the
                // oldest match ^R holds the line instead of blanking it.
                if (at < history.entries.length &&
                    findNewest(history, query, at) < history.entries.length)
                    above = at;
                break;

            case Key.searchCancel:
                backToDraft();
                return Search.editing;

            case Key.backspace: // shrinks the query, gives up when empty
                if (!query.length)
                {
                    backToDraft();
                    return Search.editing;
                }
                size_t last = query.length;
                --last; // the query is not empty here
                query = query[0 .. runeStart(query, last)];
                above = history.entries.length;
                break;

            case Key.text:
                if (got.text == escapeText) // Escape gives up as ^G does
                {
                    backToDraft();
                    return Search.editing;
                }
                query ~= got.text;
                above = history.entries.length; // a new query searches again
                break;

            default:
                break; // arrows, kills and ^D mean nothing mid-search
            }
        }
    }

    /++
    Tab: what the line could become. One candidate takes its place,
    several put their shared prefix in first, and when no more can be
    typed the candidates stand under the line until the next key.
    +/
    private void tabComplete()
    {
        if (completer is null)
            return;
        const before = buf.text[0 .. buf.cursor];
        const options = completer(before);
        if (!options.length)
            return;
        if (options.length == 1)
        {
            apply(options[0]);
            refresh();
            return;
        }
        string common = options[0].text;
        foreach (const option; options[1 .. $])
            common = commonPrefix(common, option.text);
        // Every candidate starts with what is typed, so `common` only
        // carries something new when it runs past the typed part.
        if (common.length > options[0].back)
        {
            apply(Completion(options[0].back, common, null));
            refresh();
            return;
        }
        showCandidates(options);
    }

    /// Put the candidate where the typed part of the line sits.
    private void apply(const Completion option)
    {
        buf.replace(buf.cursor - option.back, buf.cursor, option.text);
    }

    /++
    What Tab found, under the line: one candidate per row, clipped to
    the terminal so a row never wraps. `hwRow` counts these rows too,
    so the next key clears them away with the rest of the drawing.
    +/
    private void showCandidates(const(Completion)[] options)
    {
        const cols = terminalColumns();
        const last = toDrawingEnd();
        string draw = "\n";
        foreach (const option; options)
            draw ~= candidateRow(option, cols) ~ "\n";
        sink.write(draw);
        sink.flush();
        hwRow = last + 1 + options.length;
    }

    /// One row of the list: the candidate, then what it does.
    private string candidateRow(const Completion option, const size_t cols)
    {
        string text = option.text;
        if (option.display.length)
            text ~= "  " ~ option.display;
        const nl = text.indexOf('\n');
        if (nl >= 0)
            text = text[0 .. nl]; // a description that runs on still holds one row
        text = stripControls(stripEscapes(text));
        const limit = cols > 1 ? cols - 1 : 1;
        if (text.length > limit)
            text = text[0 .. runeStart(text, limit)];
        return text;
    }

    /// Hand the line over: the drawing ends on its own row unless the
    /// read was EOF (the caller prints that newline), and a submitted
    /// line joins the history it will be recalled from.
    private ReadResult conclude(const ReadEnd end, const(string) text)
    {
        if (end != ReadEnd.eof)
            finishLine();
        if (end == ReadEnd.submitted)
        {
            history.add(text);
            appendHistory(text);
        }
        return ReadResult(end, text);
    }

    // -- terminal --

    /// tcgetattr into the saved struct; the pointer is libc's for the
    /// call only.
    private bool readTermios(scope termios* into) @trusted
    {
        return tcgetattr(posix.STDIN_FILENO, into) == 0;
    }

    /// tcsetattr from a struct that lives here or on the stack.
    private bool writeTermios(const scope termios* from) @trusted
    {
        return tcsetattr(posix.STDIN_FILENO, TCSANOW, from) == 0;
    }

    /// libc read on stdin into `into`; the pointer never leaves the
    /// call.
    private ptrdiff_t readStdin(scope void* into, const size_t count) @trusted
    {
        return posix.read(posix.STDIN_FILENO, into, count);
    }

    /// poll on stdin alone: the array lives on the stack for the call.
    private int pollStdin(const int timeoutMs) @trusted
    {
        pollfd[1] fds = [pollfd(posix.STDIN_FILENO, cast(short) POLLIN, 0)];
        return poll(&fds[0], 1, timeoutMs);
    }

    private void enterRaw()
    {
        if (posix.isatty(posix.STDIN_FILENO) == 0)
            return;
        if (!readTermios(&saved))
            return;
        auto rawTermios = saved;
        // Canonical mode would swallow the keys whole and echo them
        // back on top of the drawing; ISIG stays on so Ctrl-C still
        // reaches the handler that already knows what to do with it.
        rawTermios.c_lflag &= ~(ICANON | ECHO | IEXTEN);
        rawTermios.c_iflag &= ~(ICRNL | IXON);
        rawTermios.c_cc[VMIN] = 1;
        rawTermios.c_cc[VTIME] = 0;
        if (!writeTermios(&rawTermios))
            return;
        raw = true;
    }

    private void leaveRaw()
    {
        if (!raw)
            return;
        raw = false;
        writeTermios(&saved);
    }

    // -- drawing --

    private void refresh()
    {
        const cols = terminalColumns();
        const drawn = prefixPlain.length;
        const end = locate(prefixPlain, buf.text, drawn + buf.text.length,
            cols);
        const at = locate(prefixPlain, buf.text, drawn + buf.cursor, cols);

        string draw;
        // Back to the first row of the drawing and clear it whole: a
        // line that just got shorter must not leave its old tail.
        draw ~= "\r";
        if (hwRow > 0)
            draw ~= format("\x1b[%dA", hwRow);
        draw ~= "\x1b[0J";
        draw ~= prefixShown ~ buf.text;

        const from = hardwareRow(end);
        if (at.row < from)
            draw ~= format("\x1b[%dA", from - at.row);
        else if (at.row > from)
            draw ~= format("\x1b[%dB", at.row - from);
        draw ~= "\r";
        if (at.col > 0)
            draw ~= format("\x1b[%dC", at.col);

        sink.write(draw);
        sink.flush();
        hwRow = at.row;
    }

    /// Leave the drawing on its own row so whatever comes next starts
    /// at the left margin instead of inside the line.
    private void finishLine()
    {
        toDrawingEnd();
        sink.write("\n");
        sink.flush();
    }

    /// Move the cursor to the end of the drawing; the row it lands on,
    /// counting the drawing's first row as zero.
    private size_t toDrawingEnd()
    {
        const cols = terminalColumns();
        const drawn = prefixPlain.length;
        const end = locate(prefixPlain, buf.text, drawn + buf.text.length,
            cols);
        const at = locate(prefixPlain, buf.text, drawn + buf.cursor, cols);

        string draw;
        if (at.row < end.row)
            draw ~= format("\x1b[%dB", end.row - at.row);
        else if (at.row > end.row)
            draw ~= format("\x1b[%dA", at.row - end.row);
        draw ~= "\r";
        if (end.col > 0)
            draw ~= format("\x1b[%dC", end.col);
        sink.write(draw);
        sink.flush();
        return end.row;
    }

    // -- reading --

    private Press nextKey()
    {
        if (backlog.length)
        {
            // A keypress that came in with the last sequence is handed
            // out before this one waits for anything.
            io[0] = backlog[0];
            backlog = backlog[1 .. $];
        }
        else
        {
            final switch (wait(readTimeoutMs))
            {
            case Ready.ready:
                break;
            case Ready.expired:
                return Press(Key.timedOut);
            case Ready.signalled:
                return Press(Key.signalled);
            case Ready.failed:
                return Press(Key.eof);
            }

            const got = readStdin(&io[0], 1);
            if (got < 0)
                return errno == EINTR ? Press(Key.signalled) : Press(Key.eof);
            if (got == 0)
                return Press(Key.eof);
        }
        if (io[0] != escapeByte)
            return decodeControl(io[0]);

        // Escape: does a sequence follow it, or was it pressed alone?
        if (!backlog.length && wait(escapeTimeoutMs) != Ready.ready)
            return Press(Key.text, escapeText);

        size_t have;
        // Whatever the burst left behind comes first, a byte at a time,
        // so the read stops the moment the sequence stands complete and
        // the keys after it stay where they are.
        while (backlog.length && have + 1 < io.length &&
            !escapeLength(io[0 .. have + 1]))
        {
            io[have + 1] = backlog[0];
            backlog = backlog[1 .. $];
            have++;
        }
        foreach (uint attempt; 0 .. escapeReadAttempts)
        {
            if (have && escapeLength(io[0 .. have + 1]))
                break;
            if (wait(attempt == 0 ? escapeTimeoutMs : 0) != Ready.ready)
                break;
            // The Escape already sits in io[0]; what comes back is
            // appended after it, never over it.
            const more = readStdin(&io[have + 1], io.length - have - 1);
            if (more <= 0)
                break;
            have += more;
            if (have + 1 >= io.length)
                break;
        }
        if (!have)
            return Press(Key.text, escapeText);

        // A burst can carry the next keypress with it: everything past
        // the sequence waits for the read that asks for it.
        const seq = io[0 .. have + 1];
        const used = escapeLength(seq);
        if (!used)
            return Press(Key.none); // it never arrived in full
        if (used < seq.length)
            backlog ~= seq[used .. $];
        return decodeEscape(seq[0 .. used]);
    }

    private Ready wait(const int timeoutMs)
    {
        const got = pollStdin(timeoutMs);
        if (got > 0)
            return Ready.ready;
        if (got == 0)
            return Ready.expired;
        return errno == EINTR ? Ready.signalled : Ready.failed;
    }

    // -- history file --

    private void loadHistory(const(string) path)
    {
        if (!exists(path))
            return;
        string[] lines;
        try
            lines = readText(path).splitLines();
        catch (Exception)
            return;
        foreach (const line; lines)
            if (line.length)
                history.entries ~= unescapeEntry(line);
        if (history.entries.length > maxInputHistoryLines)
            history.entries = history.entries[$ - maxInputHistoryLines .. $];
        history.index = history.entries.length;
    }

    private void appendHistory(const(string) line)
    {
        if (!line.length || !historyFile.length)
            return;
        try
        {
            mkdirRecurse(dirName(historyFile));
            auto out_ = File(historyFile, "a");
            out_.write(escapeEntry(line) ~ "\n");
            out_.close();
        }
        catch (Exception)
        {
            // A history that cannot be written is a lost recall, not a
            // lost prompt: the line itself has already been accepted.
        }
    }
}

// ---------- tests ----------
version (unittest)
{
    @("the line moves over whole characters")
    unittest
    {
        EditBuffer buf;
        buf.reset("héllo"); // h é(2 bytes) l l o
        assert(buf.cursor == 6); // the cursor starts at the end
        buf.left();
        assert(buf.cursor == 5); // the o
        buf.left();
        assert(buf.cursor == 4); // the second l
        buf.left();
        assert(buf.cursor == 3); // the first l
        buf.left();
        assert(buf.cursor == 1); // over the whole é, never into it
        buf.right();
        assert(buf.cursor == 3);
        buf.home();
        assert(buf.cursor == 0);
        buf.right();
        assert(buf.cursor == 1);
        buf.del(); // the é sits under the cursor
        assert(buf.text == "hllo");
        buf.backspace(); // and the h before it
        assert(buf.text == "llo");
        buf.finish();
        assert(buf.cursor == buf.text.length);
    }

    @("editing keeps the text around the cursor")
    unittest
    {
        EditBuffer buf;
        buf.reset("one");
        buf.home();
        buf.insert("x");
        assert(buf.text == "xone" && buf.cursor == 1);
        buf.killToEnd(); // from the cursor forward
        assert(buf.text == "x" && buf.cursor == 1);

        buf.reset("start middle");
        foreach (_; 0 .. 6)
            buf.left(); // land on the m, one past the space
        buf.killToStart(); // what is behind the cursor goes, not what is ahead
        assert(buf.text == "middle" && buf.cursor == 0);
    }

    @("kill word drops the blanks first, then the word")
    unittest
    {
        EditBuffer buf;
        buf.reset("foo bar");
        buf.killWord();
        assert(buf.text == "foo ");
        buf.killWord();
        assert(buf.text == "");
        buf.killWord(); // nothing left, no crash
        assert(buf.text == "");
        buf.reset("  spaced");
        buf.killWord();
        assert(buf.text == "  ");
    }

    @("recall walks back and the draft comes home")
    unittest
    {
        History h;
        EditBuffer buf;
        buf.reset("typed now");
        h.add("first");
        h.add("second");
        h.add("second"); // a repeat of the newest line is not kept
        assert(h.entries.length == 2);

        assert(h.older(buf) && buf.text == "second"); // Up brings the newest
        assert(h.older(buf) && buf.text == "first");
        assert(!h.older(buf)); // the oldest is showing
        assert(h.newer(buf) && buf.text == "second");
        assert(h.newer(buf) && buf.text == "typed now"); // the draft is back
        assert(!h.newer(buf));
    }

    @("recall skips empty lines and keeps the newest cap")
    unittest
    {
        History h;
        h.add("");
        assert(h.entries.length == 0);
        foreach (i; 0 .. maxInputHistoryLines + 10)
            h.add(format("line %s", i));
        assert(h.entries.length == maxInputHistoryLines);
        assert(h.entries[0] == format("line %s", 10));
    }

    @("a control byte either binds or inserts")
    unittest
    {
        assert(decodeControl(0x0D).key == Key.enter);
        assert(decodeControl(0x0A).key == Key.newline);
        assert(decodeControl(0x7F).key == Key.backspace);
        assert(decodeControl(0x08).key == Key.backspace);
        assert(decodeControl(0x01).key == Key.home);
        assert(decodeControl(0x05).key == Key.end);
        assert(decodeControl(0x0B).key == Key.killToEnd);
        assert(decodeControl(0x15).key == Key.killToStart);
        assert(decodeControl(0x17).key == Key.killWord);
        assert(decodeControl(0x04).key == Key.eof);
        assert(decodeControl(0x03).key == Key.none); // Ctrl-C never gets here
        assert(decodeControl('a').key == Key.text);
        assert(decodeControl('a').text == "a");
    }

    @("escape sequences name the key, unknown ones insert nothing")
    unittest
    {
        assert(decodeEscape("\x1b[A").key == Key.up);
        assert(decodeEscape("\x1b[B").key == Key.down);
        assert(decodeEscape("\x1b[C").key == Key.right);
        assert(decodeEscape("\x1b[D").key == Key.left);
        assert(decodeEscape("\x1b[H").key == Key.home);
        assert(decodeEscape("\x1b[F").key == Key.end);
        assert(decodeEscape("\x1bOA").key == Key.up);
        assert(decodeEscape("\x1b[1~").key == Key.home);
        assert(decodeEscape("\x1b[7~").key == Key.home);
        assert(decodeEscape("\x1b[3~").key == Key.deleteChar);
        assert(decodeEscape("\x1b[4~").key == Key.end);
        assert(decodeEscape("\x1b[8~").key == Key.end);
        assert(decodeEscape("\x1b[27;2;13~").key == Key.newline);
        assert(decodeEscape("\x1b[13;2u").key == Key.newline);
        assert(decodeEscape("\x1b[1;5C").key == Key.none); // a modified key
        assert(decodeEscape("\x1b[Z").key == Key.none);
        assert(decodeEscape("\x1b").key == Key.none);
        assert(decodeEscape(null).key == Key.none);
    }

    @("a position counts code points, rows, and wraps")
    unittest
    {
        // 10 columns: "0123456789" fills row 0 and wraps to row 1
        auto p = locate(null, "0123456789", 10, 10);
        assert(p.row == 1 && p.col == 0);
        p = locate(null, "0123456789", 5, 10);
        assert(p.row == 0 && p.col == 5);
        // the prompt counts as columns before the text
        p = locate(">> ", "abc", 3, 10); // inside the prompt
        assert(p.row == 0 && p.col == 3);
        p = locate(">> ", "abc", 5, 10); // the 'b'
        assert(p.row == 0 && p.col == 5);
        // a newline starts a fresh row
        p = locate(null, "ab\ncd", 5, 10);
        assert(p.row == 1 && p.col == 2);
        // a continuation byte shares its code point's column
        p = locate(null, "é", 2, 10);
        assert(p.row == 0 && p.col == 1);
    }

    @("a row filled to its last column is one row up")
    unittest
    {
        assert(hardwareRow(Position(0, 0)) == 0);
        assert(hardwareRow(Position(0, 5)) == 0);
        assert(hardwareRow(Position(1, 0)) == 0); // held wrap
        assert(hardwareRow(Position(2, 3)) == 2);
    }

    @("history lines survive the file round trip")
    unittest
    {
        const line = `back\slash and a
newline`;
        const saved = escapeEntry(line);
        assert(!saved.canFind('\n'));
        assert(unescapeEntry(saved) == line);
        assert(unescapeEntry(escapeEntry("plain")) == "plain");
    }

    @("^R finds the newest match and steps back through the older ones")
    unittest
    {
        History h;
        h.add("read the file");
        h.add("read the config");
        h.add("run the tests");

        assert(findNewest(h, "", h.entries.length) == h.entries.length);
        assert(findNewest(h, "read", h.entries.length) == 1);
        assert(findNewest(h, "read", 1) == 0);
        assert(findNewest(h, "read", 0) == h.entries.length); // nothing older
        assert(findNewest(h, "nothing", h.entries.length) == h.entries.length);
    }

    @("the history file lives in the runtime directory")
    unittest
    {
        assert(inputHistoryPath("/repo") == buildPath("/repo",
                runtimeDirName, inputHistoryFileName));
    }

    @("a candidate takes the place of what was typed")
    unittest
    {
        EditBuffer buf;
        buf.reset("/he");
        buf.replace(0, buf.cursor, "/help");
        assert(buf.text == "/help" && buf.cursor == 5);

        buf.reset("load $al");
        buf.replace(6, buf.cursor, "alpha");
        assert(buf.text == "load $alpha" && buf.cursor == 11);

        // The cursor sat in the middle: the rest of the line survives.
        buf.reset("load $al now");
        buf.replace(6, 8, "alpha");
        assert(buf.text == "load $alpha now" && buf.cursor == 11);
    }
}
