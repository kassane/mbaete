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

Tests: `dub test` runs 7 modules. `dub build` needs LDC, dub and sqlite3
dev headers.
