# Changelog

## 0.0.1 (unreleased)

Working:

- Interactive agent loop (`source/app.d`): assistant tool calls are
  dispatched and their results go back as tool messages until the model
  answers plainly or the `--max-turns` cap (default 200) hits.
- Provider client (`source/provider.d`): OpenAI-compatible chat
  completions over `std.net.curl`, tool-call parsing included; defaults
  to a local gateway (`OPENAI_API_BASE`, `OPENAI_API_KEY`, `MBETE_MODEL`).
- Six file tools (`source/edit.d`, `source/tools.d`): `read_file`,
  `write_file`, `edit_file`, `delete_file`, `list_files`, `grep` behind a
  path sandbox (workspace by default, extra `--add-dir` roots,
  `--files none` for `.mbaete/` only), with checksum guards on
  read/write/edit and a trash with 7-day/50MB retention.
- Output caps as flags: `--max-output-kb` (default 50) and
  `--max-output-lines` (default 2000), applied per tool result; line
  clips and grep match limits are fixed.
- Config (`source/config.d`): env > project `mbaete.toml` > global
  `config.toml` > defaults, parsed with `toml` 2.0.1.
- CLI (`source/cli.d`): `--help`, `--model`, `--base-url`, `--api-key`,
  `--max-turns`, `--max-output-kb`, `--max-output-lines`,
  `--files {none,some,all}`, `--add-dir`, `--add-dir-ro`.

Built and tested, not yet wired:

- SQLite response cache (`source/cache.d`) at `.mbaete/cache.db`; the
  loop does not consult it yet.
- Token counting (`source/tokens.d`): byte-count fallback encoder; no
  caller yet, so context assembly has no budget.

Tests: `dub test` runs 10 modules. `dub build` needs LDC, dub and sqlite3
dev headers.

## 0.0.1 (unreleased, session)

- Session persistence (`source/session.d`): every answer appends a
  timestamped entry to `.mbaete/HISTORY.md`, oldest entries trimmed
  past 500KB. On exit (or a `--max-turns` stop with no answer) the loop
  writes `.mbaete/continue.md` with the last task, the original task,
  and the recent tool activity; the next start loads it into the system
  prompt and deletes it, capped at 4,000 characters, with a warning when
  the file is over 24h old.
- Skipped for now: fcntl locks (single-threaded REPL), the LLM rewrite
  of continue.md, and its checklist/snapshot/goal sections until those
  tools land.

## 0.0.1 (unreleased, task mode)

- One-shot task mode: a positional argument or piped stdin runs a single
  task and exits (positional wins, `--repl` forces the interactive
  session, a piped empty stream exits before touching any state).
  Following the convention of other coding CLIs, progress goes to stderr
  and only the final answer reaches stdout, so the result pipes into
  other commands: `mbaete "summarize this repo" > notes.md`. Exit code 1
  when no answer came back (turn cap or request error).
- Fixed `--repl` being wired to the help flag: it printed the usage text
  instead of selecting the interactive mode.

## 0.0.1 (unreleased, loop guard and sanitizer)

- Repeat-loop guard (`source/loopguard.d`): the third identical call in
  one user request comes back as an error tool result instead of running,
  so a model stuck re-reading the same file spends one turn, not twenty.
  Window of 6 entries; identical means same tool name plus canonical
  argument JSON, so key order and whitespace do not slip past. Write and
  edit calls evict the read-only entries sharing their arguments.
- Thinking-marker sanitizer (`source/sanitize.d`): a light pass is always
  on and strips a leaked reasoning head or chat channel marker at the
  very start of content; `--sanitize-thinking` (or `sanitize_thinking` in
  config) also drops whole think blocks, standalone tag lines, and
  tokenizer special tokens anywhere in the answer.
- `--temperature N` and `temperature` in config override the provider
  default of 0.7; the flag wins over config. Low values suit tool-call
  JSON.
- Bad numeric flags now report a usage error instead of crashing with a
  stack trace.
