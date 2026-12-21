"""Static Questie farm evidence shared by all valuation bases."""
import json
from collections import defaultdict
from math import floor, isfinite

from goblin_eye.ingestion.questiedb import SOURCE_KEY
from goblin_eye import zone_labels


def player_faction(c, requested=None):
    if requested is not None:
        if requested not in ("alliance", "horde", "unknown"):
            raise ValueError("player_faction must be alliance, horde or unknown")
        return requested
    row = c.execute("SELECT faction FROM local_market_profile WHERE id=1").fetchone()
    return row[0] if row and row[0] in ("alliance", "horde") else "unknown"


def cluster(points_by_area, radius):
    """Count distinct same-area positions around each listed coordinate."""
    if type(radius) not in (int, float) or not isfinite(radius) or not 0.01 <= radius <= 100:
        raise ValueError("cluster_radius must be between 0.01 and 100 map percentage points")
    best = None
    for area, points in sorted(points_by_area.items()):
        cells = defaultdict(list)
        for x, y in points:
            cells[floor(x/radius), floor(y/radius)].append((x,y))
        for x, y in points:
            cx, cy = floor(x/radius), floor(y/radius)
            count = sum((a-x)**2 + (b-y)**2 <= radius**2
                for i in range(cx-1,cx+2) for j in range(cy-1,cy+2) for a,b in cells.get((i,j), ()))
            if best is None or count > best["unique_points"]:
                best = dict(area_id=area, x=x, y=y, unique_points=count)
    return best


def world_evidence(c, faction, npc_id=None, zone=None, cluster_radius=None, candidate_ids=None, coordinate_page=None):
    dataset = c.execute("""SELECT d.id,d.manifest_json,d.source_id FROM research_datasets d
        JOIN sources s ON s.id=d.source_id WHERE d.active=1 AND s.source_key=? AND d.dataset_key='world-spawns'
        ORDER BY d.id DESC LIMIT 1""", (SOURCE_KEY,)).fetchone()
    if not dataset:
        return {}, None
    zone_maps = set(zone_labels.zone_maps(c, zone)) if zone else set()
    area_maps = zone_labels.labels(c)["area_maps"]
    places = {}

    def place(area):
        if area not in places:
            places[area] = zone_labels.place(c, area)
        return places[area]
    sql = """SELECT entity_id,json_extract(attributes_json,'$.spawns_by_area') points,
        json_extract(attributes_json,'$.friendly_to') friendly,
        json_extract(attributes_json,'$.enemy_group_mask') enemy_mask FROM world_entity_facts
        WHERE dataset_id=? AND entity_type='npc'"""
    args = [dataset["id"]]
    if npc_id is not None:
        sql += " AND entity_id=?"
        args.append(npc_id)
    evidence = {}
    for r in c.execute(sql,args):
        if candidate_ids is not None and r["entity_id"] not in candidate_ids:
            continue
        coords = json.loads(r["points"]) if r["points"] else {}
        friendly = r["friendly"]
        areas = []
        count = 0
        by_area = {}
        for area, points in coords.items():
            if zone_maps and area_maps.get(int(area)) not in zone_maps:
                continue
            distinct = sorted({(p[0],p[1]) for p in points if isinstance(p,(list,tuple)) and len(p)>=2
                              and all(type(n) in (int,float) and 0 <= n <= 100 for n in p[:2])})
            valid = len(distinct)
            if valid:
                by_area[int(area)] = distinct
                count += valid
                areas.append(int(area))
        blocked = friendly == "AH" or (faction, friendly) in (("alliance","A"), ("horde","H"))
        reaction = "friendliness_not_established_for_player"
        if blocked:
            reaction = "known_friendly"
        elif (faction, friendly) in (("alliance","H"), ("horde","A")):
            reaction = "friendly_to_opposing_faction_only"
        mask = r["enemy_mask"]
        if not blocked and isinstance(mask, int) and faction in ("alliance", "horde"):
            if mask & (1 | (2 if faction == "alliance" else 4)):
                reaction = "hostile_by_static_enemy_mask"
        evidence[r["entity_id"]] = dict(coordinate_count=count, coordinate_area_ids=areas,
            friendly_to=friendly, friendly_for_player=blocked, dataset_id=dataset["id"],
            reaction_status=reaction, enemy_group_mask=mask)
        info = evidence[r["entity_id"]]
        info["zones"] = sorted({place(area)["zone_name"] for area in areas} - {None})
        if cluster_radius is not None:
            best = cluster(by_area, cluster_radius)
            if best:
                best.update({k: v for k, v in place(best["area_id"]).items() if v is not None})
            info.update(cluster_radius_map_pct=cluster_radius, tightest_cluster=best)
        if coordinate_page is not None:
            offset, limit = coordinate_page
            points = [(area,x,y) for area in sorted(by_area) for x,y in by_area[area]]
            info.update(coordinates=[dict(area_id=a,x=x,y=y,**{k: v for k, v in place(a).items() if v is not None})
                                     for a,x,y in points[offset:offset+limit]],
                        next_coordinate_offset=offset+limit if offset+limit<count else None)
    return evidence, dataset["id"]


def coin_check(sample, table):
    corpse = sample["corpse_sample"] or {}
    opened = corpse.get("sampled_corpses")
    lo, hi = table.get("min_coin_copper"), table.get("max_coin_copper")
    average = corpse["reported_coin_copper"] / opened if opened and corpse.get("coin_drops") else None
    return dict(opened_corpses=opened, reported_coin_events=corpse.get("coin_drops"),
                community_per_opened_corpse_copper=average, classic_min_copper=lo, classic_max_copper=hi,
                classic_expected_per_kill_copper=table.get("expected_coin_copper"),
                above_classic_max=(average > hi) if average is not None and hi is not None
                and sample["group_size"]==1 else None,
                interpretation="A solo opened-corpse average above the Classic maximum is a source discrepancy. "
                               "Counts may be modeled or span builds; the comparison supplies no Forever per-kill conversion.")
