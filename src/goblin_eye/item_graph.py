"""Read sourced recipe relationships without treating unknown properties as facts."""
from __future__ import annotations

import json
from typing import Any

from goblin_eye.repository import Database
from goblin_eye.validation import integer, text


RECIPE_SELECT = """SELECT r.*, d.source_version, d.game_build, d.content_phase,
    d.retrieved_at, d.confidence, d.evidence_kind, d.sha256 dataset_sha256,
    d.limitations_json, s.source_key, s.name source_name, s.url source_url
    FROM recipe_facts r JOIN research_datasets d ON d.id=r.dataset_id
    JOIN sources s ON s.id=d.source_id"""


def local_listing_totals(connection, snapshot_id, item_id):
    return dict(connection.execute("""SELECT COUNT(*) listing_count,COALESCE(SUM(quantity),0) listed_units,
        COALESCE(SUM(CASE WHEN buyout_copper>0 THEN quantity ELSE 0 END),0) buyout_units,
        COALESCE(SUM(CASE WHEN buyout_copper=0 THEN 1 ELSE 0 END),0) bid_only_listings,
        MIN(CASE WHEN buyout_copper>0 THEN 1.0*buyout_copper/quantity END) min_unit_buyout_copper
        FROM auction_rows WHERE snapshot_id=? AND item_id=?""", (snapshot_id, item_id)).fetchone())


class ItemGraph:
    def __init__(self, database: Database):
        self.database = database

    def search_items(self, query: str = "", limit: int = 50, offset: int = 0) -> dict[str, Any]:
        integer(limit,"limit",1,100);integer(offset,"offset");text(query,"query",empty=True)
        if not 1 <= limit <= 100 or offset < 0:
            raise ValueError("limit must be 1–100 and offset must be nonnegative")
        # An item may exist in a scan or recipe even before its name is known.
        ids = """
            SELECT item_id FROM item_observations UNION SELECT id FROM items
            UNION SELECT item_id FROM auction_rows
            UNION SELECT item_id FROM character_item_observations
            UNION SELECT a.item_id FROM acquisition_facts a JOIN research_datasets d ON d.id=a.dataset_id WHERE d.active=1
            UNION SELECT item_id FROM item_instance_facts
            UNION SELECT p.item_id FROM item_property_facts p JOIN research_datasets d ON d.id=p.dataset_id WHERE d.active=1
            UNION SELECT w.entity_id FROM world_entity_facts w JOIN research_datasets d ON d.id=w.dataset_id
                WHERE d.active=1 AND w.entity_type='item'
            UNION SELECT item_id FROM price_observations WHERE item_id IS NOT NULL
            UNION SELECT output_item_id FROM recipe_facts r JOIN research_datasets d ON d.id=r.dataset_id
                WHERE d.active=1 AND output_item_id IS NOT NULL
            UNION SELECT rf.item_id FROM reagent_facts rf JOIN recipe_facts r ON r.id=rf.recipe_fact_id
                JOIN research_datasets d ON d.id=r.dataset_id WHERE d.active=1
            UNION SELECT t.item_id FROM recipe_teaching_items t JOIN recipe_facts r ON r.id=t.recipe_fact_id
                JOIN research_datasets d ON d.id=r.dataset_id WHERE d.active=1
        """
        cte = ('WITH ids AS (' + ids + '''), catalog AS (
            SELECT ids.item_id, rn.name FROM ids LEFT JOIN selected_item_names rn
                ON rn.item_id=ids.item_id) ''')
        term = query.strip()
        # Escape LIKE metacharacters: user searches are literal text.
        like = "%" + term.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"
        where = " WHERE (?='' OR name LIKE ? ESCAPE '\\' COLLATE NOCASE OR CAST(item_id AS TEXT)=?)"
        if term:
            # Named results already occur in selected_item_names. Do not union
            # millions of listing/history rows just to search their names.
            # Numeric searches also include an ID that has no name yet.
            numeric_id = int(term) if term.isascii() and term.isdigit() and len(term) <= 18 else None
            if numeric_id is None:
                cte = 'WITH catalog AS (SELECT item_id,name FROM selected_item_names) '
            else:
                cte = 'WITH ids AS (' + ids + '''), catalog AS (
                    SELECT item_id,name FROM selected_item_names
                    UNION ALL SELECT item_id,NULL FROM ids WHERE item_id=''' + str(numeric_id) + '''
                    AND NOT EXISTS(SELECT 1 FROM selected_item_names n WHERE n.item_id=ids.item_id)
                ) '''
        with self.database.transaction() as connection:
            total = connection.execute(cte + "SELECT COUNT(*) FROM catalog" + where, (term, like, term)).fetchone()[0]
            rows = connection.execute(cte + "SELECT * FROM catalog" + where +
                                      " ORDER BY name IS NULL, name COLLATE NOCASE, item_id LIMIT ? OFFSET ?",
                                      (term, like, term, limit, offset)).fetchall()
        return {"items": [dict(row) for row in rows], "total": total, "limit": limit, "offset": offset}

    def recipes(self, item_id: int, relation: str) -> list[dict[str, Any]]:
        filters = {
            "produces": "r.output_item_id=?",
            "consumes": "EXISTS(SELECT 1 FROM reagent_facts rf WHERE rf.recipe_fact_id=r.id AND rf.item_id=?)",
            "teaches": "EXISTS(SELECT 1 FROM recipe_teaching_items t WHERE t.recipe_fact_id=r.id AND t.item_id=?)",
        }
        if relation not in filters:
            raise ValueError("Unknown recipe relationship")
        with self.database.transaction() as connection:
            rows = connection.execute(RECIPE_SELECT + " WHERE d.active=1 AND " + filters[relation] +
                                      " ORDER BY r.profession, r.name, r.spell_id, s.trust_rank", (item_id,)).fetchall()
            return self._expand_many(connection, rows)

    @staticmethod
    def _expand(connection, row) -> dict[str, Any]:
        return ItemGraph._expand_many(connection, [row])[0]

    @staticmethod
    def _expand_many(connection, rows) -> list[dict[str, Any]]:
        # Batch reagent, teaching-item and name lookups. A correlated subquery on
        # selected_item_names re-ranks every candidate name per recipe (~0.4 s each).
        recipes = []
        for row in rows:
            recipe = dict(row)
            recipe["attributes"] = json.loads(recipe.pop("attributes_json"))
            recipe["limitations"] = json.loads(recipe.pop("limitations_json"))
            recipe["reagents"] = []
            recipe["teaching_items"] = []
            recipes.append(recipe)
        by_id: dict[int, list[dict[str, Any]]] = {}
        for recipe in recipes:
            by_id.setdefault(recipe["id"], []).append(recipe)
        ids = list(by_id)
        reagents, item_ids = [], set()
        for start in range(0, len(ids), 500):
            chunk = ids[start:start + 500]
            marks = ",".join("?" * len(chunk))
            for value in connection.execute(f"""SELECT recipe_fact_id, item_id, quantity FROM reagent_facts
                    WHERE recipe_fact_id IN ({marks}) ORDER BY recipe_fact_id, item_id""", chunk):
                reagents.append(value)
                item_ids.add(value["item_id"])
            for value in connection.execute(f"""SELECT recipe_fact_id, item_id, raw_reference FROM recipe_teaching_items
                    WHERE recipe_fact_id IN ({marks}) ORDER BY recipe_fact_id, item_id""", chunk):
                for recipe in by_id[value["recipe_fact_id"]]:
                    recipe["teaching_items"].append({"item_id": value["item_id"], "raw_reference": value["raw_reference"]})
        names: dict[int, str] = {}
        ordered = sorted(item_ids)
        for start in range(0, len(ordered), 500):
            chunk = ordered[start:start + 500]
            names.update((value[0], value[1]) for value in connection.execute(
                f"SELECT item_id, name FROM selected_item_names WHERE item_id IN ({','.join('?' * len(chunk))})", chunk))
        for value in reagents:
            for recipe in by_id[value["recipe_fact_id"]]:
                recipe["reagents"].append({"item_id": value["item_id"], "quantity": value["quantity"],
                                           "name": names.get(value["item_id"])})
        return recipes

    def recipe(self, fact_id: int, snapshot_id=None) -> dict[str, Any] | None:
        integer(fact_id,"fact_id",1)
        with self.database.transaction() as connection:
            row = connection.execute(RECIPE_SELECT + " WHERE r.id=?", (fact_id,)).fetchone()
            if row is None:
                return None
            result = self._expand(connection, row)
            result["active"] = bool(connection.execute("SELECT active FROM research_datasets WHERE id=?",
                                                       (row["dataset_id"],)).fetchone()[0])
            alternatives = connection.execute(RECIPE_SELECT + " WHERE d.active=1 AND r.spell_id=? AND r.id<>?",
                                             (row["spell_id"], fact_id)).fetchall()
            result["other_source_assertions"] = self._expand_many(connection, alternatives)
        result['learning_plan']=self._learning_plan(result,snapshot_id)
        return result

    def _learning_plan(self, recipe, snapshot_id):
        from goblin_eye.research_queries import ResearchQueries
        assertions=[recipe,*recipe['other_source_assertions']]
        skills=[{'fact_id':r['id'],'skill_required':r['skill_required'],'source_key':r['source_key'],
            'game_build':r['game_build'],'basis':r['attributes'].get('required_skill_basis',r['attributes'].get('status','source assertion'))}
            for r in assertions if r['skill_required'] is not None]
        patterns=sorted({t['item_id'] for r in assertions for t in r['teaching_items']})
        sources=[]
        for item in patterns:
            page=ResearchQueries(self.database).acquisition(item_id=item,limit=5)
            records=[]
            for r in page['records']:
                v={k:r.get(k) for k in ('id','method','entity_type','entity_id','entity_name','evidence_basis','source_key','game_build','raw_reference')}
                v['requirements']={k:r.get('entity_attributes',{}).get(k) for k in ('min_level','max_level','rank','dungeon_key','friendly_to')}
                records.append(v)
            sources.append({'item_id':item,'status':'sourced_associations' if page['total'] else 'not_recorded',
                'records':records,'total':page['total'],'next_offset':len(records) if page['total']>len(records) else None,
                'follow_up':f'get_item_acquisition(item_id={item}, limit=10, offset=next_offset); get_acquisition_evidence(fact_id) for full provenance'})
        trainer=any(r['attributes'].get('obtainability_basis')=='trainer_source_claim' or r['attributes'].get('tr')==1 for r in assertions)
        plan={'profession':recipe['profession'],'skill_assertions':skills,
            'skill_conflict':len({r['skill_required'] for r in skills})>1,
            'learning_method':'pattern' if patterns else 'trainer_source_claim' if trainer else 'unknown',
            'pattern_sources':sources,'trainer_location_status':'not_recorded',
            'reagent_follow_up':[{'item_id':r['item_id'],'quantity':r['quantity'],
                'instruction':'Read item research for produces recipes and acquisition. Verify output quantities and source requirements before calculating raw-material totals.'} for r in recipe['reagents']],
            'interpretation':'Pattern source associations retain Classic/Forever labels, not guaranteed current drops. No teaching item does not prove a trainer recipe. A profession skill conflict is unresolved until current-client or build-matched evidence resolves it. Crafter availability must be checked; no Auction House purchases assumed.'}
        if snapshot_id is not None:
            integer(snapshot_id,'snapshot_id',1)
            with self.database.transaction() as c:
                row=c.execute('SELECT name,payload_json,captured_at FROM character_snapshots WHERE id=?',(snapshot_id,)).fetchone()
            if not row: raise ValueError('Character snapshot not found')
            char=json.loads(row['payload_json']).get('character',{})
            skill=char.get('profs',{}).get(recipe['profession'])
            learned = (char.get('recipes') or {}).get(recipe['profession'], {})
            name = recipe['name']
            # Alts Forever records lowercase recipe names and can store difficulty 0.
            known = name is not None and (name in learned or name.lower() in learned)
            plan['character']={'name':row['name'],'captured_at':row['captured_at'],'skill':skill,
                'learned_recipe_status':'recorded_known' if known else 'not_recorded',
                'crafter_status':'recorded_profession' if skill is not None else 'needs_other_crafter_or_unrecorded_profession',
                # A recorded bag or bank without the item holds none of it at capture.
                'inventory_materials':[{'item_id':r['item_id'],'required':r['quantity'],
                    'bag_quantity':char['bags'].get(str(r['item_id']),0) if isinstance(char.get('bags'),dict) else None,
                    'bank_quantity':char['bank'].get(str(r['item_id']),0) if isinstance(char.get('bank'),dict) else None}
                    for r in recipe['reagents']],
                'inventory_basis':'Counts at capture. 0 means absent from the recorded bags or bank; null means that location was not recorded.'}
        return plan

    def datasets(self) -> list[dict[str, Any]]:
        with self.database.transaction() as connection:
            rows = connection.execute("""SELECT d.*, s.source_key, s.name source_name,
                (SELECT COUNT(*) FROM recipe_facts r WHERE r.dataset_id=d.id) recipe_count,
                (SELECT COUNT(*) FROM acquisition_facts a WHERE a.dataset_id=d.id) acquisition_count,
                (SELECT COUNT(*) FROM world_entity_facts w WHERE w.dataset_id=d.id) world_entity_count
                FROM research_datasets d JOIN sources s ON s.id=d.source_id
                ORDER BY d.active DESC, d.retrieved_at DESC""").fetchall()
        results = []
        for row in rows:
            value = dict(row)
            value["manifest"] = json.loads(value.pop("manifest_json"))
            value["limitations"] = json.loads(value.pop("limitations_json"))
            results.append(value)
        return results

    def dataset_page(self,limit=10,offset=0,active=None):
        integer(limit,'limit',1,100); integer(offset,'offset')
        if active is not None and type(active) is not bool: raise ValueError('active must be boolean')
        where=' WHERE d.active=?' if active is not None else ''
        args=[int(active)] if active is not None else []
        with self.database.transaction() as c:
            total=c.execute('SELECT count(*) FROM research_datasets d'+where,args).fetchone()[0]
            rows=c.execute('''SELECT d.id,d.dataset_key,d.sha256,d.source_version,d.game_build,
                d.content_phase,d.retrieved_at,d.confidence,d.evidence_kind,d.active,d.limitations_json,
                s.source_key,s.name source_name,s.url source_url,
                (SELECT count(*) FROM recipe_facts r WHERE r.dataset_id=d.id) recipe_count,
                (SELECT count(*) FROM world_entity_facts w WHERE w.dataset_id=d.id) world_entity_count,
                (SELECT count(*) FROM acquisition_facts a WHERE a.dataset_id=d.id) acquisition_count,
                (SELECT count(*) FROM item_property_facts p WHERE p.dataset_id=d.id) item_property_count,
                (SELECT count(*) FROM enchant_facts e WHERE e.dataset_id=d.id) enchant_count
                FROM research_datasets d JOIN sources s ON s.id=d.source_id'''+where+
                ' ORDER BY d.active DESC,d.retrieved_at DESC,d.id DESC LIMIT ? OFFSET ?',(*args,limit,offset)).fetchall()
        records=[]
        for row in rows:
            value=dict(row);value['limitations']=json.loads(value.pop('limitations_json'));records.append(value)
        return dict(records=records,total=total,limit=limit,offset=offset,
            interpretation='Dataset summary; file manifests are omitted. Inspect cached source documents for original files. Counts are source coverage, not independent verification.')

    def acquisition(self, item_id: int, limit: int = 50, offset: int = 0, **filters) -> dict[str, Any]:
        from goblin_eye.research_queries import ResearchQueries
        integer(item_id, "item_id", 1)
        return ResearchQueries(self.database).acquisition(item_id=item_id, limit=limit, offset=offset, **filters)

    def world_entity(self, entity_type: str, entity_id: int, limit: int = 50, offset: int = 0) -> dict[str, Any]:
        if entity_type not in ("npc", "object", "quest", "item") or entity_id <= 0 or not 1 <= limit <= 500 or offset < 0:
            raise ValueError("Use npc/object/quest/item, positive entity ID, limit 1–500 and nonnegative offset")
        with self.database.transaction() as connection:
            from .mob_profiles import combat
            profile_fields = {"mob_profile":combat(connection,entity_id,ability_limit=3)} if entity_type=="npc" else {}
            facts = connection.execute("""SELECT w.*, d.source_version,d.retrieved_at,d.game_build,d.confidence,
                d.evidence_kind,d.sha256 dataset_sha256,d.limitations_json,s.source_key,s.url source_url
                FROM forever_world_facts w JOIN research_datasets d ON d.id=w.dataset_id JOIN sources s ON s.id=d.source_id
                WHERE d.active=1 AND w.entity_type=? AND w.entity_id=? ORDER BY s.trust_rank,d.retrieved_at DESC""",
                (entity_type,entity_id)).fetchall()
            total = connection.execute("""SELECT COUNT(*) FROM acquisition_facts a JOIN research_datasets d ON d.id=a.dataset_id
                WHERE d.active=1 AND a.entity_type=? AND a.entity_id=?
                AND (a.entity_type!='npc' OR (a.evidence_basis='forever_community' AND a.method='forever_drop'))""", (entity_type,entity_id)).fetchone()[0]
            rows = connection.execute("""SELECT a.*, COALESCE(w.name,
                (SELECT name FROM selected_item_names n WHERE n.item_id=a.item_id)) item_name,d.source_version,d.retrieved_at,
                d.game_build,d.confidence,s.source_key,s.url source_url,
                CASE WHEN a.evidence_basis='classic_baseline' THEN 'historical' ELSE 'extracted' END evidence_kind
                FROM acquisition_facts a JOIN research_datasets d ON d.id=a.dataset_id JOIN sources s ON s.id=d.source_id
                LEFT JOIN world_entity_facts w ON w.dataset_id=a.dataset_id AND w.entity_type='item' AND w.entity_id=a.item_id
                WHERE d.active=1 AND a.entity_type=? AND a.entity_id=?
                AND (a.entity_type!='npc' OR (a.evidence_basis='forever_community' AND a.method='forever_drop'))
                ORDER BY a.method,a.item_id,a.id LIMIT ? OFFSET ?""",
                (entity_type,entity_id,limit,offset)).fetchall()
        from goblin_eye.research_queries import quality_sql
        items = [dict(row) for row in rows]
        with self.database.transaction() as connection:
            for item in items:
                raw = connection.execute('SELECT ' + quality_sql('?1'), (item['item_id'],)).fetchone()[0]
                item['quality_evidence'] = json.loads(raw) if raw else None
        assertions = []
        for row in facts:
            value = dict(row)
            value["attributes"] = json.loads(value.pop("attributes_json"))
            value["limitations"] = json.loads(value.pop("limitations_json"))
            assertions.append(value)
        return {**profile_fields,"entity_type":entity_type,"entity_id":entity_id,"assertions":assertions,
                "items":items,"total":total,"limit":limit,"offset":offset,
                "complete_loot_table":False,
                "interpretation":"Reverse lookup of an item-source index. Missing drops, quantities and omitted associations prevent a complete per-kill valuation."}

    def listing_markets(self, item_id: int) -> list[dict[str, Any]]:
        with self.database.transaction() as connection:
            return [dict(row) for row in connection.execute("""SELECT m.market_key,m.name,MAX(sn.captured_at) latest_scan_at
                FROM markets m JOIN snapshots sn ON sn.market_id=m.id
                WHERE EXISTS(SELECT 1 FROM auction_rows a WHERE a.snapshot_id=sn.id AND a.item_id=?)
                GROUP BY m.id ORDER BY latest_scan_at DESC""",(item_id,))]

    def market_depth(self,item_id:int,market_key:str,limit:int=50,offset:int=0,snapshot_id:int|None=None) -> dict[str,Any]:
        integer(item_id,"item_id",1);integer(limit,"limit",1,500);integer(offset,"offset");text(market_key,"market_key")
        if snapshot_id is not None: integer(snapshot_id,"snapshot_id",1)
        if item_id <= 0 or not market_key or not 1 <= limit <= 500 or offset < 0:
            raise ValueError("Positive item ID, explicit market key, limit 1–500 and nonnegative offset required")
        from goblin_eye.market_scans import MIN_ASK_LISTINGS, pricing_scan
        with self.database.transaction() as connection:
            # Without a snapshot_id, use the newest scan that is not suspected of being cut off.
            snapshot, selection, _ = pricing_scan(connection, market_key, snapshot_id)
            if snapshot is None:
                return {"item_id":item_id,"market_key":market_key,"snapshot":None,"data_available":False,
                        "listings":[],"total":0,"limit":limit,"offset":offset}
            params = (snapshot["id"],item_id)
            totals = local_listing_totals(connection, *params)
            totals["buyout_listings"] = totals["listing_count"] - totals["bid_only_listings"]
            rows = connection.execute("""SELECT ordinal,item_id,quantity,buyout_copper,bid_copper,time_left_code,
                CASE WHEN buyout_copper>0 THEN 1.0*buyout_copper/quantity END unit_buyout_copper
                FROM auction_rows WHERE snapshot_id=? AND item_id=?
                ORDER BY buyout_copper=0,1.0*buyout_copper/quantity,ordinal LIMIT ? OFFSET ?""",(*params,limit,offset)).fetchall()
            stacks = [dict(row) for row in connection.execute("""SELECT quantity stack_size,COUNT(*) listing_count,
                SUM(quantity) listed_units,MIN(CASE WHEN buyout_copper>0 THEN buyout_copper END) min_stack_buyout_copper
                FROM auction_rows WHERE snapshot_id=? AND item_id=? GROUP BY quantity ORDER BY quantity""",params)]
        result = {"item_id":item_id,"market_key":market_key,"data_available":True,"snapshot":dict(snapshot),
                "scan_selection":selection,
                "total":totals["listing_count"],"totals":totals,"limit":limit,"offset":offset,
                "listings":[dict(row) for row in rows],"stack_distribution":stacks,
                "limitations":["Snapshot of listed supply, not sales or liquidity.",
                    "Zero buyout means bid-only; it is not a free item.",
                    "The addon's completeness claim is not verified. snapshot.coverage compares this scan's size with "
                    "neighbouring scans; without snapshot_id the newest scan that is not suspected_partial is used.",
                    "Gear variants and persistent auction identifiers are absent; compare base item IDs cautiously."]}
        if 0 < totals["buyout_listings"] < MIN_ASK_LISTINGS:
            result["price_note"] = (f"Only {totals['buyout_listings']} priced listing(s) in this scan. The cheapest ask "
                                    "does not establish a market price; compare older scans with get_scan_history.")
        return result
