# Changelog

## Unreleased

- Local AHledger scans are compared with their neighbours. A scan with under half
  their median row count is `suspected_partial` (a cut-off scan, even when the
  addon claims it is full). Market depth, scan summaries and listed-ask valuations
  default to the newest scan that is not, and say which scan they used
  (`scan_selection`, `ask_pricing`); reference prices and scan comparisons exclude
  or flag partial scans.
- A listed ask needs three priced listings. Thinner items use the median cheapest
  ask of older full-size scans, or fall back to vendor price as `thin_supply`.
- `forever_per_kill` valuations, `search_mob_valuations` and
  `search_killable_mob_values` accept `ask_market` and `ask_source`, ranking drops
  by listed asks (`top_drops` with `price_basis`). Gear stays vendor-priced.
- Source health lists saved auction files newer than their last completed import
  (`pending_auction_imports`). AHledger imports record their file time, and the
  import's completion time is now real.
- Forever zones (Riverglades, Mount Hyjal, Zephras Isle) are named from QuestieDB's
  area comments: zone searches accept them, and mob locations carry zone and
  subzone names.
- Item research, recipe evidence, mob valuation coverage and killable-mob searches
  no longer re-rank every item name or read superseded datasets; typical calls drop
  from 10–35 s to under 3 s with identical results. Repeat stat and effect searches
  are cached per process. A stat key recorded nowhere is labelled `not_recorded`
  with close matches instead of returning a silent empty page.
- Remove superseded static research versions (`prune_superseded_research`, and the
  `prune-research` command with `--apply` and `--vacuum`).
- Quest log export: level 0 is unknown, and an empty objective table counts only when
  the game's legacy quest log confirms zero objectives. Older saves with empty
  objectives are reported as not recorded instead of empty.
- Realm falls back to Alts Forever's realm key, labelled. A newer Alts zone that
  disagrees with the exported location is flagged as superseding it.
- Learning plans report 0 for materials absent from recorded bags or bank.
- The character preflight lists mismatched slots beside blocking slots.
- Oversized market depth, scan summary and travel pages are trimmed to the agent
  budget with `next_offset`; cached document lists page with `offset`; MCP lookups
  of unknown IDs return a `not_found` status.
- Empty Forever-table mob rankings name the bases that have data.
- WoWAI bridge retries Windows file-lock rename errors and rotates `bridge.log`;
  lifecycle tests remove their temporary bridge copies.
- Diagnostics follow a database selected outside the project data folder, and the
  disabled `recover-history` command says so in its help.

- Stop building CurseForge release artifacts. The standalone Windows ZIP ships
  only `integrations/alts-forever` alongside the dashboard, MCP servers, and the
  `Goblin-Eye-Chat/AGENTS.md` read-only workspace guide. WoWAI, Theme Studio and
  their setup stay in the source folder.
- Restore the observation export for the reviewed Alts Forever 1.17.0 package.
- Pace public AHledger item lookups and honor the provider's retry delay when rate limited.
- Support the Alts Forever 1.16.1 numeric exporter and Auctionator 358 saves
  that split a market's price history across multiple CBOR tables.
- Search item stats and effect text across installed catalogs and saved item variants,
  with source-specific values and paginated results.
- Keep the dashboard responsive during imports and share concurrent refreshes.
- Support Alts Forever 1.16.0 and compatible version-only updates, including
  fractional equipped item levels. Wrap waypoint instructions in the WoWAI arrow panel.
- Include only the chat workspace instructions in the public distribution.

- Compute auction price counts and newest dates in one pass for source health
  and the economic summary.

- Use the latest saved AHledger listing scan for local mob-valuation asks,
  with the source snapshot ID and capture time.
- Rank comparable mob coin and vendor subtotals across the indexed world with
  level, zone, rank, creature type and minimum value filters.

- Accept reviewed AHledger 0.15.1 scan headers and preserve the server number,
  realm provenance, and ruleset when present. Scans without a named realm
  still require identity before import. Restore the existing Alts observation
  extension for reviewed versions 1.13.0 and 1.13.1.

- Import Drop Tables' published loot samples and EverlookDB's versioned item
  and NPC catalogs. Expose per-mob coin and item valuations with source
  denominators, vendor prices, dated ask scenarios, and coverage counts.

- Isolate writable agent profiles, AppData, temporary files and tool/model
  caches under the installation's non-system-drive runtime folder. Reject C:
  and linked storage paths, preserve supported sign-ins through a one-time
  import, and retain chat handoffs when provider session stores change.

- Supply a per-chat checkpoint and recent conversation on every agent turn,
  retaining context through reloads, restarts, Stop and provider/model changes.
  Hide and validate task checkpoints, preserve legacy transcript recovery, and
  retry a missing provider session once only before any work has started.

- Review Alts Forever 1.9.1 for the existing observation extension and include
  detected versions in setup errors. Match Auctionator 351's faction-suffixed
  regional buckets to selected profiles without inventing realm or region.

- Disable unattended Windows model-discovery CLI launches by default. Saved
  addon catalogs and configured models remain available; automatic refresh is
  an explicit `backgroundModelDiscovery` opt-in.

- Skip and report local AHledger scans with missing realm/faction identity
  without blocking valid scans in the file; back off unchanged import failures
  and suppress repeated tracebacks while preserving the Source health error.

- Isolate the Windows discovery/speech worker and agent helpers on private
  desktops, preserve controls through JSON pipes, and reap descendants on exit.
- Replace full-history freshness scans with indexed capture probes and legacy
  fallbacks; filter active datasets before world/acquisition discovery and avoid
  listing-history unions for named item searches. Preserve archived evidence.
- Restore the observation extension after reviewed Alts Forever 1.8.0 updates,
  preserving its fourth container-scanner argument for saved variant links.

- Capture active quests, objective progress, turn-in readiness and a separate
  login/save location through Alts; expose paged research and dashboard views.
- Support inspected Alts 1.7.0 while preserving its gear-change return flag;
  retain ProfessionDB vendor metadata and incomplete QuestieDB records without
  blocking otherwise valid catalogs or inventing missing names/locations.
- Bound and page source-health responses so public-market metadata cannot
  overflow the agent response budget.

- Bound Windows agent cleanup and recover from failed taskkill helpers when Stop is requested.

- Fix Windows speech pipe encoding for Unicode punctuation and accented names.
- Select explicitly configured regional Auctionator profiles without inventing a
  realm, explain Questie caches excluded by snapshot import time, and report
  freshness independently for local prices, scans, public markets and characters.
- Preserve configured public-price import labels separately from unknown source
  observation phases through an additive migration; retain original capture dates.

- Discover the Forever live client before beta, respect explicit source paths, and
  keep chat MCP connections on the configured database. Review Alts Forever 1.0.1
  for the existing observation export.
- Queue background database writes without blocking committed-evidence reads;
  import QuestieDB quest requirements and sourced area-to-map mappings.
- Accept reviewed Forever Guide catalog corrections and updated dungeon
  provenance while preserving mixed builds and Classic baselines.
- Add the 28-prompt in-game research library, complete cached model catalogs,
  automatic model discovery/retries, and clear Antigravity approval failures.

- Observe exact equipped and encountered item variants through Alts Forever, with bounded capture and backups; keep WoWAI as conversation only.
- Import ProfessionDB applied enchant stats, Questie completion caches and all supported Forever Guide tooltip stat keys.
- Add report preflight, paged equipment/inventory/datasets/evidence, and sourced dungeon membership filters.
- Keep oversized MCP responses usable and explicitly distinguish missing observations from absent game content.

- Accept AHledger public price tables with either eight legacy fields or nine current fields. Preserve the additional daily sales estimate in market history with explicit provider attribution; unknown estimates remain unknown.

- Restore Goblin Eye grimoire theme and optional private speech runtime (no voice assets distributed).
- Populate existing character/item tools from installed Forever Guide item catalogs, keeping stat variants, conflicts, source builds and Classic fallbacks visible.
- Preserve explicit equipment slots and separate unavailable character totals from base item stats. No WoWAI equipment requests or gameplay access.

- Support ProfessionDB 1.9 borrowed required-skill annotations and additional
  metadata catalogs without executing Lua. Retain borrowed origins in recipe
  evidence; cache availability/location catalogs without asserting their contents
  as verified Forever facts.
- Prevent old saved prompts and interrupted accepted requests from executing
  automatically when the WoWAI bridge restarts. Preserve history with a stopped
  notice; continuing requires a new player message.
- Add Stop below Send and `/wow-ai stop` (`cancel` is an alias). Cancel running
  agent subprocess trees or queued work in the selected chat, preserve drafts,
  reject late replies and retain cancellation across UI reloads.

## 0.2.0 â€” 2026-10-04

- Include the optional MIT-licensed WoWAI companion with full replies, expandable
  tool/evidence cards, copyable source links and improved rendering/publishing.
- Add Kilo headless sessions, per-chat settings and supported dynamic model
  catalogs, plus a single-bridge lock to prevent competing state writers.
- Add local Windows Desktop speech for summaries/full replies with Play/Stop,
  voice settings, formatting cleanup and stable older-reply lookup.
- Exclude Warcraft recordings, character-cloning presets and neural voice assets.
- Provide guided client/account/agent setup and local read-only MCP connections
  for Codex, Claude and Kilo. No realm, faction or model is hardcoded.
- Package the companion source/launchers with bundled Python and the dashboard;
  Node and an agent CLI are needed only for optional in-game chat.
- Verify clean mock-client installation, relocation, privacy and fresh ZIP setup.
  Existing core databases/scans are preserved; no reset is needed.

## 0.1.1 — 2026-10-04

- Support Auctionator 340 normalized realm and regional ruleset keys, alongside
  legacy realm/faction keys. Explicitly selected regional storage takes priority
  over old realm data; unknown identity is never inferred from a realm label.
- Read both serialized CBOR and literal Lua price tables without executing Lua.
- Expose saved-file import errors in MCP/API source health and the dashboard,
  including failures that happen before a source has ever imported successfully.
- Back off unchanged Auctionator failures for at least 60 seconds, while changed
  files or market settings retry immediately; successful imports clear the error.
- Preserve existing databases and scans; no schema migration or reset is needed.

## 0.1.0 — 2026-10-03

Initial public source preparation for the Windows edition.

- Local auction, character, inventory, recipe and world research dashboard.
- One configurable local market profile per database; faction, ruleset, region
  and realm default to unknown and are never inferred from a realm name.
- Imports skip unrelated saved realms/factions rather than aborting the selected
  market. An unset AHledger profile uses its newest eligible saved scan.
- Non-destructive upgrades preserve earlier pooled scans under an unverified
  legacy market while allowing fresh scans into the selected market.
- Read-only MCP plus optional bounded companion goals and notes.
- A vendored, hash-pinned Python runtime, so neither the release ZIP nor a GitHub
  source download requires the player to install Python.
- Updated the bundled interpreter to official CPython 3.13.16 and verified the
  archive against its published SHA-256; runtime paths follow the pinned ABI.
- Automatic imports for supported saved files, ProfessionDB, Forever Guide,
  QuestieDB and Mapzeroth; scheduled public AHledger and Blizzard reference refreshes.
- Fixed Forever Guide's name-only dungeon quest handling and isolated catalog errors.
- Source health shows world/travel counts and known unconnected data addons.
- CurseForge-first setup instructions and a launcher that selects its own source.
- Portable, deterministic Windows ZIP builder and clean-install verifier.
- Public defaults no longer claim the recipient has confirmed the original player's market.

Current limitations: Windows end-user support; local market identity stays
unknown until configured or source-reported; no GatherLite or AtlasLoot importer;
no embedded AI model or gameplay automation.
