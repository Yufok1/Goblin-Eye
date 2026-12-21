"""Read build-matched, source-attributed Forever rules from the existing mob and loot tables."""
from .ingestion.loot_catalogs import EVERLOOK

BASIS = "forever_tables"
PER_KILL = "forever_per_kill"
MISSING = "No sourced Forever coin or loot rule for this NPC in the selected build."


def world_build(c, requested):
    if requested:
        return requested
    row = c.execute("""SELECT d.game_build FROM research_datasets d JOIN sources s ON s.id=d.source_id
        WHERE d.active=1 AND s.source_key=? AND d.dataset_key='npcs' ORDER BY d.id DESC LIMIT 1""",(EVERLOOK,)).fetchone()
    return row[0] if row else None


def templates(c, build, npc_id=None):
    sql = """SELECT m.id,m.name,m.min_level,m.max_level,m.expected_coin_copper,m.retrieved_at,m.raw_reference,s.source_key
        FROM mobs m JOIN sources s ON s.id=m.source_id WHERE m.game_build=?
        AND lower(m.content_phase) IN ('forever','wow forever') AND m.evidence_kind='extracted'
        AND s.source_type='official_publication' AND length(trim(m.raw_reference))>0"""
    args = [build]
    if npc_id is not None:
        sql += " AND m.id=?"
        args.append(npc_id)
    return {r["id"]:dict(r) for r in c.execute(sql,args)}


def detail(c, npc_id, build, template, limit, offset, asks=None):
    """Sourced table value. With asks (mob_valuation.AskPricer) a drop uses its
    listed ask when that beats the build-matched vendor price."""
    result = dict(npc_id=npc_id,unit_basis=BASIS,loot_scope=BASIS,game_build=build,records=[],total=0,
        next_offset=None,expected_coin_copper=None,expected_vendor_copper=None,known_subtotal_copper=None,
        missing=[],valuation_status="unavailable",complete_loot_table=False)
    if asks is not None:
        result["expected_ask_copper"] = None
    if not template:
        result["missing"].append(MISSING)
        return result
    result["source"] = {k:template[k] for k in ("raw_reference","source_key","retrieved_at")}
    # The legacy column defaults to zero even when the importer received no coin field.
    coin = template["expected_coin_copper"] if template["expected_coin_copper"]>0 else None
    if coin is None:
        result["missing"].append("Coin amount lacks an explicit positive entry or a verified zero.")
    rows = c.execute("""SELECT l.item_id,l.drop_probability,l.min_quantity,l.max_quantity,l.raw_reference,
            s.source_key,l.retrieved_at,p.vendor_sell_copper
        FROM loot_entries l JOIN sources s ON s.id=l.source_id LEFT JOIN item_vendor_prices p
          ON p.item_id=l.item_id AND p.dataset_id=(SELECT d.id FROM research_datasets d JOIN sources v
              ON v.id=d.source_id WHERE v.source_key=? AND d.dataset_key='items' AND d.game_build=?
              ORDER BY d.active DESC,d.id DESC LIMIT 1)
        WHERE l.mob_id=? AND l.game_build=? AND lower(l.content_phase) IN ('forever','wow forever')
          AND s.source_type='official_publication' AND l.evidence_kind='extracted' AND length(trim(l.raw_reference))>0
        ORDER BY l.item_id,s.trust_rank,l.retrieved_at DESC,s.id""",(EVERLOOK,build,npc_id,build)).fetchall()
    if asks is not None:
        asks.prepare(row["item_id"] for row in rows)
    items = {}
    for row in rows:
        item = dict(row)
        previous = items.get(row["item_id"])
        if previous:
            if any(previous[k]!=item[k] for k in ("drop_probability","min_quantity","max_quantity")):
                previous.update(expected_units=None,contribution_copper=None,missing="conflicting_rules")
            continue
        units = row["drop_probability"]*row["min_quantity"] if row["min_quantity"]==row["max_quantity"] else None
        price = row["vendor_sell_copper"]
        if asks is not None:
            price, basis, ask = asks.unit(row["item_id"], price)
            item.update(unit_value_copper=price, price_basis=basis, ask_status=ask["ask_status"])
        item.update(expected_units=units, contribution_copper=units*price if None not in (units,price) else None,
                    missing="stack_distribution" if units is None else "vendor_price" if price is None else None)
        items[row["item_id"]] = item
    records = sorted(items.values(),key=lambda r:(r["contribution_copper"] is None,-(r["contribution_copper"] or 0),r["item_id"]))
    contributions = [r["contribution_copper"] for r in records if r["contribution_copper"] is not None]
    subtotal = (coin or 0)+sum(contributions) if coin is not None or contributions else None
    result["missing"].extend(sorted({r["missing"] for r in records if r["missing"]}))
    result["missing"].append("The retained schema supplies no complete-table declaration.")
    vendor = contributions
    if asks is not None:
        vendor = [r["contribution_copper"] for r in records
                  if r["contribution_copper"] is not None and r["price_basis"] == "vendor"]
        asked = [r["contribution_copper"] for r in records
                 if r["contribution_copper"] is not None and r["price_basis"] != "vendor"]
        result["expected_ask_copper"] = sum(asked) if asked else None
        result["ask_priced_outcome_count"] = len(asked)
        result["thin_supply_outcome_count"] = sum(r["price_basis"] == "vendor" and r["ask_status"] == "thin_supply"
                                                  for r in records)
    return {**result,"expected_coin_copper":coin,"expected_vendor_copper":sum(vendor) if vendor else None,
        "known_subtotal_copper":subtotal,"valuation_status":"partial" if subtotal is not None else "unavailable",
        "records":records[offset:offset+limit],"total":len(records),
        "next_offset":offset+limit if offset+limit<len(records) else None}


def ranking(c,roster_sql,args,build,minimum,include_unvalued,limit,offset,asks=None):
    rules = templates(c,build)
    hits = []
    missing = 0
    drops_key = "top_drops" if asks is not None else "top_vendor_drops"
    for row in c.execute("WITH "+roster_sql+" SELECT * FROM roster",args).fetchall():
        npc = row["npc_id"]
        value = detail(c,npc,build,rules.get(npc),3,0,asks) if npc in rules else None
        subtotal = value["known_subtotal_copper"] if value else None
        if subtotal is None:
            missing += 1
            if minimum or not include_unvalued:
                continue
        elif subtotal<minimum:
            continue
        hits.append({**dict(row),"known_subtotal_copper":subtotal,
            "valuation_status":"partial" if subtotal is not None else "unavailable",
            drops_key:value["records"] if value else [],"missing":value["missing"] if value else [MISSING],
            **({k:value.get(k) or 0 for k in ("ask_priced_outcome_count","thin_supply_outcome_count")}
               if asks is not None else {})})
    hits.sort(key=lambda r:(r["known_subtotal_copper"] is None,-(r["known_subtotal_copper"] or 0),r["npc_id"]))
    page = hits[offset:offset+limit]
    coverage = {"without_forever_value_in_scope":missing}
    if asks is not None:
        coverage.update(ask_priced_drops=sum(h["ask_priced_outcome_count"] for h in hits),
                        thin_supply_drops_at_vendor=sum(h["thin_supply_outcome_count"] for h in hits))
    for hit in page:
        name = c.execute("""SELECT w.name FROM world_entity_facts w JOIN research_datasets d ON d.id=w.dataset_id
            WHERE d.active=1 AND w.entity_type='npc' AND w.entity_id=? AND w.name IS NOT NULL
            ORDER BY d.id DESC LIMIT 1""",(hit["npc_id"],)).fetchone()
        hit["name"] = name[0] if name else None
    return dict(records=page,total=len(hits),limit=limit,offset=offset,unit_basis=BASIS,loot_scope=BASIS,game_build=build,
        next_offset=offset+limit if offset+limit<len(hits) else None,coverage=coverage)
