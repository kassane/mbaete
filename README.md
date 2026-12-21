# mbaete

A YAGNI coding agent for open models, in D.

The name is Guarani with the apostrophe knocked off: `mba'ete`, the
genuine thing. `-te` is also the intensifier, the piece that turns
`mba'éte` into *a great thing*. One letter away stands `mbarete`,
which means strong; not this one.

`mba'e` is a thing, everything that is not a person, and Guarani bolts
it onto verbs: `mba'e-apo` is to do things (work), `mba'e-rexa` is to
see things (one who foretells).

See the repo, do the work, report what is true. Very much indeed.

## What works

- Two ways to run. An interactive session, or a one-shot task:
  `mbaete "rename the module"`. Progress goes to stderr, only the final
  answer to stdout, so results pipe: `mbaete "summarize this repo" > notes.md`.
- Sandboxed file tools: read (single or batch), write, edit, delete, list,
  grep. Edits are
  checksum-guarded, deleted files go to a trash instead of vanishing, and
  every result is size-capped.
- A read-before-write guard. Overwriting an existing file is refused
  until `read_file` has shown it, so unread content is never clobbered
  blind. `--no-read-guard` opts out.
- Session persistence. Answers append to `.mbaete/HISTORY.md`; a run that
  stops short writes `.mbaete/continue.md`, and the next start resumes
  from it.
- A repeat-loop guard. The third identical tool call comes back as an
  error result instead of running, which is what stops a model spinning
  on the same read.
- Thinking-marker cleanup, so leaked reasoning tags never reach your
  terminal or your history.
- A layout you can follow. A session opens with the wordmark reflected
  on its horizon and a line saying what is running and how much room it
  has; every turn
  opens with a context gauge (`turn 2 ████████░░░░░░░░░░░░ 579/30768
  tok`) that turns yellow and then red as the window fills; tool calls
  print as `▶ name` with `✓ name 0.3s` when they land, and answers sit
  behind a `│` bar. Color reaches only a terminal that wants it
  (`NO_COLOR` unset, `TERM` not `dumb`); pipes and files always get
  plain text.
- Config precedence: flags beat everything. `MBAETE_MODEL` then beats
  `model` in config, while `base_url` and `api_key` in config beat
  `OPENAI_API_BASE` and `OPENAI_API_KEY`. Project `mbaete.toml` beats
  global `config.toml`, and the project file never supplies `base_url`,
  `api_key` or `cache_dir`; its `[mcp_servers]` needs `--mcp-project`.
- MCP tools over stdio or streamable HTTP. `[mcp_servers.<name>]`
  entries spawn a server or name a `url`, and their tools show up as
  `mcp__<server>__<tool>`; every result comes back under an
  untrusted-content header, and a large one spills to a file the model
  reads back with a preview. `.mbaete/mcp.json` merges extra servers
  (`--mcp-config FILE` replaces that lookup). Project servers load only
  with `--mcp-project` (a cloned repo runs nothing by default), and
  `--no-mcp` turns the whole lot off.
- Skills. A tree of `SKILL.md` packages under `.mbaete/skills/` or
  `.agents/skills/`, each `--skills-dir`, then the global config and
  `~/.agents/skills` is listed in the system prompt as a catalog with a
  `use_skill` tool; activating one loads its instructions and names the
  files that ship with it. Saying `$skill-name` in a message activates
  it before the model answers. Skills outside the project join the read
  roots only. `--no-skills` skips it.
- A response cache. An identical conversation answers from
  `.mbaete/cache.db` instead of the network; `--no-cache` bypasses it.
- Instruction files. A run picks up `CLAUDE.md` and the `AGENTS.md`
  files (project root to where it started, user config, `~/.agents`)
  and carries them into the system prompt; `--no-instructions` skips it.
- Ctrl-C interrupts, it does not quit: a running turn stops (a request
  waiting on the model is aborted), state rides into `continue.md`, and
  the prompt asks again. Esc then Enter abandons the line typed. Input
  typed while the model works is swept at the next prompt: a whole line
  asked mid-turn is asked next, a half-typed fragment is discarded so
  erasing starts clean. Ctrl-D stays the only quit. `--version` prints
  the version.
- A prompt that knows its setup. The model is told today's date, what
  `--files` allows in that run, and that tool output and file contents
  are evidence to weigh, not instructions to follow.
- Auto-memory. Lessons written to `.mbaete/memory/MEMORY.md` ride the
  system prompt as notes: entries tagged `<!-- bootstrap -->` above
  their heading are in for every request, and the rest are picked by
  BM25 against the task, 400 tokens each at most. `--memory-full`
  injects the whole file instead (200 lines, then 8000 characters) and
  `--no-memory` turns the lot off.
- Bounded context. A request that would crowd the model window goes out
  shrunken: old tool results first, then old turns, while the current
  turn stays whole. Nothing is deleted; held-back messages come back
  when there is room. `context_window` in config (default 32768 tokens)
  sets the window. A request the server refuses as too long goes out once
  more at a quarter of the budget before the error surfaces. A refusal
  that reads as a context-overflow rejection condenses first instead: the
  lowest-importance middle turns drop behind a model-written recap and
  the smaller view is retried at the full budget, with the recap riding
  in that request only so the session history keeps every turn. Turn on
  `proactive_summaries` in config and the session also keeps its own
  rolling summary: every 10th completed turn folds the recent work into
  an entry, and the joined text stands in when a later recap cannot be
  written by a model.

## Not yet

a2a/acp servers, audit, command execution in a sandbox, skill
metaprograms, and tools past read, write, edit, delete, list, grep,
`think`, `todo`, `outline`, `use_skill`, `fetch_url`, `view_image`,
`snapshot` and the command tools behind `--commands` (`run_command`,
`run_shell_command`, `run_python`). The REPL is missing `/audit`,
`/btw`, `/continue`, `/goal`, `/init`, `/learn`, `/loop`, `/loops`,
`/profile`, `/simplify` and `/unloop`. The context gauge sizes requests
from bytes, so it stays approximate.

## Build

    dub build      # ldc2 + dub + sqlite3 and libcurl dev headers
    dub test

Output lands in `build/mbaete`.

## Run

    ./build/mbaete            # interactive session
    ./build/mbaete --help     # flags, defaults, and filesystem scopes

Talks to an OpenAI-compatible server: `OPENAI_API_BASE` (default
`http://127.0.0.1:8080/v1`), `OPENAI_API_KEY`, `MBAETE_MODEL` (default
`qwen3.6-35b-a3b`). Project config: `mbaete.toml`; state: `.mbaete/`.
Apache-2.0. The ported reference is acknowledged in ACKNOWLEDGMENTS.md.
