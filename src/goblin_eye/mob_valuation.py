"""Value one published loot sample with explicit denominators and prices."""
from fractions import Fraction
from itertools import groupby
import json

from goblin_eye import classic_valuation as classic
from goblin_eye import forever_valuation as forever
from goblin_eye.farm_evidence import coin_check, player_faction as resolve_faction, world_evidence
from goblin_eye.ingestion.loot_catalogs import DROP_TABLES, EVERLOOK
from goblin_eye.market_scans import AskBook
from goblin_eye.research_queries import WORLD_JOIN, world_filters, world_level_sql
from goblin_eye.validation import integer, rate, text


_LOOT_SOURCES = """
    FROM mob_loot_samples l JOIN research_datasets d ON d.id=l.dataset_id
    JOIN sources s ON s.id=d.source_id
"""
_CORPSE_LINKS = "('drop','forever_drop','questie_drop')"
_BASE_STACK_CATEGORIES = ("Consumable", "Reagent", "Trade Goods")
_RANKING_BASES = ("provider_modeled_per_kill", "per_opened_corpse")
_LOOT_SCOPE = "published_forever_datasets"
# The EG Link solo import has a real kill denominator. Other imports can
# synthesize kills=lootable=opened; mixed mob-level lineage is insufficient.
_EQUAL_KILLS = """(l.group_size=1 AND l.reported_kills=l.reported_lootable
    AND json_type(l.lineage_json,'$.eglink')='integer'
    AND NOT EXISTS (SELECT 1 FROM json_each(l.lineage_json) WHERE key!='eglink'))"""


def vendor_price(connection, item_id, catalog_build=None):
    row = connection.execute("""SELECT p.*,s.source_key,d.game_build,d.retrieved_at,d.sha256,
        d.confidence,d.evidence_kind,
        json_extract(d.manifest_json,'$.document_id') document_id
        FROM item_vendor_prices p JOIN research_datasets d ON d.id=p.dataset_id
        JOIN sources s ON s.id=d.source_id WHERE p.item_id=?
        AND ((? IS NULL AND d.active=1) OR d.game_build=?)
        ORDER BY d.active DESC,s.trust_rank,d.retrieved_at DESC,d.id DESC LIMIT 1""",
        (item_id, catalog_build, catalog_build)).fetchone()
    return dict(row) if row else None


def _base_item_ask(connection, item_id, market_key, source_key):
    point = connection.execute("""SELECT p.minimum_copper unit_value_copper,p.item_key,p.observed_date,
        p.available_quantity,h.observed_at,h.retrieved_at,h.granularity,h.game_build,h.economic_period,
        h.id capture_id,h.document_id,m.market_key,s.source_key
        FROM market_price_points p JOIN market_captures h ON h.id=p.capture_id
        JOIN markets m ON m.id=h.market_id JOIN sources s ON s.id=h.source_id
        WHERE p.item_id=? AND p.item_key=? AND m.market_key=? AND s.source_key=?
        AND p.minimum_copper>0 AND (p.available_quantity IS NULL OR p.available_quantity>0)
        ORDER BY COALESCE(h.observed_at,p.observed_date) DESC,h.id DESC LIMIT 1""",
        (item_id, str(item_id), market_key, source_key)).fetchone()
    return dict(point) if point else None


def _vendor_meta(connection, item_ids, catalog_build):
    """vendor_price() for many items: the same source priority, one query per 500 items."""
    meta = {}
    ids = sorted({int(item) for item in item_ids})
    for start in range(0, len(ids), 500):
        chunk = ids[start:start + 500]
        marks = ",".join("?" * len(chunk))
        for row in connection.execute(f"""SELECT item_id,vendor_sell_copper,category,binds,max_stack FROM (
                SELECT p.item_id,p.vendor_sell_copper,p.category,p.binds,p.max_stack,
                row_number() OVER (PARTITION BY p.item_id
                    ORDER BY d.active DESC,s.trust_rank,d.retrieved_at DESC,d.id DESC) priority
                FROM item_vendor_prices p JOIN research_datasets d ON d.id=p.dataset_id
                JOIN sources s ON s.id=d.source_id WHERE p.item_id IN ({marks})
                AND ((? IS NULL AND d.active=1) OR d.game_build=?)) WHERE priority=1""",
                (*chunk, catalog_build, catalog_build)):
            meta[row["item_id"]] = dict(row)
    return meta


def check_ask(ask_market, ask_source):
    if ask_market is not None:
        text(ask_market, "ask_market", 200)
    if (ask_market is None) != (ask_source is None):
        raise ValueError("Specify both ask_market and ask_source to include asking prices")
    if ask_source not in (None, "ahledger", "local-ahledger", "local-auctionator"):
        raise ValueError("Unknown asking price source")
    if ask_source == "ahledger" and not ask_market.startswith("forever."):
        raise ValueError("Public AHledger requires an explicit forever.* market key")
    if ask_source in ("local-ahledger", "local-auctionator") and ask_market != "wow-forever":
        raise ValueError("Local asking prices use the selected wow-forever market")


class AskPricer:
    """Gross listed asks for tradeable stackable drops.

    Gear keeps its vendor price: listings carry base item IDs only, not the
    random-suffix variant a mob dropped. Local AHledger asks come from the
    newest full-size scan and need enough priced listings (see market_scans).
    """

    def __init__(self, connection, market_key, source_key, catalog_build):
        self.connection, self.market_key, self.source_key = connection, market_key, source_key
        self.catalog_build = catalog_build
        self.book = AskBook(connection, market_key) if source_key == "local-ahledger" else None
        self._meta, self._asks = {}, {}

    def _ineligible(self, item_id):
        meta = self._meta.get(item_id)
        if not meta or meta["binds"] not in ("none", "equip", "use"):
            return "tradability_not_established_or_item_bound"
        if meta["category"] not in _BASE_STACK_CATEGORIES or (meta["max_stack"] or 0) < 2:
            return "exact_loot_variant_unavailable"
        return None

    def prepare(self, item_ids):
        ids = {int(item) for item in item_ids if item is not None} - set(self._asks)
        if not ids:
            return
        self._meta.update(_vendor_meta(self.connection, ids, self.catalog_build))
        eligible = [item for item in ids if self._ineligible(item) is None]
        if self.book is not None:
            self.book.prepare(eligible)
        for item in ids:
            reason = self._ineligible(item)
            if reason:
                self._asks[item] = dict(ask_copper=None, ask_status=reason, ask_evidence=None)
                continue
            if self.book is not None:
                quote = self.book.quote(item)
            else:
                quote = _base_item_ask(self.connection, item, self.market_key, self.source_key)
            if quote is None:
                self._asks[item] = dict(ask_copper=None, ask_status="no_matching_dated_quote", ask_evidence=None)
            elif quote["unit_value_copper"] is None:
                status = "thin_supply" if quote["ask_status"] == "thin_supply" else "no_matching_dated_quote"
                self._asks[item] = dict(ask_copper=None, ask_status=status, ask_evidence=quote)
            else:
                self._asks[item] = dict(ask_copper=quote["unit_value_copper"], ask_status="quoted", ask_evidence=quote)

    def ask(self, item_id):
        self.prepare([item_id])
        return self._asks[int(item_id)]

    def unit(self, item_id, vendor_unit):
        """(unit value, basis) for one drop: the ask when it beats the vendor price."""
        ask = self.ask(item_id)
        if ask["ask_copper"] is not None and (vendor_unit is None or ask["ask_copper"] > vendor_unit):
            return ask["ask_copper"], ask["ask_evidence"].get("ask_basis") or "listed_ask", ask
        return vendor_unit, "vendor" if vendor_unit is not None else None, ask

    def summary(self):
        result = dict(ask_market=self.market_key, ask_source=self.source_key,
                      priced_items="Tradeable stackable consumables, reagents and trade goods. Gear and other "
                                   "non-stacking drops keep vendor prices: listings do not identify the dropped variant.",
                      value_rule="A drop uses its ask only when the ask is higher than its vendor price. "
                                 "Asks are gross: no auction cut, deposit or sale is assumed.")
        if self.book is not None:
            result.update(self.book.summary())
        return result


def _price(connection, item_id, catalog_build, pricer=None):
    vendor = vendor_price(connection, item_id, catalog_build)
    price = vendor["vendor_sell_copper"] if vendor else None
    fallback = dict(unit_value_copper=price,
                    disposition="vendor" if price else "no_vendor_value" if price == 0 else "unknown",
                    price_evidence=vendor)
    if pricer is None:
        return fallback
    ask = pricer.ask(item_id)
    if ask["ask_copper"] is None:
        result = {**fallback, "ask_status": ask["ask_status"]}
        if ask["ask_evidence"] is not None:
            result["ask_evidence"] = ask["ask_evidence"]
        return result
    if price is None or ask["ask_copper"] > price:
        return dict(unit_value_copper=ask["ask_copper"], disposition="gross_auction_ask",
                    price_evidence=ask["ask_evidence"], ask_status="quoted")
    return {**fallback, "ask_status": "vendor_at_least_as_high", "ask_evidence": ask["ask_evidence"]}


def _sample(row):
    if row is None:
        return None
    result = dict(row)
    lineage = json.loads(result.pop("lineage_json"))
    manifest = json.loads(result.pop("manifest_json"))
    result["lineage"] = {"contributors": len(lineage), "document_id": manifest["document_id"],
                         "attribution": manifest["attribution"], "license": manifest.get("license"),
                         "upstream_imports": [{k: record[k] for k in ("id", "url", "license") if k in record}
                                              for record in manifest.get("imports", [])]}
    return result


def _corpse_scale(corpse):
    if corpse is None or not corpse["sampled_corpses"]:
        return None, None
    scale = Fraction(1, corpse["sampled_corpses"])
    if corpse["reported_kills"] > corpse["reported_lootable"] or corpse["equal_kills_supported"]:
        return "provider_modeled_per_kill", scale * Fraction(corpse["reported_lootable"], corpse["reported_kills"])
    return "per_opened_corpse", scale


class MobValuation:
    def __init__(self, database):
        self.database = database

    def get(self, npc_id, group_size=1, catalog_build=None, loot_build=None, difficulty=None,
            ask_market=None, ask_source=None, skinning_per_kill=None, limit=20, offset=0, unit_basis=None):
        integer(npc_id, "npc_id", 1)
        integer(group_size, "group_size", 1, 5)
        integer(limit, "limit", 1, 50)
        integer(offset, "offset")
        for key, value in (("catalog_build", catalog_build), ("loot_build", loot_build), ("difficulty", difficulty)):
            if value is not None:
                text(value, key, 64)
        if skinning_per_kill is not None:
            rate(skinning_per_kill, "skinning_per_kill")
        check_ask(ask_market, ask_source)
        with self.database.transaction() as c:
            unit_basis = unit_basis or forever.BASIS
            if unit_basis not in (forever.BASIS, forever.PER_KILL, "community", classic.BASIS):
                raise ValueError("Unknown valuation basis")
            stock = group_size == 1 and not any((loot_build, difficulty, ask_market, skinning_per_kill))
            if unit_basis == classic.BASIS and not stock:
                raise ValueError("Classic baseline uses solo, stock-difficulty corpse loot and vendor prices")
            if unit_basis in (forever.BASIS,forever.PER_KILL) and (group_size!=1 or difficulty or skinning_per_kill):
                raise ValueError("Forever valuation supports solo corpse coin, with vendor prices or listed asks")
            if unit_basis in (forever.BASIS,forever.PER_KILL) and catalog_build and loot_build and catalog_build!=loot_build:
                raise ValueError("Forever loot and catalog prices must use the same build")
            dataset = classic.revision(c)
            faction = resolve_faction(c)
            from .mob_profiles import combat
            profile = combat(c,npc_id,catalog_build,ability_limit=3,include_classic=unit_basis in ("community",classic.BASIS))
            world, _ = world_evidence(c, faction, npc_id,cluster_radius=2)
            context = dict(mob_profile=profile, farm_evidence=world.get(npc_id), player_faction=faction)
            if unit_basis != "community":
                if unit_basis in (forever.BASIS,forever.PER_KILL):
                    build = forever.world_build(c,loot_build or catalog_build)
                    template = forever.templates(c,build,npc_id).get(npc_id)
                    pricer = AskPricer(c,ask_market,ask_source,build) if ask_market else None
                    table = forever.detail(c,npc_id,build,template,limit,offset,asks=pricer)
                    if template:
                        table.update(name=template["name"],indexed=True)
                    if pricer is not None:
                        context["ask_pricing"] = pricer.summary()
                    if unit_basis==forever.PER_KILL and table["known_subtotal_copper"] is None:
                        sample = self._value(c,npc_id,1,build,loot_build,None,ask_market,ask_source,None,limit,offset,
                                             sample_source=DROP_TABLES)
                        if sample["unit_basis"]=="provider_modeled_per_kill" and sample["known_subtotal_copper"] is not None:
                            return {**sample,**context,"loot_scope":forever.PER_KILL,"valuation_source":"published_forever_sample",
                                    "price_build":build,"table_missing":table["missing"]}
                        table["sample_basis"]=sample["unit_basis"]
                        table["corpse_sample"]=sample["corpse_sample"]
                        if sample["unit_basis"]=="per_opened_corpse":
                            table["per_opened_corpse_subtotal_copper"]=sample["known_subtotal_copper"]
                            table["missing"].append("The sample has only an opened-corpse denominator.")
                        else:
                            table["missing"].extend(sample["missing"])
                else:
                    table = classic.detail(c, npc_id, dataset, catalog_build, limit, offset)
                names = profile["catalog_assertions"]
                return {**table, **context, "npc_id":npc_id, "indexed":table.get("indexed",profile["indexed"]),
                        "name":table.get("name") or next((r["name"] for r in names if r["name"]),None), "roster_evidence":names,
                        "valuation_source":table["unit_basis"] if table["known_subtotal_copper"] is not None else None,
                        "loot_scope":unit_basis, "complete_loot_table":False, "limit":limit, "offset":offset,
                        "coin_status":"not_reported" if table["expected_coin_copper"] is None else unit_basis}
            sample = self._value(c, npc_id, group_size, catalog_build, loot_build, difficulty, ask_market,
                                 ask_source, skinning_per_kill, limit, offset)
            table = classic.detail(c, npc_id, dataset, catalog_build, limit, offset)
            summaries = ("unit_basis", "valuation_status", "expected_coin_copper", "known_subtotal_copper",
                         "unpriced_outcome_count", "min_coin_copper", "max_coin_copper", "missing", "source")
            extra = {"classic_baseline_table": {k:table[k] for k in summaries if k in table},
                     "community_estimate": {k:sample[k] for k in summaries if k in sample}}
            a, b = table["known_subtotal_copper"], sample["known_subtotal_copper"]
            comparison = stock and sample["unit_basis"] == "provider_modeled_per_kill" and None not in (a,b)
            extra["comparison"] = dict(comparable=bool(comparison), threshold_factor=2,
                differs_by_factor_two=(a != b and max(a,b) >= 2*min(a,b)) if comparison else None,
                basis="Solo coin plus known vendor contributions. Missing prices and outcomes can affect the difference.")
            extra["guide_one_unit_scenario"] = classic.guide_estimate(c, npc_id, catalog_build)
            extra["coin_check"] = coin_check(sample, table)
            return {**sample, **extra, **context}

    def _value(self, c, npc_id, group_size, catalog_build, loot_build, difficulty, ask_market,
               ask_source, skinning_per_kill, limit, offset, sample_source=None):
        names = c.execute("""SELECT w.name,w.raw_reference,d.game_build,d.retrieved_at,s.source_key
            FROM world_entity_facts w JOIN research_datasets d ON d.id=w.dataset_id
            JOIN sources s ON s.id=d.source_id WHERE w.entity_type='npc' AND w.entity_id=?
            AND ((? IS NULL AND d.active=1) OR d.game_build=?) ORDER BY w.name IS NULL,
            s.trust_rank,d.retrieved_at DESC,d.id DESC LIMIT 5""", (npc_id, catalog_build, catalog_build)).fetchall()
        samples = c.execute(f"""SELECT l.*,{_EQUAL_KILLS} equal_kills_supported,d.game_build,d.source_version,d.retrieved_at,d.sha256,
            d.confidence,d.evidence_kind,
            d.manifest_json,s.source_key,s.url source_url""" + _LOOT_SOURCES + """
            WHERE l.npc_id=? AND l.difficulty=COALESCE(?,'unknown')
            AND s.source_type='community' AND (? IS NULL OR s.source_key=?)
            AND ((? IS NULL AND d.active=1) OR d.game_build=?)
            ORDER BY d.active DESC,s.trust_rank,d.retrieved_at DESC,d.id DESC,l.group_size""",
            (npc_id, difficulty, sample_source, sample_source, loot_build, loot_build)).fetchall()
        corpse = next((row for row in samples if row["method"] == "drop" and row["group_size"] == group_size), None)
        skin = next((row for row in samples if row["method"] == "skinning"
                     and (corpse is None or row["dataset_id"] == corpse["dataset_id"])), None)
        indexed = bool(names or samples) or bool(c.execute("""SELECT 1 FROM world_entity_facts w
            JOIN research_datasets d ON d.id=w.dataset_id
            WHERE w.entity_type='npc' AND w.entity_id=? AND d.active=1 LIMIT 1""", (npc_id,)).fetchone())
        result = dict(npc_id=npc_id, name=names[0]["name"] if names else None,
                      indexed=indexed, roster_evidence=[dict(row) for row in names],
                      requested_catalog_build=catalog_build, requested_loot_build=loot_build,
                      requested_difficulty=difficulty, group_size=group_size,
                      available_group_sizes=sorted({row["group_size"] for row in samples if row["method"] == "drop"}),
                      corpse_sample=_sample(corpse), skinning_sample=_sample(skin),
                      skinning_per_kill=skinning_per_kill, ask_market=ask_market, ask_source=ask_source,
                      loot_scope=_LOOT_SCOPE, complete_loot_table=False, limit=limit, offset=offset)
        missing = []
        scales = {}
        basis, scale = _corpse_scale(corpse)
        coin = None
        if scale is not None:
            scales[corpse["id"]] = scale
            if corpse["coin_drops"]:
                coin = corpse["reported_coin_copper"] * scale
        if corpse is None:
            missing.append("The published Forever loot datasets have no matching record for this NPC, group size, build or difficulty.")
        elif not corpse["sampled_corpses"]:
            missing.append("The provider recorded no opened corpses for this sample.")
        if coin is None:
            missing.append("Coin value is unknown. Zero published coin does not establish a measured zero.")
        if skinning_per_kill:
            if not skin:
                missing.append("No skinning sample for the requested build or difficulty.")
            elif basis == "per_opened_corpse":
                missing.append("Skinning per kill cannot be combined with corpse value per opened corpse.")
            else:
                basis = basis or "scenario_per_kill"
                scales[skin["id"]] = Fraction(str(skinning_per_kill)) / skin["sampled_corpses"]

        outcomes = []
        if scales:
            slots = ",".join("?" for _ in scales)
            outcomes = c.execute("""SELECT o.*,l.method,l.sampled_corpses,
                (SELECT name FROM selected_item_names n WHERE n.item_id=o.item_id) name
                FROM mob_loot_items o JOIN mob_loot_samples l ON l.id=o.sample_id
                WHERE o.sample_id IN (""" + slots + ") ORDER BY l.method,o.item_id", tuple(scales)).fetchall()
        pricer = AskPricer(c, ask_market, ask_source, catalog_build) if ask_market and outcomes else None
        if pricer is not None:
            pricer.prepare(row["item_id"] for row in outcomes)
            result["ask_pricing"] = pricer.summary()
        prices = {item_id: _price(c, item_id, catalog_build, pricer)
                  for item_id in {row["item_id"] for row in outcomes}}
        subtotal = coin
        rows = []
        for outcome in outcomes:
            units = outcome["quantity"] * scales[outcome["sample_id"]]
            price = prices[outcome["item_id"]]
            value = price["unit_value_copper"]
            contribution = units * value if value is not None else None
            if contribution is not None:
                subtotal = (subtotal or Fraction(0)) + contribution
            rows.append({**dict(outcome), **price, "expected_units": float(units),
                         "contribution_copper": float(contribution) if contribution is not None else None})
        unpriced = sum(row["contribution_copper"] is None for row in rows)
        if unpriced:
            missing.append(f"{unpriced} sampled item outcomes lack a usable price.")
        if not rows:
            missing.append("No eligible sampled item outcomes are available for this scenario.")
        links = c.execute("""SELECT a.evidence_basis,count(DISTINCT a.item_id) item_ids
            FROM acquisition_facts a JOIN research_datasets d ON d.id=a.dataset_id
            WHERE a.entity_type='npc' AND a.entity_id=? AND d.active=1
            AND a.method IN """ + _CORPSE_LINKS + """ GROUP BY a.evidence_basis""", (npc_id,)).fetchall()
        result.update(
            unit_basis=basis, expected_coin_copper=float(coin) if coin is not None else None,
            coin_status=("published_positive_total" if coin is not None else
                         "published_zero_coverage_unknown" if corpse and corpse["reported_coin_copper"] == 0
                         else "not_reported"),
            known_subtotal_copper=float(subtotal) if subtotal is not None else None,
            valuation_status="estimated" if subtotal is not None else "unavailable",
            unpriced_outcome_count=unpriced, records=rows[offset:offset+limit], total=len(rows),
            next_offset=offset+limit if offset+limit < len(rows) else None,
            acquisition_link_counts=[dict(row) for row in links], missing=missing,
            limitations=[
                "Per kill uses published lootable/kills × quantity/opened. The provider scales counts and models missing data.",
                "Where the sample lacks an observable empty-corpse rate, the subtotal is per opened corpse.",
                "The shared corpus has mixed builds and no difficulty split. Quest-item, pickpocket and container-content values are unavailable.",
                "Skinning requires an explicit eligible skins-per-kill input. Skill and perks must be checked independently.",
                "Auction asks use dated base stack-item quotes for one market and source. They are gross quotes with no sale or fee assumptions. "
                "Local scan asks come from the newest full-size scan and need enough priced listings; see ask_pricing.",
            ])
        return result

    def ranked(self, min_level=None, max_level=None, zone=None, rank=None, creature_type=None,
               group_size=1, min_value_copper=0, limit=20, offset=0,
               unit_basis=None, include_unvalued=None, loot_build=None, farm_scope="auto", player_faction=None,
               min_spawn_points=0, min_cluster_points=0, cluster_radius=None, ask_market=None, ask_source=None):
        """Join the indexed world to a comparable basis in the published loot datasets."""
        check_ask(ask_market, ask_source)
        integer(group_size, "group_size", 1, 5)
        integer(min_value_copper, "min_value_copper")
        integer(min_spawn_points, "min_spawn_points")
        integer(min_cluster_points, "min_cluster_points")
        if min_cluster_points and cluster_radius is None:
            cluster_radius = 2
        integer(limit, "limit", 1, 50)
        integer(offset, "offset")
        if farm_scope not in ("auto", "located", "catalog"):
            raise ValueError("Unknown farm_scope")
        if unit_basis not in (None, forever.BASIS, forever.PER_KILL, classic.BASIS, *_RANKING_BASES):
            raise ValueError("Unknown mob ranking unit basis")
        combined = unit_basis == forever.PER_KILL
        if combined and group_size != 1:
            raise ValueError("The combined Forever ranking uses solo kills")
        if include_unvalued is None:
            include_unvalued = combined
        if type(include_unvalued) is not bool:
            raise ValueError("include_unvalued must be boolean")
        if loot_build is not None:
            text(loot_build, "loot_build", 64)
        if min_level is not None:
            integer(min_level, "min_level", 1)
        if max_level is not None:
            integer(max_level, "max_level", 1)
        if min_level is not None and max_level is not None and min_level > max_level:
            raise ValueError("min_level must not exceed max_level")
        clauses, args = world_filters(entity_type="npc", zone=zone, rank=rank, database=self.database)
        unit_basis = unit_basis or forever.BASIS
        if unit_basis == classic.BASIS and ask_market is not None:
            raise ValueError("The Classic baseline ranking uses vendor prices only; asks apply to Forever and sample rankings")
        facts = {forever.BASIS:"forever_world_facts",forever.PER_KILL:"forever_world_facts",
                 classic.BASIS:"table_world_facts"}.get(unit_basis,"world_entity_facts")
        if creature_type is not None:
            text(creature_type, "creature_type", 64)
            clauses.append(f"""EXISTS(SELECT 1 FROM {facts} t
                JOIN research_datasets td ON td.id=t.dataset_id
                WHERE t.entity_type='npc' AND t.entity_id=w.entity_id AND td.active=1
                AND json_extract(t.attributes_json,'$.creature_type')=? COLLATE NOCASE)""")
            args.append(creature_type.strip())
        low, high = world_level_sql("min_level"), world_level_sql("max_level")
        with self.database.transaction() as c:
            build = forever.world_build(c,loot_build) if combined else None
            rules = forever.templates(c,build) if combined else {}
            roster_sql = f"""indexed AS (
                SELECT DISTINCT w.entity_id npc_id {WORLD_JOIN.replace('world_entity_facts',facts)} WHERE {' AND '.join(clauses)}
            ), all_roster AS (
                SELECT i.npc_id,MIN({low}) min_level,MAX({high}) max_level
                FROM indexed i JOIN {facts} w ON w.entity_type='npc' AND w.entity_id=i.npc_id
                JOIN research_datasets d ON d.id=w.dataset_id WHERE d.active=1
                GROUP BY i.npc_id
                HAVING (? IS NULL OR MIN({low})>=?) AND (? IS NULL OR MAX({high})<=?)
            )"""
            scope_args = (*args, min_level, min_level, max_level, max_level)
            if rules and not any((zone,rank is not None,creature_type)):
                # A published template may arrive before an NPC catalog update.
                extras = [[r["id"],r["min_level"],r["max_level"]] for r in rules.values()
                          if (min_level is None or r["min_level"]>=min_level)
                          and (max_level is None or r["max_level"]<=max_level)]
                roster_sql = roster_sql.replace("all_roster AS (","catalog_roster AS (") + """,
                    all_roster AS (SELECT * FROM catalog_roster UNION ALL
                    SELECT value->>0,value->>1,value->>2 FROM json_each(?)
                    WHERE value->>0 NOT IN (SELECT npc_id FROM indexed))"""
                scope_args += (json.dumps(extras),)
            faction = resolve_faction(c, player_faction)
            candidates_in_scope = {r[0] for r in c.execute("WITH " + roster_sql + " SELECT npc_id FROM all_roster", scope_args)}
            world, location_dataset = world_evidence(c, faction, zone=zone,cluster_radius=cluster_radius,
                                                     candidate_ids=candidates_in_scope)
            located = farm_scope == "located" or (not combined and farm_scope == "auto" and location_dataset is not None)
            farm = dict(farm_scope="located" if located else "catalog", player_faction=faction,
                        faction_basis="request_override" if player_faction is not None else "local_market_profile",
                        location_dataset_id=location_dataset, min_spawn_points=min_spawn_points,
                        excluded_friendly=0, excluded_without_coordinates=0, excluded_below_min_spawn_points=0,
                        min_cluster_points=min_cluster_points, cluster_radius_map_pct=cluster_radius, excluded_below_min_cluster_points=0)
            if located or min_spawn_points or min_cluster_points:
                allowed = []
                for npc in candidates_in_scope:
                    info = world.get(npc, {})
                    if located and info.get("friendly_for_player"):
                        farm["excluded_friendly"] += 1
                    elif not info.get("coordinate_count"):
                        farm["excluded_without_coordinates"] += 1
                    elif info["coordinate_count"] < min_spawn_points:
                        farm["excluded_below_min_spawn_points"] += 1
                    elif min_cluster_points and info["tightest_cluster"]["unique_points"] < min_cluster_points:
                        farm["excluded_below_min_cluster_points"] += 1
                    else:
                        allowed.append(npc)
                farm["indexed_before_farm_filter"] = len(candidates_in_scope)
                roster_sql += """, roster AS (SELECT * FROM all_roster
                    WHERE npc_id IN (SELECT value FROM json_each(?)))"""
                scope_args += (json.dumps(allowed),)
            else:
                roster_sql += ", roster AS (SELECT * FROM all_roster)"
            if unit_basis==forever.BASIS:
                if group_size!=1:
                    raise ValueError("Forever table ranking supports solo corpse values only")
                table_build = forever.world_build(c,loot_build)
                pricer = AskPricer(c,ask_market,ask_source,table_build) if ask_market else None
                result = forever.ranking(c,roster_sql,scope_args,table_build,
                                         min_value_copper,include_unvalued,limit,offset,asks=pricer)
                if pricer is not None:
                    farm["ask_pricing"] = pricer.summary()
                for hit in result["records"]:
                    hit["farm_evidence"] = world.get(hit["npc_id"])
                if not result.get("total") and not forever.templates(c,table_build):
                    # No published Forever loot tables for this build: say so
                    # rather than presenting an empty ranking as "no good mobs".
                    result["empty_basis"] = {
                        "reason": f"No Forever loot tables are published for build {table_build}.",
                        "alternatives": [
                            {"unit_basis": forever.PER_KILL, "basis": "published Forever community samples, per kill"},
                            {"unit_basis": classic.BASIS, "basis": "pinned Classic loot tables (baseline, not Forever)"}],
                        "follow_up": "search_mob_valuations(unit_basis=<alternative>, same filters)"}
                return {**result,**farm,"group_size":group_size,"min_level":min_level,"max_level":max_level,
                        "zone":zone,"rank":rank,"creature_type":creature_type}
            dataset = classic.revision(c)
            if unit_basis == classic.BASIS:
                if group_size != 1 or loot_build is not None:
                    raise ValueError("Classic ranking uses the pinned solo Classic loot snapshot")
                result = classic.ranking(c, roster_sql, scope_args, dataset, min_value_copper, include_unvalued, limit, offset)
                for hit in result["records"]:
                    hit["farm_evidence"] = world.get(hit["npc_id"])
                return {**result, **farm, "group_size": group_size, "loot_scope": classic.BASIS, "min_level": min_level,
                        "max_level": max_level, "zone": zone, "rank": rank, "creature_type": creature_type}
            rows = c.execute(f"""WITH {roster_sql}, corpse AS (
                SELECT l.*,{_EQUAL_KILLS} equal_kills_supported,s.source_key,d.source_version,d.game_build,
                    row_number() OVER (PARTITION BY l.npc_id
                        ORDER BY (l.sampled_corpses>0) DESC,s.trust_rank,d.retrieved_at DESC,d.id DESC) priority
                {_LOOT_SOURCES} JOIN roster r ON r.npc_id=l.npc_id
                WHERE d.active=1 AND l.method='drop' AND l.group_size=? AND l.difficulty='unknown'
                    AND s.source_type='community' AND (? IS NULL OR s.source_key=?) AND (? IS NULL OR d.game_build=?)
            )
            SELECT r.*,l.source_key,l.source_version,l.game_build,l.equal_kills_supported,
                l.reported_kills,l.reported_lootable,l.sampled_corpses,l.reported_coin_copper,l.coin_drops,
                o.item_id,o.quantity
            FROM roster r LEFT JOIN corpse l ON l.npc_id=r.npc_id AND l.priority=1
            LEFT JOIN mob_loot_items o ON o.sample_id=l.id AND l.sampled_corpses>0
            ORDER BY r.npc_id,o.item_id""",
                (*scope_args, group_size, DROP_TABLES if combined else None, DROP_TABLES, loot_build, loot_build)).fetchall()
            pricer = AskPricer(c,ask_market,ask_source,build) if ask_market else None
            if pricer is not None:
                farm["ask_pricing"] = pricer.summary()
            if combined:
                farm["farm_scope"] = "combat_evidence" if farm_scope=="auto" else farm_scope
                candidates, scope_counts = self._combined_candidates(c,rows,world,rules,build,
                    min_value_copper,include_unvalued,farm_scope,loot_build,pricer)
            else:
                candidates, scope_counts = self._ranked_candidates(
                    c, rows, min_value_copper, unit_basis, include_unvalued and min_value_copper == 0, pricer=pricer)
            candidates.sort(key=lambda hit: (hit["known_subtotal_copper"] is None,
                                             -(hit["known_subtotal_copper"] or 0), hit["npc_id"]))
            page = candidates[offset:offset+limit]
            for hit in page:
                hit["farm_evidence"] = world.get(hit["npc_id"])
                name = c.execute("""SELECT w.name""" + WORLD_JOIN + """
                    WHERE w.entity_type='npc' AND w.entity_id=? AND w.name IS NOT NULL AND d.active=1
                    ORDER BY s.trust_rank,d.retrieved_at DESC,d.id DESC LIMIT 1""", (hit["npc_id"],)).fetchone()
                hit["name"] = name["name"] if name else rules.get(hit["npc_id"],{}).get("name")
                if hit["known_subtotal_copper"] is not None:
                    hit["known_subtotal_copper"] = float(hit["known_subtotal_copper"])
                for drop in hit.get("top_drops", hit.get("top_vendor_drops", [])):
                    item = c.execute("SELECT name FROM selected_item_names WHERE item_id=?", (drop["item_id"],)).fetchone()
                    drop["name"] = item["name"] if item else None
        total = len(candidates)
        return dict(**farm, records=page, total=total, limit=limit, offset=offset,
                    next_offset=offset+limit if offset+limit < total else None,
                    unit_basis=unit_basis, group_size=group_size, loot_scope=forever.PER_KILL if combined else _LOOT_SCOPE,
                    include_unvalued=include_unvalued, loot_build=loot_build,
                    min_level=min_level, max_level=max_level, zone=zone, rank=rank, creature_type=creature_type,
                    min_value_copper=min_value_copper, coverage=scope_counts,
                    interpretation=("Solo Forever coin plus known " + ("vendor or listed-ask" if pricer else "vendor") +
                    " proceeds. A sourced table subtotal takes priority; "
                    "otherwise the published sample must support a per-kill denominator. Mixed-build samples may differ "
                    "from current rules. Static hostility identifies candidates only. Catalog scope also lists unconfirmed NPCs."
                    if combined else "Ranks the known coin and " + ("vendor or listed-ask" if pricer else "vendor") +
                    " subtotal on the selected basis across "
                    "the indexed bestiary. Level bounds use the widest active NPC level range. "
                    "Only published Forever loot feeds provide valuation inputs. Unknown values may be included "
                    "after estimated values when no positive minimum is applied. Reported kills and corpse "
                    "counts describe the published feed. Loot samples can span builds. " +
                    ("Asks follow ask_pricing; gear keeps vendor prices. " if pricer else
                     "Pass ask_market and ask_source to rank by listed asks. ") +
                    "Extra gathering is outside this ranking. Use get_mob_valuation for item contributions."))

    def _combined_candidates(self,c,rows,world,rules,build,minimum,include_unvalued,farm_scope,loot_build,pricer=None):
        reported = {r[0] for r in c.execute("""SELECT DISTINCT l.npc_id FROM mob_loot_samples l
            JOIN research_datasets d ON d.id=l.dataset_id JOIN sources s ON s.id=d.source_id
            WHERE d.active=1 AND s.source_key=? AND s.source_type='community'
              AND (l.reported_kills>0 OR l.sampled_corpses>0) AND (? IS NULL OR d.game_build=?)""",
            (DROP_TABLES,loot_build,loot_build))}
        # CROSS JOIN starts from the few active datasets. Starting from the
        # entity index would read every superseded dataset's rows (~10 s).
        linked = {r[0] for r in c.execute("""SELECT DISTINCT a.entity_id FROM research_datasets d
            CROSS JOIN acquisition_facts a ON a.dataset_id=d.id WHERE d.active=1 AND a.entity_type='npc'
            AND a.method='forever_drop' AND a.evidence_basis='forever_community'""")}
        candidates, _ = self._ranked_candidates(c,rows,0,"provider_modeled_per_kill",True,build,pricer)
        coverage = dict(indexed_in_scope=len(candidates),reported_kill_or_corpse=0,table_rule=0,
                        catalog_combat_candidate=0,killability_unconfirmed=0,table_priced=0,sample_priced=0,
                        unpriced=0,opened_corpse_only=0,below_minimum=0)
        selected = []
        for hit in candidates:
            npc = hit["npc_id"]
            mask = (world.get(npc) or {}).get("enemy_group_mask") or 0
            if npc in reported:
                evidence = "reported_kill_or_corpse"
            elif npc in rules:
                evidence = "table_rule"
            elif npc in linked or mask & 7:
                evidence = "catalog_combat_candidate"
            else:
                evidence = "killability_unconfirmed"
            coverage[evidence] += 1
            if evidence=="killability_unconfirmed" and farm_scope!="catalog":
                continue
            hit["killability_evidence"] = evidence
            table = forever.detail(c,npc,build,rules[npc],3,0,asks=pricer) if npc in rules else None
            if table and table["known_subtotal_copper"] is not None:
                hit = dict(npc_id=npc,min_level=hit["min_level"],max_level=hit["max_level"],
                           killability_evidence=evidence,valuation_source=forever.BASIS,
                           **{("top_drops" if pricer else "top_vendor_drops"):table.pop("records")},
                           **{k:table[k] for k in
                           ("expected_coin_copper","expected_vendor_copper","expected_ask_copper","known_subtotal_copper",
                            "ask_priced_outcome_count","thin_supply_outcome_count",
                            "valuation_status","game_build","source","missing") if k in table})
                coverage["table_priced"] += 1
            elif hit["known_subtotal_copper"] is not None:
                hit.update(valuation_source="published_forever_sample",price_build=build,
                           unit_basis="provider_modeled_per_kill")
                coverage["sample_priced"] += 1
            else:
                hit["valuation_source"] = None
                coverage["unpriced"] += 1
                if hit["available_unit_basis"]=="per_opened_corpse":
                    coverage["opened_corpse_only"] += 1
                if not include_unvalued or minimum:
                    continue
            if hit["known_subtotal_copper"] is not None and hit["known_subtotal_copper"] < minimum:
                coverage["below_minimum"] += 1
            else:
                selected.append(hit)
        if pricer is not None:
            coverage.update(ask_priced_drops=sum(h.get("ask_priced_outcome_count") or 0 for h in selected),
                            thin_supply_drops_at_vendor=sum(h.get("thin_supply_outcome_count") or 0 for h in selected))
        return selected,coverage

    @staticmethod
    def _ranked_candidates(c, rows, min_value_copper, unit_basis, include_unvalued, price_build=None, pricer=None):
        prices = {r["item_id"]:r for r in c.execute("WITH "+classic.PRICES+" SELECT * FROM prices",
                                                    {"build":price_build})}
        if pricer is not None:
            pricer.prepare(row["item_id"] for row in rows if row["item_id"] is not None)
        drops_key = "top_drops" if pricer is not None else "top_vendor_drops"
        ranked = []
        counts = dict(indexed_scope=0, missing_corpse_sample=0, opened_corpse_only=0,
                      unknown_value=0, above_or_equal_minimum=0, below_minimum=0, unvalued_included=0)
        if pricer is not None:
            counts.update(ask_priced_drops=0, thin_supply_drops_at_vendor=0)
        for npc_id, group in groupby(rows, key=lambda row: row["npc_id"]):
            counts["indexed_scope"] += 1
            outcomes = list(group)
            sample = outcomes[0]
            basis, scale = _corpse_scale(sample)
            reason = None
            if basis is None:
                counts["missing_corpse_sample"] += 1
                reason = "The published Forever loot datasets lack an opened-corpse record for this scope."
            elif unit_basis == "provider_modeled_per_kill" and basis == "per_opened_corpse":
                counts["opened_corpse_only"] += 1
                reason = "The published record has an estimate per opened corpse only."
            if reason:
                if include_unvalued:
                    ranked.append(MobValuation._unvalued(sample, basis, reason, drops_key))
                    counts["unvalued_included"] += 1
                continue
            if unit_basis == "per_opened_corpse":
                scale = Fraction(1, sample["sampled_corpses"])
            coin = sample["reported_coin_copper"] * scale if sample["coin_drops"] else None
            drops = []
            unpriced = 0
            thin = 0
            for outcome in outcomes:
                item_id = outcome["item_id"]
                if item_id is None:
                    continue
                price = prices.get(item_id)
                vendor_unit = price["vendor_sell_copper"] if price else None
                unit, price_basis = vendor_unit, "vendor"
                if pricer is not None:
                    unit, price_basis, ask = pricer.unit(item_id, vendor_unit)
                    if price_basis == "vendor" and ask["ask_status"] == "thin_supply":
                        thin += 1
                if unit is None:
                    unpriced += 1
                    continue
                units = outcome["quantity"] * scale
                drops.append((units * unit, item_id, units, unit, price_basis, vendor_unit))
            if not drops and coin is None:
                counts["unknown_value"] += 1
                if include_unvalued:
                    ranked.append(MobValuation._unvalued(
                        sample, basis, "Published loot has no usable coin or vendor-price evidence.", drops_key,
                    ))
                    counts["unvalued_included"] += 1
                continue
            vendor = sum((drop[0] for drop in drops if drop[4] == "vendor"), Fraction(0))
            asked = sum((drop[0] for drop in drops if drop[4] != "vendor"), Fraction(0))
            subtotal = (coin or Fraction(0)) + vendor + asked
            if subtotal < min_value_copper:
                counts["below_minimum"] += 1
                continue
            counts["above_or_equal_minimum"] += 1
            drops.sort(key=lambda drop: (-drop[0], drop[1]))
            missing = []
            if coin is None:
                missing.append("Raw coin was not established by this sample.")
            if unpriced:
                missing.append(f"{unpriced} sampled item outcomes lack a vendor price.")
            if not drops and not unpriced:
                missing.append("No item quantities were reported for this sample.")
            if thin:
                missing.append(f"{thin} listed drop(s) had too few priced listings to use their ask; vendor price used.")
            hit = dict(npc_id=npc_id, min_level=sample["min_level"], max_level=sample["max_level"],
                       known_subtotal_copper=subtotal,
                       valuation_status="estimated",
                       expected_coin_copper=float(coin) if coin is not None else None,
                       expected_vendor_copper=float(vendor) if drops else None,
                       unpriced_outcome_count=unpriced, priced_outcome_count=len(drops),
                       missing_evidence=missing, reported_coin_events=sample["coin_drops"],
                       reported_kills=sample["reported_kills"], reported_lootable=sample["reported_lootable"],
                       sampled_corpses=sample["sampled_corpses"],
                       source_key=sample["source_key"], source_version=sample["source_version"],
                       game_build=sample["game_build"])
            if pricer is None:
                hit["top_vendor_drops"] = [dict(item_id=item_id, expected_units=float(units),
                                                vendor_sell_copper=unit, contribution_copper=float(amount))
                                           for amount, item_id, units, unit, _, _ in drops[:3] if amount > 0]
            else:
                asked_count = sum(drop[4] != "vendor" for drop in drops)
                counts["ask_priced_drops"] += asked_count
                counts["thin_supply_drops_at_vendor"] += thin
                hit.update(expected_ask_copper=float(asked) if asked_count else None,
                           ask_priced_outcome_count=asked_count, thin_supply_outcome_count=thin,
                           top_drops=[dict(item_id=item_id, expected_units=float(units), unit_value_copper=unit,
                                           price_basis=price_basis, vendor_sell_copper=vendor_unit,
                                           contribution_copper=float(amount))
                                      for amount, item_id, units, unit, price_basis, vendor_unit in drops[:3] if amount > 0])
            ranked.append(hit)
        return ranked, counts

    @staticmethod
    def _unvalued(sample, available_basis, reason, drops_key="top_vendor_drops"):
        return {**dict(npc_id=sample["npc_id"], min_level=sample["min_level"], max_level=sample["max_level"],
                       known_subtotal_copper=None, expected_coin_copper=None, expected_vendor_copper=None,
                       valuation_status="unavailable", available_unit_basis=available_basis,
                       source_key=sample["source_key"], game_build=sample["game_build"],
                       sampled_corpses=sample["sampled_corpses"], missing_evidence=[reason]), drops_key: []}

    def coverage(self, catalog_build=None, include_comparison=False):
        if catalog_build is not None:
            text(catalog_build, "catalog_build", 64)
        with self.database.transaction() as c:
            build = forever.world_build(c,catalog_build)
            rules = forever.templates(c,build)
            valued = sum(forever.detail(c,npc,build,row,1,0)["known_subtotal_copper"] is not None
                         for npc,row in rules.items())
            strict = dict(default_valuation_basis=forever.BASIS,loot_scope=forever.BASIS,
                forever_table_coverage={"game_build":build,"sourced_mob_rows":len(rules),"with_known_subtotal":valued})
            if not include_comparison:
                return strict
            # CROSS JOINs start from datasets so superseded rows are never read.
            counts = c.execute(f"""WITH roster AS (
                SELECT DISTINCT w.entity_id npc_id FROM research_datasets d
                CROSS JOIN world_entity_facts w ON d.id=w.dataset_id WHERE w.entity_type='npc'
                AND ((? IS NULL AND d.active=1) OR d.game_build=?)
            ), combat AS (
                SELECT a.entity_id npc_id FROM research_datasets d CROSS JOIN acquisition_facts a ON a.dataset_id=d.id
                WHERE d.active=1 AND a.entity_type='npc' AND a.method IN ('drop','forever_drop','skinning')
                UNION SELECT l.npc_id FROM mob_loot_samples l JOIN research_datasets d ON d.id=l.dataset_id
                JOIN sources s ON s.id=d.source_id WHERE d.active=1 AND s.source_type='community'
            ), corpse AS (
                SELECT l.id,l.npc_id,l.coin_drops,(l.reported_kills>l.reported_lootable OR {_EQUAL_KILLS}) kill_basis
                FROM mob_loot_samples l JOIN research_datasets d ON d.id=l.dataset_id
                JOIN sources s ON s.id=d.source_id AND s.source_type='community'
                WHERE l.method='drop' AND d.active=1 AND l.sampled_corpses>0
            ), outcomes AS (
                SELECT l.npc_id,o.item_id,EXISTS(
                    SELECT 1 FROM item_vendor_prices p JOIN research_datasets d ON d.id=p.dataset_id
                    WHERE p.item_id=o.item_id AND p.vendor_sell_copper IS NOT NULL
                    AND ((? IS NULL AND d.active=1) OR d.game_build=?)
                ) priced FROM corpse l JOIN mob_loot_items o ON o.sample_id=l.id
            )
            SELECT (SELECT count(*) FROM roster) indexed_npcs,
                (SELECT count(*) FROM roster r JOIN combat c USING(npc_id)) npcs_with_combat_evidence,
                (SELECT count(DISTINCT npc_id) FROM roster r JOIN corpse l USING(npc_id)) npcs_with_corpse_samples,
                (SELECT count(DISTINCT npc_id) FROM roster r JOIN corpse l USING(npc_id) WHERE l.coin_drops>0) npcs_with_coin_evidence,
                (SELECT count(DISTINCT npc_id) FROM roster r JOIN corpse l USING(npc_id) WHERE l.kill_basis) npcs_with_modeled_kill_basis,
                (SELECT count(DISTINCT npc_id) FROM roster r JOIN outcomes o USING(npc_id)) npcs_with_item_quantities,
                (SELECT count(DISTINCT npc_id) FROM roster r JOIN outcomes o USING(npc_id) WHERE o.priced) npcs_with_vendor_prices,
                (SELECT count(*) FROM (SELECT npc_id FROM roster r JOIN outcomes o USING(npc_id)
                    GROUP BY npc_id HAVING min(o.priced)=1)) npcs_with_all_sampled_items_vendor_priced""",
                (catalog_build, catalog_build, catalog_build, catalog_build)).fetchone()
            builds = c.execute("""SELECT d.game_build FROM research_datasets d
                JOIN sources s ON s.id=d.source_id WHERE s.source_key=? AND d.dataset_key='npcs'
                AND d.game_build IS NOT NULL GROUP BY d.game_build ORDER BY max(d.id) DESC LIMIT 50""",
                (EVERLOOK,)).fetchall()
            baseline = classic.coverage(c, catalog_build)
        return {**strict, **dict(counts), **baseline, "catalog_build": catalog_build, "catalog_builds": [row[0] for row in builds],
                "sample_audit_scope": _LOOT_SCOPE,
                "scope": "Unique indexed NPC IDs across the game catalogs. Combat evidence includes indexed loot associations and published datasets. "
                         "A selected build scopes the roster and catalog prices; shared loot is mixed-build evidence. "
                         "All sampled items priced does not establish complete loot or sale evidence."}
