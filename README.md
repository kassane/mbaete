# mbaete
YAGNI open-source CLI coding agent that works with open models

D port of a vendored Python agent. Working so far: interactive REPL with an
agent loop (tool calls dispatched to sandboxed file tools), config, SQLite
response cache, edit engine, CLI flags. Not yet: session persistence, task
mode, MCP/servers.

## Build

    dub build      # ldc2 + dub + sqlite3 dev headers
    dub test

Output lands in `build/mbaete`.

## Run

    ./build/mbaete            # interactive session
    ./build/mbaete --help     # flags: --files, --max-output-kb, --add-dir, ...

Talks to an OpenAI-compatible server: `OPENAI_API_BASE` (default
`http://127.0.0.1:8080/v1`), `OPENAI_API_KEY`, `MBETE_MODEL` (default
`qwen3.6-35b-a3b`). Project config: `mbaete.toml`; state: `.mbaete/`.
