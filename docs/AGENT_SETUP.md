# Connect your agent client

Goblin Eye has no embedded AI model. Its local stdio MCP interface gives an
MCP-compatible client access to research and optional goals/notes. Start the
dashboard once to initialize the database before connecting an agent.

Configure your client's local stdio server with these fields, substituting the
absolute path where you extracted the ZIP on a non-system drive (such as
`D:\Goblin-Eye`):

```json
{
  "command": "cmd.exe",
  "args": ["/d", "/c", "D:\\Goblin-Eye\\Start-Agent.cmd"]
}
```

The path may contain spaces; keep it as a single args entry. The launcher sets
the working directory and Python import path itself (via `Run-Goblin-Eye.ps1`),
and `Set-Goblin-Eye-Storage.ps1` keeps writable runtime storage under
`data\runtime` on a non-system drive (rejecting `C:` unless
`GOBLIN_EYE_STORAGE_ROOT` points to another non-system drive). Paste these fields
into the local MCP-server configuration format your client expects.
Project-specific configuration from the developer's computer is deliberately not
included.

`Run-Goblin-Eye.ps1` accepts only these switches: `-Mcp`, `-ReadOnlyMcp`,
`-InitializeOnly`, and `-NoBrowser`.

Start-Agent.cmd launches `Run-Goblin-Eye.ps1 -Mcp` (`companion-mcp`): research
tools plus bounded writes to your companion goals and notes. It cannot perform
WoW actions or alter auction and character evidence. For strictly read-only MCP
(`goblin_eye mcp`), use:

```json
{
  "command": "powershell.exe",
  "args": [
    "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
    "D:\\Goblin-Eye\\Run-Goblin-Eye.ps1", "-ReadOnlyMcp"
  ]
}
```

## Per-project agent config (reusing `Run-Goblin-Eye.ps1 -ReadOnlyMcp`)

For a read-only research workspace such as `Goblin-Eye-Chat`, configure a
per-project MCP file inside that folder that reuses the portable
`Run-Goblin-Eye.ps1 -ReadOnlyMcp` launcher.

**Do not assume automatic discovery.** Agent clients vary in which project
config file they load and often require you to start the CLI once in that folder
to approve project/MCP trust. Example `D:\Goblin-Eye\Goblin-Eye-Chat\.mcp.json`
for clients that read `.mcp.json` (such as Claude Code):

```json
{
  "mcpServers": {
    "goblin_eye": {
      "command": "powershell.exe",
      "args": [
        "-NoLogo",
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        "D:\\Goblin-Eye\\Run-Goblin-Eye.ps1",
        "-ReadOnlyMcp"
      ]
    }
  }
}
```

For clients that use a different per-project format (such as `.codex/config.toml`
or another client-specific project config), put the same `powershell.exe`
command and `Run-Goblin-Eye.ps1 -ReadOnlyMcp` arguments into that client's
format.

## Verify `tools/list` and `get_source_health`

Before relying on any MCP setup, verify that the server exposes the expected
tools and reads your local database:

1. In your agent client (or directly over stdio), inspect `tools/list` and
   confirm read-only research tools are present. When using `-ReadOnlyMcp`,
   verify that `add_companion_entry` and `set_companion_status` are **not**
   listed.
2. Call `get_source_health` and confirm it succeeds and reports your local
   sources and market context rather than an uninitialized or wrong database.

To verify `Run-Goblin-Eye.ps1 -ReadOnlyMcp` directly from PowerShell in your
Goblin Eye folder:

```powershell
@(
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"check","version":"1"}}}'
  '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_source_health","arguments":{}}}'
) | powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\Run-Goblin-Eye.ps1 -ReadOnlyMcp
```

Do not run `Start-Agent.cmd` or `Run-Goblin-Eye.ps1 -ReadOnlyMcp` expecting a chat
window: they wait for the client to send MCP protocol messages. Reconnect the
client after replacing application source files. The dashboard
(`Start-Goblin-Eye.cmd`) can stay running alongside MCP to import saves; MCP
processes read the database and do not run background import workers.

Suggested first request:

> Read my Goblin Eye companion context and source health. Use sourced evidence
> to investigate my question, distinguish observations from inference, identify
> missing data, and show capture timestamps and provenance. Save notes only
> when I ask or when they are clearly part of an agreed goal.

For character advice, query `list_characters` then the selected
`get_character_snapshot`. For prices, start with `get_economic_summary` and
its auction_context, then use explicit source and market keys. Local faction,
ruleset, region and realm are unknown until explicitly configured or reported by
a supported source; do not infer them, and do not treat the software default as
confirmation of a player's server. Public regional prices are separate from
local addon observations.

Fallback from PowerShell in this folder:

```powershell
.\python\python.exe -m goblin_eye characters
.\python\python.exe -m goblin_eye sources
.\python\python.exe -m goblin_eye companion
```

Local HTTP: `http://127.0.0.1:8765/api/characters`, `/api/sources`,
`/api/companion/context`, and `/api/health` (adjust port if configured).
