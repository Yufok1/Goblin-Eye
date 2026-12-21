"""Independent stock Classic corpse estimates, priced against versioned Forever vendor data."""
from .ingestion.classic_loot import LIMITS

BASIS = "classic_baseline_table"
# GenerateMoneyLoot rolls wide ranges in increments of 256 copper.
COIN = """CASE WHEN n.max_coin<=n.min_coin THEN n.max_coin
          WHEN n.max_coin-n.min_coin>=32700 THEN ((n.min_coin >> 8)+(n.max_coin >> 8))*128.0
          ELSE (n.min_coin+n.max_coin)/2.0 END"""

# Use an ID corroborated by a catalog name. This also rejects ID collisions.
MATCH = """EXISTS (SELECT 1 FROM world_entity_facts w JOIN research_datasets d ON d.id=w.dataset_id
    WHERE w.entity_type='npc' AND w.entity_id=n.npc_id AND w.name=n.name COLLATE NOCASE
    AND ((:build IS NULL AND d.active=1) OR d.game_build=:build))"""
SERVICE = """EXISTS (SELECT 1 FROM catalog_npc_services v JOIN research_datasets d ON d.id=v.dataset_id
    JOIN world_entity_facts w ON w.dataset_id=v.dataset_id AND w.entity_type='npc' AND w.entity_id=v.npc_id
    WHERE v.npc_id=r.npc_id AND ((:build IS NULL AND d.active=1) OR d.game_build=:build)
    AND json_extract(w.attributes_json,'$.catalog_metadata_source') IN ('classicdb','game')
    AND (v.sells>0 OR length(trim(v.trains))>0 OR lower(v.services) LIKE '%vendor%'
    OR lower(v.services) LIKE '%trainer%'))"""

PRICES = """prices AS MATERIALIZED (
    SELECT item_id,vendor_sell_copper FROM (
        SELECT p.item_id,p.vendor_sell_copper,row_number() OVER (PARTITION BY p.item_id
            ORDER BY d.active DESC,s.trust_rank,d.retrieved_at DESC,d.id DESC) priority
        FROM item_vendor_prices p JOIN research_datasets d ON d.id=p.dataset_id
        JOIN sources s ON s.id=d.source_id
        WHERE (:build IS NULL AND d.active=1) OR d.game_build=:build
    ) WHERE priority=1
)"""


def revision(c):
    row = c.execute("""SELECT d.id,d.source_version,d.sha256,d.retrieved_at,s.url,s.source_key
        FROM research_datasets d JOIN sources s ON s.id=d.source_id
        WHERE d.active=1 AND d.dataset_key='classic-world' AND s.source_key='cmangos-classic-db'""").fetchone()
    return dict(row) if row else None


def price_catalogs(c, build):
    return [dict(r) for r in c.execute("""SELECT s.source_key,d.game_build,d.sha256,d.retrieved_at
        FROM research_datasets d JOIN sources s ON s.id=d.source_id WHERE
        ((? IS NULL AND d.active=1) OR d.game_build=?) AND EXISTS
        (SELECT 1 FROM item_vendor_prices p WHERE p.dataset_id=d.id)""", (build,build))]


def detail(c, npc_id, dataset, build, limit, offset):
    base = dict(unit_basis=BASIS, source=dataset, known_subtotal_copper=None, valuation_status="unavailable",
                expected_coin_copper=None, expected_vendor_copper=None, records=[], total=0, next_offset=None,
                limitations=[LIMITS], price_catalog_build=build, price_catalogs=price_catalogs(c, build))
    if not dataset:
        return {**base, "missing": ["ClassicDB archive has not been imported."]}
    params = dict(npc=npc_id, dataset=dataset["id"], build=build)
    n = c.execute(f"SELECT n.*,{COIN} coin FROM classic_npc n WHERE dataset_id=:dataset AND npc_id=:npc AND {MATCH}",
                  params).fetchone()
    if not n:
        return {**base, "missing": ["No matching Classic template for this Forever NPC ID and name."]}
    params["entry"] = n["corpse"]
    rows = c.execute(f"""WITH {PRICES}, yields AS (
        SELECT rule.item_id,sum(rule.expected_units * path.expected_rolls) expected_units
        FROM classic_loot_path path JOIN classic_loot_rule rule ON rule.dataset_id=path.dataset_id
            AND rule.method=path.target_method AND rule.entry=path.target_entry
        WHERE path.dataset_id=:dataset AND path.method='corpse' AND path.entry=:entry
            AND rule.min_count_or_ref>0 AND rule.expected_units>0 GROUP BY rule.item_id)
        SELECT y.*,p.vendor_sell_copper,expected_units*p.vendor_sell_copper contribution_copper
        FROM yields y LEFT JOIN prices p USING(item_id)
        ORDER BY contribution_copper DESC,y.item_id""", params).fetchall()
    missing = [r[0] for r in c.execute("""SELECT reason FROM classic_loot_gap
        WHERE dataset_id=:dataset AND method='corpse' AND entry=:entry""", params)]
    if n["corpse"] and not c.execute("""SELECT 1 FROM classic_loot_path WHERE dataset_id=:dataset
            AND method='corpse' AND entry=:entry LIMIT 1""", params).fetchone():
        missing.append("missing_corpse_table")
    unpriced = sum(r["vendor_sell_copper"] is None for r in rows)
    if unpriced:
        missing.append("missing_vendor_prices")
    coin = n["coin"]
    vendor = sum(r["contribution_copper"] or 0 for r in rows)
    records = [dict(r) for r in rows[offset:offset+limit]]
    for row in records:
        item = c.execute("SELECT name FROM selected_item_names WHERE item_id=?", (row["item_id"],)).fetchone()
        row["name"] = item[0] if item else None
    return {**base, "min_coin_copper": n["min_coin"], "max_coin_copper": n["max_coin"],
            "expected_coin_copper": coin, "expected_vendor_copper": vendor, "known_subtotal_copper": coin+vendor,
            "valuation_status": "partial" if missing else "estimated", "template_ids":
            {key: n[key] for key in ("corpse","skinning","pickpocket")}, "records": records,
            "unpriced_outcome_count": unpriced, "missing": missing, "total": len(rows),
            "next_offset": offset+limit if offset+limit < len(rows) else None}


def ranking(c, roster_sql, args, dataset, minimum, include_unvalued, limit, offset):
    # Materialize per-template values once; shared world-drop tables can have hundreds of items.
    # The caller's roster SQL uses positional bindings; these parameters follow it in SQL order.
    query = f"""WITH {roster_sql}, {PRICES},
        direct AS MATERIALIZED (
            SELECT method,entry,sum(r.expected_units * p.vendor_sell_copper) copper,
                max(p.vendor_sell_copper IS NULL) unpriced
            FROM classic_loot_rule r LEFT JOIN prices p ON p.item_id=r.item_id
            WHERE r.dataset_id=:dataset AND r.min_count_or_ref>0 AND r.expected_units>0 GROUP BY method,entry
        ), loot AS (
            SELECT path.entry,sum(path.expected_rolls * direct.copper) vendor,max(direct.unpriced) unpriced
            FROM classic_loot_path path LEFT JOIN direct ON direct.method=path.target_method AND direct.entry=path.target_entry
            WHERE path.dataset_id=:dataset AND path.method='corpse' GROUP BY path.entry
        )
        SELECT r.*,n.name,n.npc_id classic_id,n.corpse,{COIN} coin,loot.vendor,
            (coalesce(loot.unpriced,0) OR (n.corpse>0 AND loot.entry IS NULL) OR EXISTS (
                SELECT 1 FROM classic_loot_gap g WHERE g.dataset_id=n.dataset_id
                AND g.method='corpse' AND g.entry=n.corpse)) partial,
            {SERVICE} service_npc
        FROM roster r LEFT JOIN classic_npc n ON n.npc_id=r.npc_id AND n.dataset_id=:dataset AND {MATCH}
        LEFT JOIN loot ON loot.entry=n.corpse"""
    # Bind named parameters and convert the roster's positional filters to named parameters.
    bindings = {"build": None, "dataset": dataset["id"] if dataset else None}
    for index, value in enumerate(args):
        key = f"scope{index}"
        query = query.replace("?", ":"+key, 1)
        bindings[key] = value
    rows = c.execute(query, bindings).fetchall()
    hits = []
    counts = dict(indexed_scope=len(rows), excluded_service_npcs=0, missing_classic_template=0,
                  above_or_equal_minimum=0, below_minimum=0, unvalued_included=0)
    for r in rows:
        if r["service_npc"]:
            counts["excluded_service_npcs"] += 1
            continue
        known = r["classic_id"] is not None
        value = r["coin"] + (r["vendor"] or 0) if known else None
        if not known:
            counts["missing_classic_template"] += 1
            if not include_unvalued or minimum:
                continue
            counts["unvalued_included"] += 1
        elif value < minimum:
            counts["below_minimum"] += 1
            continue
        else:
            counts["above_or_equal_minimum"] += 1
        hits.append(dict(npc_id=r["npc_id"], name=r["name"], min_level=r["min_level"], max_level=r["max_level"],
                         expected_coin_copper=r["coin"], expected_vendor_copper=(r["vendor"] or 0) if known else None,
                         known_subtotal_copper=value, valuation_status=("partial" if r["partial"] else "estimated")
                         if known else "unavailable", corpse_template=r["corpse"]))
    hits.sort(key=lambda h: (h["known_subtotal_copper"] is None, -(h["known_subtotal_copper"] or 0), h["npc_id"]))
    page = hits[offset:offset+limit]
    entries = sorted({h["corpse_template"] for h in page if h["corpse_template"]})
    top = {}
    if entries:
        keys = ",".join("?" for _ in entries)
        # Only the displayed rows need item names and the per-drop breakdown.
        prices = PRICES.replace(":build", "NULL")
        drops = c.execute(f"""WITH {prices}, items AS (
            SELECT p.entry,r.item_id,sum(p.expected_rolls*r.expected_units) expected_units
            FROM classic_loot_path p JOIN classic_loot_rule r ON r.dataset_id=p.dataset_id
              AND r.method=p.target_method AND r.entry=p.target_entry
            WHERE p.dataset_id=? AND p.method='corpse' AND p.entry IN ({keys})
              AND r.min_count_or_ref>0 AND r.expected_units>0 GROUP BY p.entry,r.item_id
        ), priced AS (SELECT i.*,v.vendor_sell_copper,i.expected_units*v.vendor_sell_copper contribution_copper
            FROM items i JOIN prices v USING(item_id) WHERE v.vendor_sell_copper>0)
        SELECT *, (SELECT name FROM selected_item_names n WHERE n.item_id=h.item_id) name FROM (
            SELECT *,row_number() OVER(PARTITION BY entry ORDER BY contribution_copper DESC,item_id) pos
            FROM priced) h WHERE pos<=3 ORDER BY entry,pos""", (dataset["id"], *entries))
        for drop in drops:
            top.setdefault(drop["entry"], []).append({k: drop[k] for k in
                ("item_id","name","expected_units","vendor_sell_copper","contribution_copper")})
    for h in page:
        h["top_vendor_drops"] = top.get(h.pop("corpse_template"), [])
        if h["name"] is None:
            name = c.execute("""SELECT w.name FROM world_entity_facts w JOIN research_datasets d ON d.id=w.dataset_id
                WHERE w.entity_type='npc' AND w.entity_id=? AND w.name IS NOT NULL AND d.active=1
                ORDER BY d.retrieved_at DESC,d.id DESC LIMIT 1""", (h["npc_id"],)).fetchone()
            h["name"] = name[0] if name else None
    return dict(records=page, total=len(hits), coverage=counts, unit_basis=BASIS, source=dataset,
                limit=limit, offset=offset, next_offset=offset+limit if offset+limit<len(hits) else None,
                interpretation=LIMITS, price_catalogs=price_catalogs(c,None),
                include_unvalued=include_unvalued, min_value_copper=minimum)


def coverage(c, build):
    # Same counts as SERVICE and MATCH per NPC, computed once as sets. CROSS
    # JOINs start from the selected datasets, so superseded rows are not read.
    row = c.execute("""WITH roster AS (
        SELECT DISTINCT w.entity_id npc_id FROM research_datasets d CROSS JOIN world_entity_facts w ON d.id=w.dataset_id
        WHERE w.entity_type='npc' AND ((:build IS NULL AND d.active=1) OR d.game_build=:build)
    ), service AS (
        SELECT DISTINCT v.npc_id FROM research_datasets d CROSS JOIN catalog_npc_services v ON v.dataset_id=d.id
        CROSS JOIN world_entity_facts w ON w.dataset_id=v.dataset_id AND w.entity_type='npc' AND w.entity_id=v.npc_id
        WHERE ((:build IS NULL AND d.active=1) OR d.game_build=:build)
        AND json_extract(w.attributes_json,'$.catalog_metadata_source') IN ('classicdb','game')
        AND (v.sells>0 OR length(trim(v.trains))>0 OR lower(v.services) LIKE '%vendor%'
        OR lower(v.services) LIKE '%trainer%')
    ), names AS MATERIALIZED (
        SELECT DISTINCT w.entity_id npc_id, w.name FROM research_datasets d CROSS JOIN world_entity_facts w ON d.id=w.dataset_id
        WHERE w.entity_type='npc' AND w.name IS NOT NULL AND ((:build IS NULL AND d.active=1) OR d.game_build=:build)
    ), eligible AS (SELECT r.npc_id, r.npc_id IN (SELECT npc_id FROM service) service_npc FROM roster r)
    SELECT count(*) FILTER (WHERE n.npc_id IS NOT NULL) indexed_with_classic_template,
        count(*) FILTER (WHERE n.npc_id IS NULL) indexed_missing_classic_template,
        count(*) FILTER (WHERE service_npc) catalog_service_npcs,
        count(*) FILTER (WHERE NOT service_npc AND n.npc_id IS NOT NULL) non_service_with_classic_template,
        count(*) FILTER (WHERE NOT service_npc AND n.npc_id IS NULL) non_service_missing_classic_template
    FROM eligible e LEFT JOIN classic_npc n ON n.npc_id=e.npc_id AND n.dataset_id IN (
        SELECT id FROM research_datasets WHERE active=1 AND dataset_key='classic-world')
        AND EXISTS (SELECT 1 FROM names m WHERE m.npc_id=n.npc_id AND m.name=n.name COLLATE NOCASE)""",
        {"build": build}).fetchone()
    return dict(row)


def guide_estimate(c, npc_id, build):
    row = c.execute(f"""WITH {PRICES}, items AS (
        SELECT a.item_id,min(probability) lo,max(probability) hi FROM acquisition_facts a
        JOIN research_datasets d ON d.id=a.dataset_id JOIN sources s ON s.id=d.source_id
        WHERE a.entity_type='npc' AND a.entity_id=:npc AND d.active=1 AND a.method='drop'
          AND a.evidence_basis='classic_baseline' AND s.source_key='foreverguide-acquisition'
          AND a.quest_condition=0 AND probability IS NOT NULL GROUP BY a.item_id
    ) SELECT count(*) linked_items,count(*) FILTER(WHERE lo=hi AND vendor_sell_copper IS NOT NULL) priced_items,
        sum(CASE WHEN lo=hi THEN lo*vendor_sell_copper END) known_vendor_copper
        FROM items LEFT JOIN prices USING(item_id)""", dict(build=build,npc=npc_id)).fetchone()
    return {**dict(row), "basis":"Classic Guide probabilities, one unit per drop, no coin. Independent scenario."}
