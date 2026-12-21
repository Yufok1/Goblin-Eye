"""Cut-off auction scans, thin listings, listed-price farm rankings and pending imports."""
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from goblin_eye.config import Settings
from goblin_eye.ingestion.ahledger_local import LocalAHLedgerAdapter
from goblin_eye.ingestion.loot_catalogs import DropTablesAdapter, EverlookCatalogAdapter
from goblin_eye.ingestion.questiedb import parse_area_labels
from goblin_eye.mcp_server import McpServer
from goblin_eye.repository import Database
from goblin_eye.services import ResearchService, initialize_database

BUILD = "1.60.1.71091"
NPC_ID = 262397
SILK, JUICE, RARE, GEAR, FILLER = 990001, 990002, 990003, 990004, 990009
ASKS = {"ask_market": "wow-forever", "ask_source": "local-ahledger"}


def listings(item, units_prices):
    """AHledger rows: one stack per (stack size, unit buyout copper)."""
    return [f"{item}:{size}:{size * unit}:0:3" for size, unit in units_prices]


def scan(ts, rows, size):
    rows = rows + [f"{FILLER}:1:5000:0:3"] * (size - len(rows))
    return {"realm": "Fixture Realm", "faction": "Horde", "region": "us", "addon": "0.15.1",
            "build": BUILD, "ts": ts, "full": True, "count": len(rows), "data": ";".join(rows)}


# Oldest to newest. The newest scan is cut off: a third of the usual rows,
# and its only Silk listing is a stray 1g ask.
SCANS = [
    scan(1795700000, listings(SILK, [(20, 180)] + [(20, 210)] * 9) + listings(JUICE, [(5, 500)] * 5)
         + listings(RARE, [(1, 9000)]), 1000),
    scan(1795710000, listings(SILK, [(20, 190)] + [(20, 220)] * 7) + listings(JUICE, [(5, 520)] * 4), 1100),
    scan(1795720000, listings(SILK, [(20, 198)] + [(20, 230)] * 8) + listings(JUICE, [(1, 200000)])
         + listings(RARE, [(1, 8000), (1, 8500)]), 1050),
    scan(1795730000, listings(SILK, [(20, 10180)]), 300),
]


class MarketScanTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.database = Database(self.root / "scans.db")
        initialize_database(self.database)
        self.service = ResearchService(self.database, Settings())
        self.mcp = McpServer(self.service)

    def write(self, name, document):
        path = self.root / name
        path.write_text(json.dumps(document), encoding="utf-8")
        return path

    def import_scans(self, scans=SCANS):
        path = self.root / "AHledger.lua"
        body = ",".join("{" + ",".join(f"[{json.dumps(k)}]={json.dumps(v)}" for k, v in item.items()) + "}"
                        for item in scans)
        path.write_text('AHledgerDB = {\n["version"] = 2,\n["scans"] = {' + body + '}\n}', encoding="utf-8")
        LocalAHLedgerAdapter().import_file(self.database, path)
        return path

    def import_mob(self):
        EverlookCatalogAdapter().import_file(self.database, self.write("items.json", {
            "table": "items", "build": BUILD, "source": "Synthetic regression fixture", "data": [
                {"id": SILK, "name": "Fixture Silk", "sell": 150, "stack": 20, "binds": "none",
                 "category": "Trade Goods", "quality": "common", "url": f"https://everlookdb.com/item/{SILK}/silk"},
                {"id": JUICE, "name": "Fixture Juice", "sell": 100, "stack": 20, "binds": "none",
                 "category": "Consumable", "quality": "common", "url": f"https://everlookdb.com/item/{JUICE}/juice"},
                {"id": RARE, "name": "Fixture Rare", "sell": 50, "stack": 20, "binds": "none",
                 "category": "Trade Goods", "quality": "common", "url": f"https://everlookdb.com/item/{RARE}/rare"},
                {"id": GEAR, "name": "Fixture Gear", "sell": 1891, "stack": 1, "binds": "equip",
                 "category": "Armor", "quality": "uncommon", "url": f"https://everlookdb.com/item/{GEAR}/gear"},
            ]}))
        DropTablesAdapter().import_file(self.database, self.write("shared.json", {
            "license": "CC-BY-SA-4.0", "attribution": "Synthetic regression fixture",
            "built": 1795733818, "imports": [], "mobs": {
                str(NPC_ID): {"name": "Fixture Cultist", "minLevel": 36, "maxLevel": 38, "maps": {"1434": 5},
                              "from": {"fixture": 5}, "buckets": {"1": {
                                  "kills": 5, "lootable": 3, "opened": 2, "money": {"copper": 100, "drops": 1},
                                  "items": {str(SILK): {"drops": 2, "qty": 3}, str(JUICE): {"drops": 1, "qty": 1},
                                            str(RARE): {"drops": 1, "qty": 1}, str(GEAR): {"drops": 1, "qty": 1}}}}},
            }}))

    def scan_ids(self):
        records = self.mcp._call("list_market_scans", {"market_key": "wow-forever"})["records"]
        return [row["id"] for row in records]  # newest first

    def test_cut_off_scan_is_flagged_and_skipped_for_prices(self):
        self.import_scans()
        cut, priced, older, oldest = self.scan_ids()
        scans = self.mcp._call("list_market_scans", {"market_key": "wow-forever"})
        status = {row["id"]: row["coverage"]["status"] for row in scans["records"]}
        self.assertEqual(status[cut], "suspected_partial")
        self.assertEqual({status[priced], status[older], status[oldest]}, {"consistent_with_recent_scans"})
        self.assertEqual(scans["pricing_scan"]["snapshot"]["snapshot_id"], priced)
        self.assertEqual([s["snapshot_id"] for s in scans["pricing_scan"]["skipped_partial_scans"]], [cut])

        depth = self.mcp._call("get_market_depth", {"item_id": SILK, "market_key": "wow-forever"})
        self.assertEqual(depth["snapshot"]["id"], priced)
        self.assertEqual(depth["totals"]["min_unit_buyout_copper"], 198)
        self.assertNotIn("price_note", depth)
        stray = self.mcp._call("get_market_depth", {"item_id": SILK, "market_key": "wow-forever", "snapshot_id": cut})
        self.assertEqual(stray["snapshot"]["coverage"]["status"], "suspected_partial")
        self.assertEqual(stray["totals"]["min_unit_buyout_copper"], 10180)
        self.assertIn("price_note", stray)
        self.assertEqual(self.mcp._call("get_scan_summary", {})["snapshot"]["id"], priced)

        history = self.service.history.local_series(SILK, "wow-forever")
        self.assertEqual(history["records"][0]["coverage_status"], "suspected_partial")
        reference = self.service.history.reference(SILK, "wow-forever", "2026-01-01T00:00:00Z",
                                                   "2027-12-31T00:00:00Z", "local-ahledger", "unknown")
        self.assertEqual(reference["excluded_partial_snapshot_ids"], [cut])
        self.assertEqual(reference["reference_copper"], 190)
        compared = self.service.history.compare(SILK, "wow-forever", priced, cut)
        self.assertEqual(compared["suspected_partial_snapshot_ids"], [cut])

        freshness = self.service.sources()["freshness"]["local_listing_scans"][0]
        self.assertEqual(freshness["newest_scan_coverage"]["status"], "suspected_partial")
        self.assertEqual(freshness["pricing_scan"]["snapshot"]["snapshot_id"], priced)

    def test_listed_asks_value_drops_and_rank_farms(self):
        self.import_scans()
        self.import_mob()
        priced = self.scan_ids()[1]
        value = self.mcp._call("get_mob_valuation", {"npc_id": NPC_ID, "unit_basis": "forever_per_kill",
                                                    "limit": 10, **ASKS})
        rows = {row["item_id"]: row for row in value["records"]}
        # Silk: cheapest listing in the newest full-size scan, not the cut-off scan's 1g.
        self.assertEqual(rows[SILK]["unit_value_copper"], 198)
        self.assertEqual(rows[SILK]["price_evidence"]["snapshot_id"], priced)
        self.assertEqual(rows[SILK]["price_evidence"]["ask_basis"], "cheapest_listing")
        # Juice: one 20g listing now; older full-size scans list it at 5s.
        self.assertEqual(rows[JUICE]["unit_value_copper"], 510)
        self.assertEqual(rows[JUICE]["price_evidence"]["ask_basis"], "median_of_recent_full_size_scans")
        # Rare: never listed three times; its ask is not used.
        self.assertEqual(rows[RARE]["unit_value_copper"], 50)
        self.assertEqual(rows[RARE]["ask_status"], "thin_supply")
        # Gear: listings do not identify the dropped variant.
        self.assertEqual(rows[GEAR]["unit_value_copper"], 1891)
        self.assertEqual(rows[GEAR]["ask_status"], "exact_loot_variant_unavailable")
        self.assertAlmostEqual(value["known_subtotal_copper"], 30 + 0.9 * 198 + 0.3 * 510 + 0.3 * 50 + 0.3 * 1891)
        self.assertEqual(value["ask_pricing"]["pricing_snapshot"]["snapshot_id"], priced)

        vendor = self.mcp._call("get_mob_valuation", {"npc_id": NPC_ID, "unit_basis": "forever_per_kill"})
        self.assertAlmostEqual(vendor["known_subtotal_copper"], 30 + 0.9 * 150 + 0.3 * 100 + 0.3 * 50 + 0.3 * 1891)

        ranked = self.mcp._call("search_killable_mob_values", ASKS)
        hit = ranked["records"][0]
        self.assertAlmostEqual(hit["known_subtotal_copper"], value["known_subtotal_copper"])
        self.assertEqual(hit["top_drops"][0]["item_id"], GEAR)
        self.assertEqual({d["item_id"]: d["price_basis"] for d in hit["top_drops"]}[SILK], "cheapest_listing")
        self.assertEqual(ranked["coverage"]["thin_supply_drops_at_vendor"], 1)
        self.assertEqual(ranked["ask_pricing"]["pricing_snapshot"]["snapshot_id"], priced)
        plain = self.mcp._call("search_killable_mob_values", {})["records"][0]
        self.assertAlmostEqual(plain["known_subtotal_copper"], vendor["known_subtotal_copper"])
        self.assertIn("top_vendor_drops", plain)
        community = self.mcp._call("search_mob_valuations", {"unit_basis": "provider_modeled_per_kill", **ASKS})
        self.assertAlmostEqual(community["records"][0]["known_subtotal_copper"], value["known_subtotal_copper"])
        with self.assertRaisesRegex(ValueError, "vendor prices only"):
            self.mcp._call("search_mob_valuations", {"unit_basis": "classic_baseline_table", **ASKS})
        with self.assertRaisesRegex(ValueError, "both ask_market and ask_source"):
            self.mcp._call("search_mob_valuations", {"ask_market": "wow-forever"})

    def test_saved_file_newer_than_its_import_is_pending(self):
        path = self.import_scans(SCANS[:2])
        files = self.service.sources()["freshness"]["local_listing_scans"][0]["saved_files"]
        self.assertEqual([(f["file"], f["status"]) for f in files], [("AHledger.lua", "imported")])
        self.assertEqual(self.service.sources()["freshness"]["pending_auction_imports"], [])
        saved = path.stat().st_mtime + 60
        os.utime(path, (saved, saved))
        freshness = self.service.sources()["freshness"]
        self.assertEqual(freshness["local_listing_scans"][0]["saved_files"][0]["status"], "pending_import")
        self.assertEqual([p["source_key"] for p in freshness["pending_auction_imports"]], ["local-ahledger"])
        LocalAHLedgerAdapter().import_file(self.database, path)
        self.assertEqual(self.service.sources()["freshness"]["pending_auction_imports"], [])


class ZoneLabelTests(unittest.TestCase):
    def test_questie_comments_name_forever_zones(self):
        body = b"""ZoneDB.private.areaIdToUiMapId = [[return {
    [616] = 2482, -- Mount Hyjal
    [16849] = 2482, -- Summit of Eternity -> Mount Hyjal
    [16591] = 2548, -- Riverglades
    [16723] = 2548, -- Sunnyglade -> Riverglades
    [1] = 1411,
    [5] = 3000, -- Alpha
    [6] = 3000, -- Beta
}]]"""
        areas, zones = parse_area_labels(body)
        self.assertEqual(zones, {2482: "Mount Hyjal", 2548: "Riverglades"})
        self.assertEqual(areas[16849], "Summit of Eternity")
        self.assertEqual(areas[16591], "Riverglades")
        self.assertNotIn(1, areas)


if __name__ == "__main__":
    unittest.main()
