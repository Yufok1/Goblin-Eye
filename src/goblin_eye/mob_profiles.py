"""Read-only bestiary profiles from active versioned catalogs."""
import json
from collections import defaultdict

from . import classic_valuation as classic
from .farm_evidence import player_faction, world_evidence
from .research_queries import world_level_sql
from .validation import integer, text


def combat(c, npc_id, build=None, ability_offset=0, ability_limit=8, include_classic=False):
    view = "table_world_facts" if include_classic else "forever_world_facts"
    facts = [dict(r) for r in c.execute(f"""SELECT w.name,d.id dataset_id,s.source_key,d.game_build,
        json_extract(w.attributes_json,'$.catalog_metadata_source') metadata_source,
        json_extract(w.attributes_json,'$.creature_type') creature_type,
        json_extract(w.attributes_json,'$.creature_family') creature_family,
        json_extract(w.attributes_json,'$.min_level') min_level,json_extract(w.attributes_json,'$.max_level') max_level,
        CASE WHEN s.source_key='questiedb-forever' THEN json_extract(w.attributes_json,'$.source_fields."2"') END hp_low,
        CASE WHEN s.source_key='questiedb-forever' THEN json_extract(w.attributes_json,'$.source_fields."3"') END hp_high
        FROM {view} w JOIN research_datasets d ON d.id=w.dataset_id JOIN sources s ON s.id=d.source_id
        WHERE w.entity_type='npc' AND w.entity_id=? AND ((? IS NULL AND d.active=1) OR d.game_build=?)
        ORDER BY d.active DESC,d.id DESC""", (npc_id,build,build))]
    health = []
    for fact in facts:
        endpoints = [fact.pop(key) for key in ("hp_low","hp_high")]
        endpoints = [int(v) if str(v).isascii() and str(v).isdecimal() and int(v)>0 else None for v in endpoints]
        if any(endpoints):
            health.append(dict(dataset_id=fact["dataset_id"], hp_at_level_endpoints=endpoints))
    source = classic.revision(c) if include_classic else None
    row = c.execute(f"""SELECT p.profile_json FROM classic_npc n JOIN classic_mob_profile p USING(dataset_id,npc_id)
        WHERE n.dataset_id=:dataset AND n.npc_id=:npc AND {classic.MATCH}""",
        dict(dataset=source["id"],npc=npc_id,build=build)).fetchone() if source else None
    baseline = None
    if row:
        baseline = json.loads(row[0])
        abilities = baseline["abilities"]
        baseline["cast_evidence"] = sorted({a["source"] for a in abilities})
        end = ability_offset + ability_limit
        baseline.update(source=source, abilities=abilities[ability_offset:end], ability_count=len(abilities),
                        next_ability_offset=end if end<len(abilities) else None)
    return dict(npc_id=npc_id, indexed=bool(facts), catalog_assertions=facts, catalog_health=health,
        classic_baseline=baseline, forever_level_counts=None, live_population=None, competing_players=None,
        forever_respawn_seconds=None, combat_role=None,
        evidence_scope="forever_with_classic_comparison" if include_classic else "forever_tables",
        interpretation=("Forever catalog assertions are build-specific static references. Missing combat fields are unknown."
        if not include_classic else "HP endpoints and class-based HP estimates are Classic template evidence at stock rates. "
        "Spell assignments and cast events can include buffs, procs and conditional scripts. They do not establish "
        "a ranged or melee-only rotation. Classic level probability assumes a default unforced spawn. "
        "Configured Classic timers cover direct and alternative spawn rows; pools, events and live activity may differ."))


def profile(database, npc_id, cluster_radius=2, coordinate_limit=20, coordinate_offset=0, ability_limit=20, ability_offset=0, include_classic=False):
    integer(npc_id,"npc_id",1)
    integer(coordinate_limit,"coordinate_limit",1,100)
    integer(coordinate_offset,"coordinate_offset")
    integer(ability_limit,"ability_limit",1,50)
    integer(ability_offset,"ability_offset")
    with database.transaction() as c:
        if type(include_classic) is not bool:
            raise ValueError("include_classic must be boolean")
        result = combat(c,npc_id,ability_offset=ability_offset,ability_limit=ability_limit,include_classic=include_classic)
        locations, _ = world_evidence(c,player_faction(c),npc_id,cluster_radius=cluster_radius,
                                     coordinate_page=(coordinate_offset,coordinate_limit))
    return {**result, "spawn_evidence":locations.get(npc_id),
        "coordinate_basis":"Distinct Questie coordinates per area, distance in map percentage points. "
                           "Counts include the center. Map scale varies. Simultaneous spawns are unknown."}


def search(database, query="", min_level=None, max_level=None, include_shared_display=False, limit=25, offset=0):
    """Apply level overlap per source assertion, before paging unique NPC IDs."""
    term = text(query,"query",80,empty=True).strip().lower()
    integer(limit,"limit",1,50)
    integer(offset,"offset")
    for name, bound in (("min_level",min_level),("max_level",max_level)):
        if bound is not None:
            integer(bound,name,1)
    if min_level is not None and max_level is not None and min_level>max_level:
        raise ValueError("min_level exceeds max_level")
    if type(include_shared_display) is not bool:
        raise ValueError("include_shared_display must be boolean")
    with database.transaction() as c:
        facts = defaultdict(list)
        matches = defaultdict(set)
        displays = defaultdict(set)
        # Read the columns once. Joining a materialized JSON extraction to itself
        # makes an unindexed cross product on some shipped SQLite versions.
        for row in c.execute(f"""SELECT w.entity_id,w.name,{world_level_sql("min_level")} lo,
                {world_level_sql("max_level")} hi,json_extract(w.attributes_json,'$.creature_family') family,
                json_extract(w.attributes_json,'$.creature_type') kind,json_extract(w.attributes_json,'$.display_id') display
                FROM forever_world_facts w JOIN research_datasets d ON d.id=w.dataset_id
                WHERE w.entity_type='npc' AND d.active=1 ORDER BY d.id DESC"""):
            npc, name, lo, hi, family, kind, display = row
            facts[npc].append((name,lo,hi))
            if display:
                displays[npc].add(display)
            if not term:
                matches[npc].add("catalog")
                continue
            for basis, value in (("name",name),("family",family),("type",kind)):
                if value and term in value.lower():
                    matches[npc].add(basis)
        if term and include_shared_display:
            seed_displays = {display for npc in matches for display in displays[npc]}
            for npc, ids in displays.items():
                if npc not in matches and seed_displays.intersection(ids):
                    matches[npc].add("shared_display_candidate")
    rows = []
    unknown_levels = 0
    for npc,basis in sorted(matches.items()):
        assertions = facts[npc]
        if (min_level is not None or max_level is not None) and not any(
                (min_level is None or hi is not None and hi>=min_level) and
                (max_level is None or lo is not None and lo<=max_level) for _,lo,hi in assertions):
            if not any(lo is not None and hi is not None for _,lo,hi in assertions):
                unknown_levels += 1
            continue
        rows.append(dict(npc_id=npc,name=next((name for name,_,_ in assertions if name),None),
            min_level=min((lo for _,lo,_ in assertions if lo is not None),default=None),
            max_level=max((hi for _,_,hi in assertions if hi is not None),default=None),match_basis=sorted(basis)))
    return dict(records=rows[offset:offset+limit],total=len(rows), matching_ids_with_unknown_levels=unknown_levels,
        next_offset=offset+limit if offset+limit<len(rows) else None, query=query, min_level=min_level,max_level=max_level,
        scope="Active indexed names, catalog families and creature types. At least one assertion must overlap the "
              "requested levels. Optional shared Forever catalog display IDs identify visual candidates only. "
              "Untagged species, unindexed NPCs and unknown levels can be missed.")
