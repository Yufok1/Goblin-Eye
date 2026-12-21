# Everyday research

Start the Windows launcher as described in START-HERE.md at the package root. All paths are
relative to your extracted folder; the database is data/goblin-eye.db and the
default dashboard is http://127.0.0.1:8765/. The clean package contains no saved
player evidence. Its local faction, ruleset, region and realm stay unknown until
you configure them or a source reports them.

For companion work, read get_companion_context, then query fresh evidence.

## Controlling auction storage

In `config.json`, `local_scan_history_limit` defaults to 0 (no automatic
expiry). A positive number keeps that many local AHledger listing scans by
capture time and that many distinct Auctionator tables by import time for
the selected market. After a new import, older scans, their detail rows
and their cached scan documents are permanently removed. Historical
references to expired scans may no longer resolve. The daily Auctionator
price table, character saves, notes, static datasets and original addon
files are retained. SQLite can reuse freed pages. The limit counts scans
and does not impose a maximum file size.

Set `auto_sync_ahledger` to false to stop downloading public market history.
Existing public prices keep their original timestamps. Local AHledger uses
`auto_import_ahledger_scans` and Auctionator uses `auto_discover_auctionator`.
Restart the dashboard after changing settings.

The first startup after upgrading builds source and scan counts from stored
observations. Large databases can take time to finish this one-time step.
Subsequent imports maintain these counts in the transaction that saves the data.

## Controlling research storage

Each QuestieDB, ProfessionDB, ForeverGuide or catalog update imports a new
version and marks the previous one inactive. With `prune_superseded_research`
(default true), the dashboard removes superseded versions about two minutes after
it starts. It keeps every active version and, for the EverlookDB catalog, the
newest version of each other client build, so `catalog_build` queries keep
working. Cached source files are removed only when a removed version names them
and no kept version does. Auction scans, characters and notes are not touched.

`python -m goblin_eye prune-research` reports what would be removed.
Add `--apply` to remove it. SQLite reuses the freed pages; to shrink the file
itself, stop the dashboard and run `prune-research --apply --vacuum`.

## Persistent diagnostics

The dashboard appends UTC JSON records to `data/logs/diagnostics.jsonl` (or to a
`logs` folder beside a database selected outside `data/`) and keeps
four rotated files of up to 5 MiB each plus the current file. Follow it in PowerShell
with `Get-Content .\data\logs\diagnostics.jsonl -Tail 20 -Wait`.
The [read-only health prompt](HEALTH_CHECK_PROMPT.txt) covers the agent checks.

Look for `compatibility_check`, `package_verified`, repair attempts, source
failures and retry results. An old error at startup is a baseline. Check later
outcomes for the same source or file ID. A successful compatibility check
verifies the files on disk only. `capture_checked` rechecks existing evidence.
`capture_imported` identifies a newly committed snapshot and separates category
capture times from import time. Its gap lists refer to variants in that save.
The character preflight also considers eligible historical exact-link evidence.

The addon counts capture outcomes and retries in memory and saves the totals at
logout or reload. Look for `exporter_session` with the same snapshot ID, or read
`character.goblinEyeSave.diagnostics` on the character snapshot. These counts
include bag and preview links. A failed attempt can recover on a later retry.
Review pending updates, missing tooltips, and the final slot coverage together.
An absent or older exporter cannot supply counts. Unsaved events cannot be
recovered. Logs omit raw character names, links, chat, account paths and
exception text. Source health retains the original error details.

Launchers keep writable profiles, temp files and tool/model caches under
`data/runtime` on the installation's non-system drive. They reject C: for
runtime storage; installed binaries and Windows dependencies may still be read
from C:. The chat bridge has its own agent sign-ins; see IN_GAME_CHAT.md.

| Question | Query sequence |
| --- | --- |
| Available evidence | get_economic_summary, then get_source_health |
| Character or gear | list_characters, then get_character_snapshot |
| Quest route | list_characters, intended get_character_snapshot, then get_character_active_quests; page next_offset and follow quest IDs into world evidence |
| Item uses | search_items, get_item_research, get_recipe_evidence |
| Acquisition | search_acquisition_sources or get_item_acquisition, then get_world_entity |
| NPCs and locations | search_world_entities with zone/level/rank filters |
| Mob coin and drops | get_mob_valuation by NPC ID, then page item contributions. Use get_mob_valuation_coverage for catalog gaps |
| Rank mobs by coin and vendor value | search_mob_valuations with level, zone or minimum-value filters |
| Asking prices | get_market_depth for an explicit market and source |
| Supply | get_scan_summary (listed supply, not completed sales) |
| History | get_history_coverage, then dated price or scan queries |
| Source disagreements | get_fact_assertions and source-specific recipe evidence |

Keep observations separate from interpretation. Report source capture dates,
confidence and missing fields. Public quotes are regional community references;
local addon prices are personal observations. Listing disappearance does not
prove a sale. Follow compact pages' next_offset and shared provenance.

Alts Forever observations update when WoW saves after /reload or logout.
Active quest titles, objective counters and explicit turn-in readiness come from
the Alts extension. `saved_location` is a separate login/save observation with
normalized 0–1 coordinates and a UI map ID, never a live position. Missing or
partial captures must not be treated as an empty quest log. Completion history
remains available separately through `get_character_quests`.
`get_source_health` returns a bounded summary; use its section counts and
follow-ups to page sources, markets, files, adapters and public references.
Equipment slots are explicit; bags have quantities. Bank/mail/recipes need
their corresponding windows opened. Missing data is unknown and an empty
mail object alone does not prove coverage. Exported full names must not be
split into character and realm. The optional Alts extension records client
realm/race/build and timestamped character-sheet/quest observations; the base
save omits those fields. Refresh source health after a new save.

The dashboard automatically imports installed Auctionator, AHledger, Alts
Forever, ProfessionDB, Forever Guide, QuestieDB, and Mapzeroth when enabled and
discovered. Static catalogs load on startup and are checked for file changes
every 60 seconds. Blizzard reference pages and public AHledger refresh on the
configured external interval (30 minutes by default). These data addons are
installed separately by the player, and the optional WoWAI chat addon by
`Setup-WoWAI.cmd`; only `integrations/alts-forever` ships in the standalone ZIP. Keep the dashboard running for automatic
ingestion; MCP queries read its database and do not start background import
workers.

Background importers queue database writes per local database file within the
dashboard process. Large imports can make another import wait; dashboard and MCP
reads continue to use committed evidence while it runs. Source-error logging uses
the same writer queue. Downloads and source parsing happen outside write scopes.

Discovery checks common Forever client locations independently of other addons.
For a different install location, set the corresponding addon directory in
`questiedb_paths`, `mapzeroth_paths`, `professiondb_paths`, or `foreverguide_paths`;
saved-file path overrides remain available for personal observation addons.
Imports retry after failures without deleting existing evidence. Forever Guide
catalogs fail independently; name-only quest placeholders stay in cached source
coverage rather than becoming fabricated numeric quest IDs. Source health
includes active world entity, travel node and travel edge counts.

For CLI fallback, open PowerShell in the extracted folder and use the bundled
`python\python.exe -m goblin_eye` followed by `characters`, `sources`,
`observations`, `companion`, or `research TOOL --arguments-file FILE.json`.
The local API supplies /api/health, /api/characters, /api/sources, /api/items,
/api/world-search, /api/acquisition-search, /api/scan-summary, and history.

Generic auction imports and bulk recovery remain disabled. Public AHledger
syncing and supported local addon imports remain separate. A new copy has no
personal reset cutoff; this is not proof that addon observations are recent.
Explicit reset commands delete evidence and can pause collection; they are
maintenance tools, not required setup steps. Do not run them to troubleshoot
an empty view. Back up your own data before upgrades.

Connect an MCP client using AGENT_SETUP.md in this docs folder. The optional WoWAI chat interface uses a separately configured agent CLI;
there is no embedded AI model or game automation. See IN_GAME_CHAT.md. Every in-game action and decision remains yours.

## Equipment and item properties

`list_item_stats` discovers the numeric keys actually present in the selected item sources, including native
fields that have no normalized name. Use any returned key with `search_items_by_stat`. Minimum and maximum
filters use the exact key and its original units. Source-prefixed keys also expose numeric catalog metadata.
`search_items_by_effect` accepts arbitrary descriptions such as “restores mana” or “movement speed”.
Separate alternatives with OR. Read the quoted text for restrictions, duration and trigger.
These tools default to active catalogs and saved exact-link observations across all levels.
Filter explicitly with `scope`, `max_required_level`, or `include_classic`. Follow `next_offset` through the selected scope.
Exact-link evidence can include suffix or enchant stats. Follow the item ID to market depth when auction availability matters.

Use the existing `get_character_snapshot` and `get_item_research` tools. Forever Guide ItemCatalogData.lua, GearData.lua and ItemStatsData.lua import through its existing watcher independently of WoWAI. Character results include explicit slot names, observed item names/links/quality, per-item property variants and shared provenance. Item research keeps properties in compact and full replies. Slots absent from the save remain not_recorded; an explicitly nil slot is recorded_empty. Ranged is separate from Off Hand.

The catalogs can disagree on quality, levels or stats; their assertions stay separate with build and Classic fallback labels. Spell power, spell damage and school damage stay distinct unless equivalence is verified. Duplicate stat keys remain arrays in stats_raw and are omitted from normalized stats rather than summed. Base stats do not resolve bonus IDs, random suffixes or enchants from modern links. The optional Alts extension supplies timestamped client item and character-sheet observations; unsupported or uncaptured fields remain unknown. Do not call an item an upgrade, BiS or a Shadow Wrath item by its name/color alone.

For exact full-link observations, permanent enchants, Questie completion and report preflight, follow [Reliable gear research](GEAR_RESEARCH.md). These imports use the existing data addons and are independent of WoWAI.

Research coverage: narrow broad searches before paging. Follow next_offset for each chosen scope; report unsearched pages and missing metadata explicitly. Never claim no candidates from a partial page. Return fewer verified targets rather than filling a requested count with unsupported upgrades. Quest level filters use quest difficulty, not acceptance level; verify required level and prerequisites separately. Baseline dungeon drops remain classic_baseline, not verified Forever loot. Historical character observations are limited to evidence known at snapshot import; static catalogs remain current enrichment.

## Mob loot valuation

Import the published [Drop Tables shared export](https://github.com/valcheffnet/DropTables/blob/main/data/shared.json)
and the [EverlookDB NPC and item catalogs](https://everlookdb.com/data.html) as files.
The NPC catalog adds names that are searchable before loot evidence is available.

```powershell
.\python\python.exe -m goblin_eye init
.\python\python.exe -m goblin_eye import-drop-tables .\shared.json
.\python\python.exe -m goblin_eye import-everlook-catalog .\npcs.json
.\python\python.exe -m goblin_eye import-everlook-catalog .\items.json
.\python\python.exe -m goblin_eye import-classic-loot .\ClassicDB_1_12_1_z2815.sql.gz
```

Use `get_mob_valuation(npc_id=...)` or `/api/mob-valuation?npc_id=...`.
For a roster-wide estimate, `search_killable_mob_values` pages solo Forever
corpse coin plus vendor proceeds, with priced rows first. A build-matched
Forever rule takes precedence. Public Drop Tables samples can supply a modeled
per-kill subtotal when their denominator supports it. These samples can span
builds. The response reports the source, counts and missing evidence.
Use `get_mob_valuation(npc_id=...,unit_basis="forever_per_kill")` for the
contributions or the separate per-opened-corpse figure. Static hostility or a
Forever loot association identifies a candidate. The default includes unlocated
NPCs with combat evidence. Use `farm_scope="catalog"` to include unresolved
identities or `farm_scope="located"` for faction and location filters.
Mob discovery uses the active game catalogs. Solo vendor lookup and ranking default to `forever_tables`. A missing Forever rule returns an unknown amount. Explicit `unit_basis="classic_baseline_table"` selects the historical comparison. The importer
checks the archive SHA-256, loads the creature, reference, skinning and pickpocket
tables, and records their source revision. The Classic subtotal covers corpse coin
and unconditional drops. Grouped picks share a roll. Reference rolls and expected
stack sizes determine expected units. Unresolved groups and conditions appear as
gaps. A cross-version match requires the NPC ID and a corroborating catalog name.
The optional community audit compares the Classic result with the public Forever estimate and flags
comparable known subtotals that differ by a factor of two or more.
[Download the supported stock ClassicDB archive](https://raw.githubusercontent.com/cmangos/classic-db/28ef6259c782928b08a8dc9cacf6bc02e64f2b29/Full_DB/ClassicDB_1_12_1_z2815.sql.gz).

For community detail use `unit_basis="community"`. For community rankings use
`unit_basis="provider_modeled_per_kill"`. The default community scenario uses
vendor prices and the source's group-size-one bucket.
Where the feed provides an empty-corpse factor, the modeled per-kill estimate is
the recorded quantity or copper per opened corpse times the published
lootable-to-kill ratio. Equal counts also qualify for a solo sample whose
lineage contains only EG Link. Other equal-count samples remain per opened corpse. The feed
has upstream estimates, mixed builds, and incomplete zero-coin evidence.
Catalog builds are separate from loot observation builds. The feed omits quest
items, pickpocketing, container contents and instance difficulty.

Skinning requires an explicit `skinning_per_kill` scenario input for eligible
characters. A container drop uses its vendor value in the default valuation.
An optional `ask_market` and `ask_source` select dated gross asks for supported
stackable base items. Local AHledger uses the lowest unit buyout from the
latest saved scan for the selected market and reports the snapshot ID and capture
time. The item uses vendor value when it is higher or when a matching quote is
unavailable. Sales, fees and variant prices require separate
evidence. Use `get_mob_valuation_coverage(catalog_build=...)` for counts of
unique NPCs with combat, coin, item-quantity and vendor-price evidence.

`search_mob_valuations(max_level=42,min_value_copper=500)` ranks the indexed
farm candidates. When QuestieDB is installed, the default requires a static
coordinate pair within the area's percentage bounds and excludes NPCs marked
friendly to the selected market faction. An unknown faction excludes only
NPCs known friendly to both sides. Use `player_faction` to override that choice.
Remaining candidates may be neutral, conditional or hostile. Static coordinates
can include instances and establish neither current availability nor respawn rate.
Use `farm_scope="catalog"` to include friendly and unlocated entries in the
valuation scope, or `farm_scope="located"` to require coordinates even when the
location catalog is absent. Farm exclusions are counted before valuation.

`get_mob_profile` takes any indexed NPC ID. It returns the available Forever catalog type and level assertions. Use `include_classic=true` only for an explicit historical HP, spell or respawn comparison. Page spells and map points with `ability_offset` and `coordinate_offset`.
`search_mob_profiles` accepts a level range alone or an optional name, family
or type. Its level filter accepts overlap. Its optional shared-display matches
are visual leads. To filter a valuation search by camp, supply `min_cluster_points`
and `cluster_radius` in area-map percentage points. Live population, competition
and actual Forever level frequencies are unavailable from these static inputs.

Coin detail compares the solo average per opened corpse to the upper bound of
the Classic coin table. A mean above that bound flags a discrepancy even when
the Forever per-kill denominator is unknown. The default NPC lookup returns an unknown subtotal and the missing table when its Forever rules are absent. Mob profiles retain NPC identities while suppressing encounter-derived and mixed-origin attributes. Rankings
keep each selected denominator and source basis separate.

The minimum-value filter above selects
NPCs with a modeled per-kill subtotal of at least 5s. Level caps use the highest
level in each NPC's active evidence. Follow `next_offset` for more results.
Set `include_unvalued=true` with no positive minimum to page through matching
catalog NPCs with unknown values after the estimated values. Use
`unit_basis="per_opened_corpse"` to compare public records on that denominator.
Use `loot_build` to require an exact published loot build. Data from datasets
with mixed or unknown loot builds has no exact build match.
Compare the coin and vendor estimates, provider-reported kills and opened
corpses, and each row's missing evidence. Unknown coin or unpriced drops can
leave the known subtotal partial. The response also shows the top vendor
contributions and counts of excluded NPCs. Use `get_mob_valuation` for sample
provenance and item contribution pages for any result.

The database retains the original export, revision hash, and contributing
sources. The estimates use one shared export revision without re-adding other
sites' reports from its contributing sources. Credit goes to Drop Tables
contributors and its named upstream sources. The shared data is distributed
under [CC BY-SA 4.0 with upstream attribution](https://github.com/valcheffnet/DropTables/blob/main/LICENSE-DATA).
EverlookDB details its sources in [Credits and licenses](https://everlookdb.com/credits.html).
