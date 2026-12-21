# Requirements

## Run the shared application

- Windows 10 or Windows 11, with Windows PowerShell 5.1 or newer.
- The extracted Goblin Eye folder, including its bundled `python` directory.
- A writable folder on a non-system drive (such as `D:\Goblin-Eye`), for the
  database and `data/runtime` storage (`Set-Goblin-Eye-Storage.ps1` rejects `C:`
  and the Windows system drive unless `GOBLIN_EYE_STORAGE_ROOT` targets another
  non-system drive).
- A browser for the dashboard (default http://127.0.0.1:8765/).

**Python is bundled.** The ZIP ships a pinned, hash-verified Python 3.13 runtime
and the launcher uses it automatically, so nothing has to be installed. See
[INSTALL-PYTHON.md](INSTALL-PYTHON.md).

Python runtime dependencies: **none outside the standard library**.
`requirements.txt` intentionally has comments only. It is a valid pip
requirements file; `python -m pip install -r requirements.txt` installs nothing.
The dashboard and MCP launchers do not need pip or download Python packages.
Node.js, npm, a database server, and administrator privileges are not needed.

## Optional: connect an AI client

- Your separately installed AI client, with any account setup it requires.
- Support for launching a **local stdio MCP server**.
- The `Start-Agent.cmd` command (`companion-mcp`) or `Run-Goblin-Eye.ps1 -ReadOnlyMcp`
  (`mcp`) configured in that client's MCP settings, as described in
  `docs/AGENT_SETUP.md`. Use its absolute path on each friend's PC.
- Run `Start-Goblin-Eye.cmd` once before connecting, and keep the dashboard running
  when you want saved addon observations imported automatically.

Goblin Eye does not supply a model, model API credentials, agent subscription,
or provider account. The optional WoWAI chat interface uses your own client. The chosen agent handles conversations, credentials and
any billing. Goblin Eye supplies evidence and optional companion notes through
MCP. No model-provider key is required in Goblin Eye's config.json.

An AI subscription is not required to run the dashboard. Direct optional AI
access requires a client that supports local MCP; otherwise you can copy
sourced dashboard results into your chosen chat service. WoWAI is not required.

Each friend gets their own local database and settings. Do not copy somebody
else's data/ directory or config.json as part of setup. Each database records one
local market profile; faction, ruleset, region and realm stay unknown until the
player sets them or a supported source reports them. Set them in `config.json`
when you know them. Available public AHledger Forever markets remain separate
reference sources.

Use a separate extracted copy for each realm/faction you play. Saved scans from
other profiles are skipped. A new AHledger scan can identify an unset profile;
if Auctionator contains several markets, select `local_realm` and `local_faction`
in config.json. Region and ruleset are never guessed from a realm name.

## Optional: in-game WoWAI chat and Windows speech

WoWAI (`wow-ai/` in the source folder) requires Windows, **Node.js >=22.2**, and
an installed/authenticated supported agent CLI. No npm packages are needed to run
the bridge. See [in-game setup](docs/IN_GAME_CHAT.md). Setup generates local
read-only MCP connections for Codex, Claude and Kilo; other adapters need their
own client-specific MCP configuration.

Desktop speech uses Windows System.Speech and installed Windows voices, off by
default. No model, GPU runtime, Warcraft recordings or cloned voice assets are
bundled. The dashboard and standard MCP clients do not require WoWAI or Node.

## Optional data and networking

WoW Forever and compatible, user-installed addons are needed for personal game
observations. None is required to open the empty dashboard. Supported sources
include Alts Forever, Auctionator, AHledger, ProfessionDB, Forever Guide,
QuestieDB, and Mapzeroth. Follow the complete addon list and download links in
[START-HERE.md](START-HERE.md). These data addons are not bundled or automatically installed.
Only Goblin Eye's optional Alts Forever observation export (`integrations/alts-forever`)
is shipped in the standalone ZIP; no chat addons, themes, speech assets, or personal
configs are bundled. The optional WoWAI chat addon is installed from the source
folder by its separate setup.
Goblin Eye reads saved files after /reload or logout.

Internet access is needed for AHledger public syncing, official Blizzard page
caching, and any networked AI client you choose. Local saved-file research and
the dashboard can run offline.
The dashboard binds to loopback by default; friends run their own copies.

## Development only

- Python 3.10 or newer for running the tests. The launcher prefers the bundled
  `python/` runtime and falls back to an accessible system Python when that
  directory is absent, so a source checkout works either way.
- Node.js/npm to install the pinned TypeScript compiler and rebuild web assets:
  `npm ci` then `npm run build`.
- For an optional editable Python install: `python -m pip install -e .`.
  Its build backend requires setuptools >=68, as declared in pyproject.toml.
- Full source-checkout tests: `python -m unittest discover -s tests -v`.
- Runtime integrity: `python scripts/fetch_python.py --check` verifies the
  vendored interpreter against its pinned archive hash without network access.
  `python scripts/fetch_python.py` re-downloads the pinned upstream build.
  The share ZIP does not include test fixtures or developer tooling directories.

These development steps are not part of your friends' normal setup.
