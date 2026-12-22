/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.tracker;

/++
File access tracker behind the read-before-write guard: an existing file
may be replaced only after the model has read it or written it itself,
so a blind overwrite of unread content is refused. Creating a file that
is not there yet is always allowed. Keys are the resolved paths every
tool already works with, so two spellings of one file compare equal.
+/
enum writeBeforeReadError = "error: cannot write to an existing file that hasn't been "
    ~ "read first. Use read_file to inspect the current contents before modifying.";

/// Read-before-write guard state: which files the model has read or written.
class FileAccessTracker
{
    private bool[string] readFiles;
    private bool[string] writtenFiles;

    /// Remember that the model has seen this file's contents.
    void recordRead(const(string) path)
    {
        readFiles[path] = true;
    }

    /// Remember that the model created or replaced this file itself.
    void recordWrite(const(string) path)
    {
        writtenFiles[path] = true;
    }

    /// Merge another tracker's history into this one: a batch read
    /// stages its per-file records and folds them in only when that
    /// file's section actually reaches the model.
    void absorb(const FileAccessTracker other)
    {
        if (other is null)
            return;
        foreach (path, seen; other.readFiles)
            if (seen)
                readFiles[path] = true;
        foreach (path, seen; other.writtenFiles)
            if (seen)
                writtenFiles[path] = true;
    }

    /++
    A copy for a turn that runs apart from this one: it sees the same
    reads and writes, so the guard behaves as it would here, and what the
    copy records stays its own.
    +/
    FileAccessTracker clone()
    {
        auto copy = new FileAccessTracker;
        foreach (path, seen; readFiles)
            copy.readFiles[path] = seen;
        foreach (path, seen; writtenFiles)
            copy.writtenFiles[path] = seen;
        return copy;
    }

    /// Forget every file this session has seen, as a conversation reset
    /// does: the guard starts over with the messages it kept.
    void reset()
    {
        readFiles = null;
        writtenFiles = null;
    }

    /// Refusal string when `path` may not be written, null when it may.
    string checkWriteAllowed(const(string) path, bool exists) const
    {
        if (!exists)
            return null;
        if (path in readFiles || path in writtenFiles)
            return null;
        return writeBeforeReadError;
    }
}

version(unittest):
@("the guard refuses an unread existing file and allows the rest")
unittest
{
    auto tracker = new FileAccessTracker;
    assert(tracker.checkWriteAllowed("/w/a.txt", true) == writeBeforeReadError);
    // A new file needs no read first.
    assert(tracker.checkWriteAllowed("/w/new.txt", false) is null);
    tracker.recordRead("/w/a.txt");
    assert(tracker.checkWriteAllowed("/w/a.txt", true) is null);
    // What the model wrote itself stays writable without a read.
    tracker.recordWrite("/w/b.txt");
    assert(tracker.checkWriteAllowed("/w/b.txt", true) is null);
    assert(tracker.checkWriteAllowed("/w/c.txt", true) == writeBeforeReadError);
    // A staged batch folds in through absorb, and only then.
    auto staged = new FileAccessTracker;
    staged.recordRead("/w/staged.txt");
    assert(tracker.checkWriteAllowed("/w/staged.txt", true) == writeBeforeReadError);
    tracker.absorb(staged);
    assert(tracker.checkWriteAllowed("/w/staged.txt", true) is null);
}

@("a clone starts from the same reads and writes and keeps its own")
unittest
{
    auto tracker = new FileAccessTracker;
    tracker.recordRead("/w/a.txt");
    tracker.recordWrite("/w/b.txt");
    auto copy = tracker.clone();
    // The copy may write what this one has seen...
    assert(copy.checkWriteAllowed("/w/a.txt", true) is null);
    assert(copy.checkWriteAllowed("/w/b.txt", true) is null);
    // ...and what it records never reaches back.
    copy.recordRead("/w/c.txt");
    assert(tracker.checkWriteAllowed("/w/c.txt", true) == writeBeforeReadError);
    assert(copy.checkWriteAllowed("/w/c.txt", true) is null);
}
