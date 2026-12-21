from copy import deepcopy
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from goblin_eye.config import Settings
from goblin_eye.history import record_capture
from goblin_eye.ingestion.ahledger_local import LocalAHLedgerAdapter
from goblin_eye.ingestion.loot_catalogs import DropTablesAdapter, EverlookCatalogAdapter
from goblin_eye.mcp_server import McpServer
from goblin_eye.repository import Database
from goblin_eye.services import ResearchService, initialize_database


BUILD = "1.60.1.71091"
NPC_ID = 262397
ITEM_ID = 3814
ROSTER_ONLY = 999777
COMMODITY = 999778


class MobValuationTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.database = Database(self.root / "valuation.db")
        initialize_database(self.database)
        self.service = ResearchService(self.database, Settings())
        self.mcp = McpServer(self.service)

    def write(self, name, document):
        path = self.root / name
        path.write_text(json.dumps(document), encoding="utf-8")
        return path

    def catalog(self, table, records):
        return self.write(table + ".json", {
            "table": table, "data": records, "build": BUILD, "source": "Synthetic regression fixture",
        })

    def shared(self, *, kills=5, copper=100):
        return self.write("shared.json", {
            "license": "CC-BY-SA-4.0", "attribution": "Synthetic regression fixture",
            "built": 1795733818, "imports": [], "mobs": {
                str(NPC_ID): {"name": "Brinescale Skirmisher", "minLevel": 36, "maxLevel": 38,
                              "maps": {"1434": 5}, "from": {"fixture": 5}, "buckets": {
                    "1": {"kills": kills, "lootable": 3, "opened": 2,
                          "money": {"copper": copper, "drops": 1 if copper else 0},
                          "items": {str(ITEM_ID): {"drops": 2, "qty": 3},
                                    str(COMMODITY): {"drops": 1, "qty": 2}}},
                }},
            },
        })

    def import_vendor_catalog(self):
        adapter = EverlookCatalogAdapter()
        return adapter.import_file(self.database, self.catalog("items", [
            {"id": ITEM_ID, "name": "Double Mail Shoulderpads", "sell": 1891, "stack": 1,
             "binds": "none", "category": "Armor", "quality": "poor",
             "url": f"https://everlookdb.com/item/{ITEM_ID}/double-mail-shoulderpads"},
            {"id": COMMODITY, "name": "Fixture Reagent", "sell": 20, "stack": 20,
             "binds": "none", "category": "Reagent", "quality": "common",
             "url": f"https://everlookdb.com/item/{COMMODITY}/fixture-reagent"},
        ]))

    def test_table_default_with_only_encounter_evidence(self):
        DropTablesAdapter().import_file(self.database, self.shared())
        self.import_vendor_catalog()
        result = self.mcp._call("get_mob_valuation", {"npc_id": NPC_ID})
        self.assertTrue(result["indexed"])
        self.assertIsNone(result["known_subtotal_copper"])
        self.assertNotIn("community_estimate", result)
        self.assertTrue(result["missing"])
        self.assertEqual(self.mcp._call("search_mob_valuations", {})["total"], 0)
        self.assertEqual(self.mcp._call("search_mob_profiles", {"min_level":36})["total"], 0)
        self.assertEqual(self.mcp._call("search_mob_profiles", {"query":"Brinescale"})["total"], 1)

    def test_forever_table_detail_and_ranking_use_the_same_build(self):
        self.import_vendor_catalog()
        EverlookCatalogAdapter().import_file(self.database,self.catalog("npcs",[{
            "id":NPC_ID,"name":"Fixture","level":37,"maxlevel":37,"evidence":"game",
            "url":f"https://everlookdb.com/npc/{NPC_ID}/fixture"}]))
        with self.database.write_transaction() as c:
            source = c.execute("""INSERT INTO sources(source_key,name,source_type,trust_rank)
                VALUES ('fixture-table','Fixture','official_publication',1) RETURNING id""").fetchone()[0]
            c.execute("""INSERT INTO mobs(id,name,min_level,max_level,classification,expected_coin_copper,
                source_id,retrieved_at,game_build,content_phase,confidence,evidence_kind,raw_reference)
                VALUES (?,'Fixture',37,37,'normal',10,?,'fixture',?,'Forever',1,'extracted','fixture:mob')""",
                (NPC_ID,source,BUILD))
            c.execute("""INSERT INTO items(id,name,quality,item_class,stack_size,source_id,retrieved_at,confidence,evidence_kind)
                VALUES (?,'Fixture item','common','Armor',1,?,'fixture',1,'extracted')""",(ITEM_ID,source))
            c.execute("""INSERT INTO loot_entries VALUES (?,?,0.5,2,2,?,'fixture',?,'Forever',1,'extracted','fixture:loot')""",
                (NPC_ID,ITEM_ID,source,BUILD))
        value = self.mcp._call("get_mob_valuation",{"npc_id":NPC_ID})
        self.assertEqual(value["unit_basis"],"forever_tables")
        self.assertEqual(value["known_subtotal_copper"],1901)
        self.assertEqual(self.mcp._call("search_mob_valuations",{})["records"][0]["known_subtotal_copper"],1901)
        self.assertIsNone(self.mcp._call("get_mob_valuation",{"npc_id":NPC_ID,"loot_build":"other"})["known_subtotal_copper"])
        DropTablesAdapter().import_file(self.database,self.shared())
        ranked = self.mcp._call("search_killable_mob_values",{})
        self.assertEqual(ranked["coverage"]["table_priced"],1)
        self.assertEqual(ranked["coverage"]["sample_priced"],0)
        self.assertEqual(ranked["records"][0]["known_subtotal_copper"],1901)
        self.assertEqual(self.mcp._call("get_mob_valuation",{"npc_id":NPC_ID,"unit_basis":"forever_per_kill"})["known_subtotal_copper"],1901)

    def test_killable_ranking_keeps_unpriced_corpses_and_unconfirmed_ids_distinct(self):
        self.import_vendor_catalog()
        source = json.loads(self.shared().read_text())
        opened_only = deepcopy(source["mobs"][str(NPC_ID)])
        opened_only["buckets"]["1"]["kills"] = 3
        source["mobs"][str(NPC_ID+1)] = opened_only
        DropTablesAdapter().import_file(self.database,self.write("two.json",source))
        EverlookCatalogAdapter().import_file(self.database,self.catalog("npcs",[{
            "id":ROSTER_ONLY,"name":"Catalog only","url":f"https://everlookdb.com/npc/{ROSTER_ONLY}/catalog"}]))
        page = self.mcp._call("search_killable_mob_values",{"limit":1})
        self.assertEqual(page["total"],2)
        self.assertEqual(page["next_offset"],1)
        self.assertEqual(page["coverage"]["killability_unconfirmed"],1)
        self.assertEqual(page["coverage"]["opened_corpse_only"],1)
        self.assertEqual(page["records"][0]["valuation_source"],"published_forever_sample")
        self.assertEqual(page["records"][0]["known_subtotal_copper"],1743.9)
        other = self.mcp._call("search_killable_mob_values",{"offset":1})["records"][0]
        self.assertIsNone(other["known_subtotal_copper"])
        self.assertEqual(other["available_unit_basis"],"per_opened_corpse")
        detail = self.mcp._call("get_mob_valuation",{"npc_id":NPC_ID+1,"unit_basis":"forever_per_kill"})
        self.assertIsNone(detail["known_subtotal_copper"])
        self.assertGreater(detail["per_opened_corpse_subtotal_copper"],0)
        self.assertEqual(self.mcp._call("search_killable_mob_values",{"farm_scope":"catalog"})["total"],3)
        self.assertEqual(self.mcp._call("search_killable_mob_values",{"min_value_copper":2000})["total"],0)
        with self.database.write_transaction() as c:
            c.execute("UPDATE sources SET source_type='local' WHERE source_key='drop-tables-shared'")
        self.assertEqual(self.mcp._call("search_killable_mob_values",{})["total"],0)

    def test_vendor_regressions_quantity_and_pages(self):
        path = self.shared()
        adapter = DropTablesAdapter()
        self.assertEqual(adapter.import_file(self.database, path).records, 1)
        self.assertEqual(adapter.import_file(self.database, path).records, 0)
        self.import_vendor_catalog()
        legacy = self.mcp._call("get_world_entity", {"entity_type": "npc", "entity_id": NPC_ID})
        self.assertEqual(legacy["total"], 0)
        item = self.mcp._call("get_item_research", {"item_id": ITEM_ID})
        self.assertEqual(item["vendor_sell_copper"], 1891)
        self.assertEqual(item["vendor_price_evidence"]["game_build"], BUILD)
        value = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": NPC_ID, "limit": 1})
        self.assertEqual(value["unit_basis"], "provider_modeled_per_kill")
        self.assertEqual(value["expected_coin_copper"], 30)
        self.assertEqual(value["known_subtotal_copper"], 1743.9)
        self.assertEqual(value["records"][0]["expected_units"], 0.9)
        self.assertEqual(value["next_offset"], 1)
        self.assertFalse(value["complete_loot_table"])

    def test_roster_unknown_coin_and_scope(self):
        DropTablesAdapter().import_file(self.database, self.shared(kills=3, copper=0))
        EverlookCatalogAdapter().import_file(self.database, self.catalog("npcs", [{
            "id": ROSTER_ONLY, "name": "Catalog Only", "level": 38, "maxlevel": 38,
            "classification": "normal", "kind": "creature", "zone": "Stranglethorn Vale",
            "url": f"https://everlookdb.com/npc/{ROSTER_ONLY}/catalog-only",
        }]))
        roster = self.mcp._call("search_world_entities", {"query": str(ROSTER_ONLY)})
        self.assertEqual(roster["total"], 1)
        index_only = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": ROSTER_ONLY})
        self.assertTrue(index_only["indexed"])
        self.assertIsNone(index_only["known_subtotal_copper"])
        self.assertEqual(index_only["loot_scope"], "published_forever_datasets")
        self.assertEqual(index_only["valuation_status"], "unavailable")
        browse = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", "max_level": 42, "include_unvalued": True})
        self.assertEqual({row["npc_id"] for row in browse["records"]}, {NPC_ID, ROSTER_ONLY})
        self.assertTrue(all(row["known_subtotal_copper"] is None for row in browse["records"]))
        value = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": NPC_ID})
        self.assertEqual(value["unit_basis"], "per_opened_corpse")
        self.assertEqual(value["corpse_sample"]["reported_coin_copper"], 0)
        self.assertIsNone(value["expected_coin_copper"])
        self.assertEqual(value["unpriced_outcome_count"], 2)
        scoped = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": NPC_ID, "difficulty": "heroic"})
        self.assertTrue(scoped["indexed"])
        self.assertIsNone(scoped["corpse_sample"])
        coverage = self.mcp._call("get_mob_valuation_coverage", {"catalog_build": BUILD,"include_comparison":True})
        self.assertEqual(coverage["indexed_npcs"], 1)
        self.assertEqual(coverage["npcs_with_coin_evidence"], 0)

    def test_requires_explicit_ask_and_never_uses_variant_or_wrong_source(self):
        DropTablesAdapter().import_file(self.database, self.shared())
        self.import_vendor_catalog()
        with self.database.write_transaction() as c:
            source_id = c.execute("""INSERT INTO sources(source_key,name,source_type,trust_rank)
                VALUES ('ahledger','Public','community',3) RETURNING id""").fetchone()[0]
            market_key = "forever.pvp.horde.us"
            market_id = c.execute("""INSERT INTO markets(market_key,name,region,ruleset,faction,is_verified,
                source_id,retrieved_at,confidence,evidence_kind)
                VALUES (?,?,'us','pvp','horde',0,?, '2026-11-26T00:00:00Z',0.7,'extracted')
                RETURNING id""", (market_key, market_key, source_id)).fetchone()[0]
            points = [{"item_key": key, "item_id": item_id, "observed_date": "2026-11-26",
                       "minimum_copper": amount, "available_quantity": 10}
                      for key, item_id, amount in ((str(ITEM_ID), ITEM_ID, 8000),
                      (str(COMMODITY), COMMODITY, 300), (f"{COMMODITY}:variant", COMMODITY, 990))]
            record_capture(c, source_id, market_id, "fixture", "2026-11-26T00:00:00Z",
                           "2026-11-26T00:00:00Z", "source_table", points)
        with self.assertRaisesRegex(ValueError, "both ask_market and ask_source"):
            self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": NPC_ID, "ask_market": market_key})
        result = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": NPC_ID, "ask_market": market_key,
                                                    "ask_source": "ahledger"})
        gear, reagent = result["records"]
        self.assertEqual(gear["disposition"], "vendor")
        self.assertEqual(reagent["disposition"], "gross_auction_ask")
        self.assertEqual(reagent["unit_value_copper"], 300)
        self.assertEqual(reagent["price_evidence"]["market_key"], market_key)
        self.assertEqual(reagent["price_evidence"]["observed_date"], "2026-11-26")

    def test_local_ahledger_asks_use_latest_saved_scan_unit_buyouts(self):
        DropTablesAdapter().import_file(self.database, self.shared())
        self.import_vendor_catalog()
        adapter = LocalAHLedgerAdapter()
        path = self.root / "AHledger.lua"

        def import_scan(timestamp, rows):
            scan = {"realm": "Fixture Realm", "faction": "Horde", "region": "us", "addon": "0.15.1",
                    "build": BUILD, "ts": timestamp, "full": True, "count": len(rows),
                    "data": ";".join(rows)}
            fields = ",".join(f"[{json.dumps(key)}]={json.dumps(value)}" for key, value in scan.items())
            path.write_text('AHledgerDB = {\n["version"] = 2,\n["scans"] = {{' + fields + '}}\n}', encoding="utf-8")
            self.assertEqual(adapter.import_file(self.database, path).snapshots, 1)

        import_scan(1795733800, [f"{COMMODITY}:1:22:0:1"])
        import_scan(1795733818, [f"{COMMODITY}:2:60:0:1", f"{COMMODITY}:4:116:0:1", f"{COMMODITY}:3:93:0:1",
                                 f"{COMMODITY}:1:0:1:1", f"{ITEM_ID}:1:10000:0:1"])
        arguments = {"unit_basis": "community", "npc_id": NPC_ID, "ask_market": "wow-forever", "ask_source": "local-ahledger"}
        value = self.mcp._call("get_mob_valuation", arguments)
        depth = self.mcp._call("get_market_depth", {"item_id": COMMODITY, "market_key": "wow-forever", "limit": 1})
        gear, reagent = value["records"]
        self.assertEqual(gear["disposition"], "vendor")
        self.assertEqual(reagent["disposition"], "gross_auction_ask")
        self.assertEqual(reagent["unit_value_copper"], 29)
        self.assertEqual(reagent["unit_value_copper"], depth["totals"]["min_unit_buyout_copper"])
        quote = reagent["price_evidence"]
        self.assertEqual(quote["snapshot_id"], depth["snapshot"]["id"])
        self.assertEqual(quote["observed_at"], depth["snapshot"]["captured_at"])
        self.assertEqual(quote["source_key"], "local-ahledger")
        self.assertEqual(quote["available_quantity"], 9)
        self.assertEqual(quote["ask_basis"], "cheapest_listing")
        self.assertEqual(quote["bid_only_listings"], 1)
        self.assertEqual(self.mcp._call("get_price_history", {"item_id": COMMODITY,
            "market_key": "wow-forever", "source_key": "local-ahledger"})["total"], 0)

        # No priced listing now: the older full-size scan with 3+ listings sets the ask.
        import_scan(1795733900, [f"{COMMODITY}:1:0:1:1"])
        reagent = self.mcp._call("get_mob_valuation", arguments)["records"][1]
        self.assertEqual(reagent["unit_value_copper"], 29)
        self.assertEqual(reagent["price_evidence"]["ask_basis"], "median_of_recent_full_size_scans")
        self.assertEqual(reagent["price_evidence"]["history_samples"][0]["snapshot_id"], quote["snapshot_id"])

    def test_local_ahledger_ask_needs_three_priced_listings(self):
        DropTablesAdapter().import_file(self.database, self.shared())
        self.import_vendor_catalog()
        path = self.root / "AHledger.lua"
        scan = {"realm": "Fixture Realm", "faction": "Horde", "region": "us", "addon": "0.15.1",
                "build": BUILD, "ts": 1795733818, "full": True, "count": 2,
                "data": f"{COMMODITY}:2:600:0:1;{COMMODITY}:1:310:0:1"}
        fields = ",".join(f"[{json.dumps(key)}]={json.dumps(value)}" for key, value in scan.items())
        path.write_text('AHledgerDB = {\n["version"] = 2,\n["scans"] = {{' + fields + '}}\n}', encoding="utf-8")
        LocalAHLedgerAdapter().import_file(self.database, path)
        reagent = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": NPC_ID,
            "ask_market": "wow-forever", "ask_source": "local-ahledger"})["records"][1]
        self.assertEqual(reagent["unit_value_copper"], 20)
        self.assertEqual(reagent["ask_status"], "thin_supply")
        self.assertEqual(reagent["ask_evidence"]["buyout_listings"], 2)
        depth = self.mcp._call("get_market_depth", {"item_id": COMMODITY, "market_key": "wow-forever"})
        self.assertIn("price_note", depth)

    def test_world_ranking_filters_before_pagination_and_matches_detail(self):
        higher = NPC_ID + 1
        above_level_cap = NPC_ID + 2
        opened_only = NPC_ID + 3
        path = self.shared()
        document = json.loads(path.read_text(encoding="utf-8"))
        template = document["mobs"][str(NPC_ID)]
        for npc_id, name, copper, kills in (
            (higher, "Better Vendor Mob", 500, 5),
            (above_level_cap, "Higher-Level Mob", 10000, 5),
            (opened_only, "Opened-Corpse Sample", 10000, 3),
        ):
            mob = deepcopy(template)
            mob["name"] = name
            mob["buckets"]["1"]["money"]["copper"] = copper
            mob["buckets"]["1"]["kills"] = kills
            document["mobs"][str(npc_id)] = mob
        DropTablesAdapter().import_file(self.database, self.write("ranked.json", document))
        self.import_vendor_catalog()
        EverlookCatalogAdapter().import_file(self.database, self.catalog("npcs", [{
            "id": above_level_cap, "name": "Higher-Level Mob", "level": 38, "maxlevel": 43,
            "classification": "normal", "kind": "creature", "zone": "Stranglethorn Vale",
            "url": f"https://everlookdb.com/npc/{above_level_cap}/higher-level-mob",
        }]))

        page = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", "max_level": 42, "limit": 1})
        hit = page["records"][0]
        self.assertEqual(page["total"], 2)
        self.assertEqual(page["next_offset"], 1)
        self.assertEqual(page["coverage"]["opened_corpse_only"], 1)
        self.assertEqual(hit["npc_id"], higher)
        detail = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": higher})
        self.assertEqual(hit["known_subtotal_copper"], detail["known_subtotal_copper"])
        self.assertEqual(hit["top_vendor_drops"][0]["item_id"], ITEM_ID)
        self.assertEqual(hit["reported_kills"], 5)
        self.assertEqual(hit["sampled_corpses"], 2)
        self.assertEqual(hit["reported_coin_events"], 1)
        self.assertEqual(hit["missing_evidence"], [])
        second = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", "max_level": 42, "limit": 1, "offset": 1})
        self.assertEqual(second["records"][0]["npc_id"], NPC_ID)
        bounded = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", "max_level": 42, "min_value_copper": 1800})
        self.assertEqual(bounded["coverage"]["below_minimum"], 1)
        self.assertEqual([row["npc_id"] for row in bounded["records"]], [higher])
        browse = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill",
            "max_level": 42, "include_unvalued": True, "limit": 1, "offset": 2,
        })
        self.assertEqual(browse["total"], 3)
        self.assertEqual(browse["records"][0]["npc_id"], opened_only)
        self.assertEqual(browse["records"][0]["available_unit_basis"], "per_opened_corpse")
        opened = self.mcp._call("search_mob_valuations", {"max_level": 42, "unit_basis": "per_opened_corpse"})
        self.assertEqual(opened["total"], 3)
        self.assertEqual(opened["records"][0]["npc_id"], opened_only)
        self.assertEqual(opened["records"][0]["expected_coin_copper"], 5000)
        world_wide = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", "limit": 1})
        self.assertEqual(world_wide["records"][0]["npc_id"], above_level_cap)

    def test_ranking_calls_out_unknown_coin_and_unpriced_drops(self):
        DropTablesAdapter().import_file(self.database, self.shared(copper=0))
        EverlookCatalogAdapter().import_file(self.database, self.catalog("items", [
            {"id": ITEM_ID, "name": "Vendor Shoulder", "sell": 1891,
             "url": f"https://everlookdb.com/item/{ITEM_ID}/vendor-shoulder"},
        ]))
        hit = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", "limit": 1})["records"][0]
        self.assertIsNone(hit["expected_coin_copper"])
        self.assertEqual(hit["reported_coin_events"], 0)
        self.assertEqual(hit["unpriced_outcome_count"], 1)
        self.assertEqual(len(hit["missing_evidence"]), 2)
        self.assertEqual(hit["known_subtotal_copper"], hit["expected_vendor_copper"])

    def test_local_loot_cannot_enter_published_valuations(self):
        DropTablesAdapter().import_file(self.database, self.shared())
        self.import_vendor_catalog()
        with self.database.write_transaction() as c:
            c.execute("UPDATE sources SET source_type='local' WHERE source_key='drop-tables-shared'")
        valuation = self.mcp._call("get_mob_valuation", {"unit_basis": "community", "npc_id": NPC_ID})
        self.assertTrue(valuation["indexed"])
        self.assertEqual(valuation["valuation_status"], "unavailable")
        self.assertIsNone(valuation["corpse_sample"])
        rank = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", "include_unvalued": True})
        self.assertEqual(rank["total"], 1)
        self.assertIsNone(rank["records"][0]["known_subtotal_copper"])
        coverage = self.mcp._call("get_mob_valuation_coverage", {"include_comparison":True})
        self.assertEqual(coverage["npcs_with_corpse_samples"], 0)
        self.assertNotIn("get_farming_research", {tool["name"] for tool in self.mcp.tools})


if __name__ == "__main__":
    unittest.main()
