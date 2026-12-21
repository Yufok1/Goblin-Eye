from pathlib import Path
from tempfile import TemporaryDirectory
import shutil
import unittest
from unittest.mock import patch

from goblin_eye.auction_policy import configure_market
from goblin_eye.agent_responses import prepare_response, size
from goblin_eye.config import Settings
from goblin_eye.mcp_server import McpServer
from goblin_eye.repository import Database
from goblin_eye.services import ResearchService


MIGRATIONS = Path(__file__).resolve().parents[1] / "migrations"
STAMP = "2026-11-03T08:00:00+00:00"


class HealthCountsTests(unittest.TestCase):
    def test_large_market_roster_does_not_hide_local_summary(self):
        markets = [{'market_key':str(i),'name':'Long market name '*20} for i in range(120)]
        summary = {'auction_context':{'public_markets':markets,'market_key':'wow-forever'},
                   'observed_markets':markets,
                   'freshness':{'public_references':markets,'local_prices':[{'status':'missing'}]}}
        reply = prepare_response('get_economic_summary',summary)
        self.assertLess(size(reply),32000)
        self.assertEqual(reply['auction_context']['market_key'],'wow-forever')
        self.assertEqual(reply['freshness']['local_prices'],summary['freshness']['local_prices'])
        self.assertEqual(reply['market_count'],120)
        self.assertIn('get_source_health',reply['market_follow_up'])
        self.assertIn('public_markets',summary['auction_context'])

    def test_upgrade_maintains_counts_and_freshness_without_recounting_history(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        db = Database(root / "fixture.db")
        for migration in MIGRATIONS.glob("*.sql"):
            if migration.name < "032":
                shutil.copyfile(migration, root / migration.name)
        db.migrate(root)
        price_sql = """INSERT INTO price_observations
            (source_id,market_id,item_key,scan_day,observed_date,source_modified_at,
             imported_at,current_min_unit_copper,confidence,evidence_kind)
            VALUES (?,?,?,1,?,?,?,?,1,'observed')
            ON CONFLICT(source_id,market_id,item_key,scan_day) DO UPDATE SET
            current_min_unit_copper=excluded.current_min_unit_copper,
            source_modified_at=excluded.source_modified_at,imported_at=excluded.imported_at,
            observed_date=excluded.observed_date"""
        with db.write_transaction() as c:
            def source(key):
                return c.execute("""INSERT INTO sources(source_key,name,source_type,trust_rank)
                    VALUES (?,?,'test',1)""", (key, key)).lastrowid

            local, scans, public = map(source, ("local-auctionator", "local-ahledger", "ahledger"))
            def market(key, owner):
                return c.execute("""INSERT INTO markets(market_key,name,region,ruleset,faction,
                    is_verified,source_id,retrieved_at,confidence,evidence_kind)
                    VALUES (?,?,'unknown','unknown','unknown',0,?,?,1,'observed')""",
                    (key, key, owner, STAMP)).lastrowid

            here = market("wow-forever", local)
            peer = market("forever.pvp.horde.us", public)
            c.executemany(price_sql, [
                (local, here, "1", "2026-11-01", STAMP, STAMP, 0),
                (local, here, "2", "2026-11-01", STAMP, STAMP, 12),
                (public, peer, "1", "2026-11-03", STAMP, STAMP, 23)])
            for key in ("first", "second"):
                c.execute("""INSERT INTO snapshots(external_id,market_id,captured_at,source_id,
                    is_complete,confidence,evidence_kind,imported_at)
                    VALUES (?,?,?,?,0,1,'observed',?)""", (key, here, STAMP, scans, STAMP))
            c.execute("INSERT INTO auction_rows VALUES (1,1,1,1,10,0,1)")
        db.migrate(MIGRATIONS)
        db.migrate(MIGRATIONS)
        reader = Database(db.path, read_only=True)
        server = McpServer(ResearchService(reader, Settings()))
        traced = []
        connect = reader.connect
        def trace():
            c = connect()
            c.set_trace_callback(traced.append)
            return c

        with patch.object(reader, "connect", trace):
            summary = server._call("get_economic_summary", {})
            health = server._call("get_source_health", {})
        self.assertEqual(summary["record_counts"]["price_observations"], 3)
        self.assertEqual(summary["stored_record_counts"]["auction_rows"], 1)
        self.assertEqual(summary["freshness"]["local_prices"][0]["evidence_count"], 2)
        self.assertEqual(summary["freshness"]["public_references"][0]["observed_at"], None)
        sources = {s["source_key"]: s for s in health["sources"]}
        self.assertEqual(sources["local-auctionator"]["newest_snapshot"], "2026-11-01T00:00:00+00:00")
        self.assertEqual(sources["ahledger"]["newest_snapshot"], STAMP)
        self.assertEqual(sources["local-ahledger"]["auction_row_count"], 1)
        self.assertNotIn("from price_observations", " ".join(traced).lower())
        self.assertNotRegex(" ".join(traced).lower(), r"count\(\*\)\s+from auction_rows")

        with db.write_transaction() as c:
            c.execute(price_sql, (local, here, "2", "2026-11-02", STAMP, STAMP, None))
            c.execute("UPDATE auction_rows SET snapshot_id=2")
            c.execute("INSERT INTO auction_rows VALUES (1,2,1,1,10,0,1)")
            self.assertEqual(server._call("get_economic_summary", {})["record_counts"]["auction_rows"], 1)
        summary = server._call("get_economic_summary", {})
        self.assertEqual(summary["record_counts"]["auction_rows"], 2)
        self.assertEqual(summary["record_counts"]["price_observations"], 3)
        self.assertEqual(summary["freshness"]["local_prices"][0]["evidence_count"], 1)
        self.assertEqual(summary["freshness"]["local_prices"][0]["observed_date"], "2026-11-01")
        with db.write_transaction() as c:
            c.execute("DELETE FROM price_observations WHERE item_key='2'")
            c.execute("DELETE FROM auction_rows WHERE snapshot_id=2")
            c.execute("DELETE FROM snapshots WHERE id=2")
            self.assertEqual(c.execute("SELECT COUNT(*) FROM price_health_counts").fetchone()[0], 2)
        summary = server._call("get_economic_summary", {})
        self.assertEqual(summary["record_counts"]["auction_rows"], 1)
        self.assertEqual(summary["record_counts"]["price_observations"], 2)
        self.assertEqual(next(m for m in summary["observed_markets"] if m["market_key"]=="wow-forever")
                         ["latest_aggregate_date"], "2026-11-01")

    def test_unchanged_market_does_not_queue_behind_writer(self):
        with TemporaryDirectory() as root:
            db = Database(Path(root) / "fixture.db")
            db.migrate(MIGRATIONS)
            settings = Settings(local_ruleset="pvp")
            configure_market(db, settings)
            with db.write_transaction():
                configure_market(db, settings)
                with self.assertRaisesRegex(ValueError, "conflicts"):
                    configure_market(db, Settings(local_ruleset="normal"))
