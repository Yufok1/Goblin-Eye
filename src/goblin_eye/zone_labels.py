"""Zone and subzone names for UI maps and area IDs.

Reviewed ForeverGuide labels name the classic UI maps. Forever-only zones
(Riverglades, Mount Hyjal, Zephras Isle) come from the comments in the active
QuestieDB areaIdToUiMapId.lua, retained as a cached source document.
"""
from __future__ import annotations

import json
import threading

from goblin_eye.ingestion.questiedb import AREA_MAP_FILE, SOURCE_KEY, parse_area_labels, parse_area_maps
from goblin_eye.world_labels import ZONE_NAMES, ZONE_PROVENANCE

_CACHE: dict[str, dict] = {}
_LOCK = threading.Lock()


def labels(c):
    """dict(area_maps, area_names, zone_names, provenance) for the active QuestieDB dataset."""
    dataset = c.execute("""SELECT d.id,d.manifest_json,d.source_id,d.source_version,d.retrieved_at
        FROM research_datasets d JOIN sources s ON s.id=d.source_id
        WHERE d.active=1 AND s.source_key=? AND d.dataset_key='world-spawns'
        ORDER BY d.id DESC LIMIT 1""", (SOURCE_KEY,)).fetchone()
    sha = json.loads(dataset["manifest_json"]).get(AREA_MAP_FILE, {}).get("sha256") if dataset else None
    with _LOCK:
        if sha in _CACHE:
            return _CACHE[sha]
    area_maps, area_names, questie_maps, provenance = {}, {}, {}, None
    if sha:
        doc = c.execute("SELECT id,body FROM source_documents WHERE source_id=? AND sha256=?",
                        (dataset["source_id"], sha)).fetchone()
        if doc:
            body = bytes(doc["body"])
            area_maps = parse_area_maps(body)
            area_names, questie_maps = parse_area_labels(body)
            provenance = dict(source_key=SOURCE_KEY, source_version=dataset["source_version"],
                              retrieved_at=dataset["retrieved_at"], document_id=doc["id"], sha256=sha,
                              raw_reference=AREA_MAP_FILE + " (trailing comments)",
                              limitations="Names come from source comments, not live client lookups.")
    zone_names = {ui_map: (name, ZONE_PROVENANCE) for ui_map, name in ZONE_NAMES.items()}
    for ui_map, name in questie_maps.items():
        zone_names.setdefault(ui_map, (name, provenance))
    value = dict(area_maps=area_maps, area_names=area_names, zone_names=zone_names, provenance=provenance)
    with _LOCK:
        _CACHE.clear()
        _CACHE[sha] = value
    return value


def zone_maps(c, zone):
    """UI map IDs whose zone name contains the requested text."""
    needle = zone.strip().casefold()
    return sorted(ui_map for ui_map, (name, _) in labels(c)["zone_names"].items() if needle in name.casefold())


def place(c, area_id):
    """Zone and subzone names for a QuestieDB area ID."""
    value = labels(c)
    ui_map = value["area_maps"].get(area_id)
    zone = value["zone_names"].get(ui_map)
    area_name = value["area_names"].get(area_id)
    return dict(ui_map_id=ui_map, zone_name=zone[0] if zone else None,
                area_name=area_name if area_name != (zone[0] if zone else None) else None)
