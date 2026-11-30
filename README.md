# mbaete

A YAGNI coding agent for open models, in D.

The name is Tupi: `mba'e` is the thing that is not people, and `ete` is
true. The language folds that noun into verbs, so `mba'eapo` means to
work, literally *something-do*, and `mba'erexa` means prescient,
literally *something-see*. That is the job here: see the repo, do the
work, report what is true. Nothing else is on the menu until the loop
needs it.

## What works

- Two ways to run. An interactive session, or a one-shot task:
  `mbaete "rename the module"`. Progress goes to stderr, only the final
  answer to stdout, so results pipe: `mbaete "summarize this repo" > notes.md`.
- Sandboxed file tools: read, write, edit, delete, list, grep. Edits are
  checksum-guarded, deleted files go to a trash instead of vanishing, and
  every result is size-capped.
- Session persistence. Answers append to `.mbaete/HISTORY.md`; a run that
  stops short writes `.mbaete/continue.md`, and the next start resumes
  from it.
- A repeat-loop guard. The third identical tool call comes back as an
  error result instead of running, which is what stops a model spinning
  on the same read.
- Thinking-marker cleanup, so leaked reasoning tags never reach your
  terminal or your history.
- Config precedence: flags beat env, env beats project `mbaete.toml`,
  which beats global `config.toml`, which beats defaults.
- A response cache. An identical conversation answers from
  `.mbaete/cache.db` instead of the network; `--no-cache` bypasses it.

## Not yet

MCP client, a2a/acp servers, audit, secret encryption, command execution
in a sandbox.

## Build

    dub build      # ldc2 + dub + sqlite3 dev headers
    dub test

Output lands in `build/mbaete`.

## Run

    ./build/mbaete            # interactive session
    ./build/mbaete --help     # flags, defaults, and filesystem scopes

Talks to an OpenAI-compatible server: `OPENAI_API_BASE` (default
`http://127.0.0.1:8080/v1`), `OPENAI_API_KEY`, `MBETE_MODEL` (default
`qwen3.6-35b-a3b`). Project config: `mbaete.toml`; state: `.mbaete/`.
Apache-2.0.
