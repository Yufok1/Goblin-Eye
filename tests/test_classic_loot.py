import gzip
import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from goblin_eye.ingestion import classic_loot
from goblin_eye.ingestion.classic_profiles import STATS
from goblin_eye.mob_profiles import profile, search
from goblin_eye.mob_valuation import MobValuation
from goblin_eye.repository import Database
from goblin_eye.services import initialize_database


def insert_table(name, columns, rows):
    # Same single-line INSERT syntax as the upstream MySQL dump.
    header = ",\n".join(f"  `{column}` int" for column in columns)
    return f"CREATE TABLE `{name}` (\n{header}\n);\nINSERT INTO `{name}` VALUES {rows};\n"


class ClassicLootTest(unittest.TestCase):
    def test_reference_groups_and_real_query_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = Database(Path(tmp) / "world.db")
            initialize_database(db)
            stats = "32,33,400,460,1,1,7,0,0,'EventAI','',1,81,0,0,0"
            npc = insert_table("creature_template", classic_loot.NPC_COLUMNS + STATS[1:],
                  f"(77,'Test creature',14,10,30,91,0,0,{stats}),(78,'Zero',14,0,0,0,0,0,{stats})")
            rules = insert_table("creature_loot_template", classic_loot.RULE_COLUMNS,
                                 "(91,1,50,0,1,3,0),(91,0,50,0,-4,2,0),(91,8,-5,0,1,1,0)")
            refs = insert_table("reference_loot_template", classic_loot.RULE_COLUMNS,
                                "(4,0,100,0,-5,1,0),(5,2,20,1,1,1,0),(5,3,0,1,1,1,0),(5,4,0,1,1,1,0)")
            archive = Path(tmp) / "fixture.gz"
            archive.write_bytes(gzip.compress((npc+rules+refs).encode()))
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            with patch.object(classic_loot, "SHA256", digest):
                self.assertEqual(classic_loot.import_classic(db, archive)["rules"], 7)
                self.assertTrue(classic_loot.import_classic(db, archive)["already_imported"])
            # The input is synthetic. Only the data flow and the mathematics are under test.
            with db.write_transaction() as c:
                dataset = c.execute("SELECT id FROM research_datasets WHERE sha256=?", (digest,)).fetchone()[0]
                c.executemany("""INSERT INTO world_entity_facts(dataset_id,entity_type,entity_id,name,attributes_json,raw_reference)
                    VALUES (?,'npc',?,?,'{"min_level":32,"max_level":32,"rank":0}','fixture')""",
                    [(dataset, 77, "Test creature"), (dataset, 78, "Zero"), (dataset, 79, "New")])
                c.executemany("""INSERT INTO item_vendor_prices(dataset_id,item_id,vendor_sell_copper,raw_reference)
                    VALUES (?,?,?,'fixture')""", [(dataset, i, p) for i,p in [(1,10),(2,100),(3,20),(4,30)]])
            v = MobValuation(db)
            def get_classic(npc_id):
                return v.get(npc_id,unit_basis="classic_baseline_table")
            def rank_classic(**options):
                options.setdefault("unit_basis","classic_baseline_table")
                return v.ranked(**options)
            estimate = get_classic(77)
            self.assertEqual(estimate["expected_coin_copper"], 20)
            self.assertEqual(estimate["expected_vendor_copper"], 50)
            self.assertEqual(estimate["known_subtotal_copper"], 70)
            self.assertEqual(estimate["valuation_status"], "partial")
            self.assertEqual(len(estimate["records"]), 4)
            self.assertIsNone(get_classic(79)["known_subtotal_copper"])
            self.assertEqual(get_classic(78)["known_subtotal_copper"], 0)
            hits = rank_classic(include_unvalued=True)["records"]
            self.assertEqual([h["known_subtotal_copper"] for h in hits], [70,0,None])
            self.assertEqual(hits[0]["top_vendor_drops"][0]["item_id"], 2)
            # Add a static world catalog with three different farm eligibility outcomes.
            from goblin_eye.ingestion.loot_catalogs import _revision
            import json
            with db.write_transaction() as c:
                questie = _revision(c, body=b"{}", key="questiedb-forever", name="Questie fixture",
                    url="fixture", dataset="world-spawns", version="1", build="test", manifest={}, limitations=[])
                for npc_id, points, friendly in [(77,[[-1,-1]],None),(78,[[2,3]],"H"),(79,[[4,5],[6,7]],None)]:
                    attrs = dict(spawns_by_area={"1":points},friendly_to=friendly, enemy_group_mask=2 if friendly=="H" else None)
                    c.execute("""INSERT INTO world_entity_facts(dataset_id,entity_type,entity_id,attributes_json,raw_reference)
                        VALUES (?,'npc',?,?,'fixture')""",(questie,npc_id,json.dumps(attrs)))
            horde = rank_classic(player_faction="horde", include_unvalued=True)
            self.assertEqual([h["npc_id"] for h in horde["records"]], [79])
            self.assertEqual((horde["excluded_friendly"],horde["excluded_without_coordinates"]), (1,1))
            self.assertEqual(rank_classic(player_faction="alliance")["records"][0]["npc_id"], 78)
            self.assertEqual(rank_classic(player_faction="alliance")["records"][0]["farm_evidence"]["reaction_status"],
                             "hostile_by_static_enemy_mask")
            filtered = rank_classic(min_spawn_points=2, farm_scope="catalog", include_unvalued=True)
            self.assertEqual([h["npc_id"] for h in filtered["records"]], [79])
            self.assertEqual(filtered["excluded_below_min_spawn_points"], 1)
            self.assertEqual(rank_classic(farm_scope="catalog", include_unvalued=True)["total"], 3)
            self.assertEqual(get_classic(77)["farm_evidence"]["coordinate_count"], 0)
            self.assertEqual(profile(db,77,include_classic=True)["classic_baseline"]["template_hp_at_level_endpoints"],[400,460])
            self.assertIsNone(profile(db,79)["classic_baseline"])
            p = profile(db,79,cluster_radius=3,coordinate_limit=1)
            self.assertEqual(p["spawn_evidence"]["tightest_cluster"]["unique_points"],2)
            self.assertEqual(p["spawn_evidence"]["next_coordinate_offset"],1)
            self.assertEqual(profile(db,79,coordinate_offset=1)["spawn_evidence"]["coordinates"][0]["x"],6)
            self.assertEqual(rank_classic(cluster_radius=3,min_cluster_points=2,include_unvalued=True)["total"],1)
            self.assertEqual(search(db,"test creature",32,32,True)["total"],0)
            self.assertEqual(search(db,"test creature",33,34,True)["total"],0)
            community = rank_classic(player_faction="horde", unit_basis="per_opened_corpse", include_unvalued=True)
            self.assertEqual([h["npc_id"] for h in community["records"]], [79])

    def test_coin_range_uses_opened_denominator_even_without_kill_basis(self):
        from goblin_eye.farm_evidence import coin_check
        sample = dict(group_size=1, corpse_sample=dict(sampled_corpses=4, coin_drops=2, reported_coin_copper=360))
        table = dict(min_coin_copper=50, max_coin_copper=70, expected_coin_copper=60)
        check = coin_check(sample, table)
        self.assertEqual(check["community_per_opened_corpse_copper"], 90)
        self.assertTrue(check["above_classic_max"])
        self.assertIsNone(coin_check({**sample, "group_size":2}, table)["above_classic_max"])
        self.assertIsNone(coin_check({**sample, "corpse_sample":None}, table)["above_classic_max"])
