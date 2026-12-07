"""Project the retained ClassicDB revision once so read-only clients can query it by ID."""
from collections import defaultdict
import hashlib
import json
import re

from . import classic_loot


STATS = "Entry MinLevel MaxLevel MinLevelHealth MaxLevelHealth UnitClass HealthMultiplier CreatureType Family SpellList AIName ScriptName ArmorMultiplier ModelId1 ModelId2 ModelId3 ModelId4".split()
PROJECTION = {
    "creature_template": STATS,
    "creature_template_classlevelstats": ["Level", "Class", "BaseHealthExp0"],
    "creature_ai_scripts": ["id", "creature_id", "event_type", "event_chance",
                            *[f"action{i}_{field}" for i in (1, 2, 3) for field in ("type", "param1")], "comment"],
    "creature_spell_list": ["Id", "SpellId", "Comments"],
    "creature_template_spells": ["entry", "setId", *[f"spell{i}" for i in range(1, 11)]],
    "creature": ["guid", "id", "spawntimesecsmin", "spawntimesecsmax"],
    "creature_spawn_entry": ["guid", "entry"],
}


def unquote(value):
    return re.sub(r"\\(.)", r"\1", value[1:-1]) if value.startswith("'") else None


def install_profiles(c, dataset, body):
    templates, class_health, spawns = {}, {}, {}
    abilities, spell_lists, choices, timers = (defaultdict(list) for _ in range(4))
    for table, row in classic_loot.dump_rows(body, PROJECTION):
        if table == "creature_template":
            templates[int(row[0])] = dict(zip(STATS, row))
        elif table == "creature_template_classlevelstats":
            level, unit_class, hp = map(int, row)
            class_health[level, unit_class] = hp
        elif table == "creature_ai_scripts":
            script, npc, event, chance = map(int, row[:4])
            for action, spell in zip(row[4:10:2], row[5:10:2]):
                if action == "11" and int(spell) > 0:
                    abilities[npc].append(dict(spell_id=int(spell), source=table, script_id=script,
                        event_type=event, event_chance_pct=chance, description=unquote(row[-1])))
        elif table == "creature_template_spells":
            for spell in map(int, row[2:]):
                if spell > 0:
                    abilities[int(row[0])].append(dict(spell_id=spell, source=table, set_id=int(row[1])))
        elif table == "creature_spell_list":
            if int(row[1]) > 0:
                spell_lists[int(row[0])].append(dict(spell_id=int(row[1]), source=table, description=unquote(row[2])))
        elif table == "creature_spawn_entry":
            guid, npc = map(int, row)
            choices[guid].append(npc)
        elif table == "creature":
            guid, npc, low, high = map(int, row)
            spawns[guid] = (npc, low, high)
    for guid, (npc, low, high) in spawns.items():
        for entry in ([npc] if npc else choices[guid]):
            if low >= 0 and high >= low:
                timers[entry].append((low, high))

    def profiles():
        for npc, row in templates.items():
            lo, hi = int(row["MinLevel"]), int(row["MaxLevel"])
            unit_class = int(row["UnitClass"])
            multiplier = float(row["HealthMultiplier"])
            raw = [int(row[key]) or None for key in ("MinLevelHealth", "MaxLevelHealth")]
            class_hp = [class_health.get((level, unit_class)) for level in (lo, hi)]
            modeled = None
            if multiplier >= 0 and float(row["ArmorMultiplier"]) >= 0 and all(class_hp):
                modeled = [int(hp * (multiplier or 1) + 0.5) for hp in class_hp]
            respawns = timers[npc]
            assigned = abilities[npc] + spell_lists[int(row["SpellList"])]
            profile = dict(min_level=lo, max_level=hi, unit_class_id=unit_class,
                template_hp_at_level_endpoints=raw, estimated_class_hp_at_level_endpoints=modeled,
                hp_multiplier=multiplier, creature_type_id=int(row["CreatureType"]), family_id=int(row["Family"]) or None,
                display_ids=sorted({int(row[f"ModelId{i}"]) for i in (1,2,3,4)} - {0}),
                ai=unquote(row["AIName"]) or None, script=unquote(row["ScriptName"]) or None,
                abilities=assigned, default_level_probability_each=1/(hi-lo+1) if hi >= lo > 0 else None,
                configured_respawn_seconds=[min(t[0] for t in respawns), max(t[1] for t in respawns)] if respawns else None,
                direct_or_alternative_spawn_rows=len(respawns))
            yield dataset, npc, json.dumps(profile, separators=(",", ":"))
    c.executemany("INSERT INTO classic_mob_profile VALUES (?,?,?)", profiles())
    c.execute("INSERT INTO classic_profile_import VALUES (?)", (dataset,))


def backfill_profiles(database):
    pending = """SELECT d.id, json_extract(d.manifest_json,'$.document_id') doc_id
        FROM research_datasets d JOIN sources s ON s.id=d.source_id
        WHERE d.active=1 AND d.dataset_key='classic-world' AND s.source_key='cmangos-classic-db'
        AND d.sha256=? AND NOT EXISTS (SELECT 1 FROM classic_profile_import p WHERE p.dataset_id=d.id)"""
    with database.transaction() as c:
        if not c.execute(pending, (classic_loot.SHA256,)).fetchone():
            return
    with database.write_transaction() as c:
        for dataset, doc_id in c.execute(pending, (classic_loot.SHA256,)).fetchall():
            doc = c.execute("SELECT body FROM source_documents WHERE id=?", (doc_id,)).fetchone()
            if not doc or hashlib.sha256(doc[0]).hexdigest() != classic_loot.SHA256:
                raise ValueError("ClassicDB profile backfill requires the original verified source document")
            install_profiles(c, dataset, doc[0])
