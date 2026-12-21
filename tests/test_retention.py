import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from goblin_eye.repository import Database
from goblin_eye.retention import prune_superseded
from goblin_eye.services import initialize_database


class RetentionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.db = Database(Path(self.tmp.name) / 'fixture.db')
        initialize_database(self.db)

    def source(self, c, key):
        return c.execute("INSERT INTO sources(source_key,name,source_type,trust_rank) VALUES (?,?,'fixture',1)",
                         (key, key)).lastrowid

    def dataset(self, c, source, key, active, when, build=None, files=()):
        manifest = {name: {'sha256': sha} for name, sha in files}
        return c.execute("""INSERT INTO research_datasets(source_id,dataset_key,sha256,retrieved_at,confidence,
            evidence_kind,manifest_json,limitations_json,active,game_build) VALUES (?,?,?,?,1,'fixture',?,'[]',?,?)""",
            (source, key, f'sha-{source}-{when}', when, json.dumps(manifest), active, build)).lastrowid

    def document(self, c, source, sha):
        return c.execute("""INSERT INTO source_documents(source_id,url,retrieved_at,sha256,body)
            VALUES (?,?,'2026-01-01T00:00:00+00:00',?,?)""", (source, 'file:///' + sha, sha, b'x' * 10)).lastrowid

    def recipe(self, c, dataset, spell):
        rid = c.execute("""INSERT INTO recipe_facts(dataset_id,spell_id,profession_id,profession,attributes_json,
            raw_reference) VALUES (?,?,1,'Tailoring','{}','fixture')""", (dataset, spell)).lastrowid
        c.execute("INSERT INTO reagent_facts(recipe_fact_id,item_id,quantity) VALUES (?,2589,2)", (rid,))
        return rid

    def test_keeps_active_and_selectable_builds_and_removes_named_documents(self):
        with self.db.write_transaction() as c:
            questie = self.source(c, 'questiedb-forever')
            old = self.dataset(c, questie, 'world-spawns', 0, '2026-01-01', 'commit-a', [('Questie.toc', 'doc-old')])
            new = self.dataset(c, questie, 'world-spawns', 1, '2026-02-01', 'commit-b', [('Questie.toc', 'doc-new')])
            shared = self.dataset(c, questie, 'world-spawns', 0, '2026-01-15', 'commit-c', [('Shared.lua', 'doc-shared')])
            c.execute("UPDATE research_datasets SET manifest_json=? WHERE id=?",
                      (json.dumps({'Questie.toc': {'sha256': 'doc-new'}, 'Shared.lua': {'sha256': 'doc-shared'}}), new))
            catalog = self.source(c, 'everlookdb-catalog')
            build_a = self.dataset(c, catalog, 'npcs', 0, '2026-01-01', '1.60.1.1')
            build_a_older = self.dataset(c, catalog, 'npcs', 0, '2025-12-01', '1.60.1.1')
            build_b = self.dataset(c, catalog, 'npcs', 1, '2026-02-01', '1.60.1.2')
            old_recipe = self.recipe(c, old, 100)
            self.recipe(c, new, 100)
            kept_doc = self.document(c, questie, 'doc-new')
            old_doc = self.document(c, questie, 'doc-old')
            shared_doc = self.document(c, questie, 'doc-shared')
            unrelated = self.document(c, questie, 'doc-unnamed')
        report = prune_superseded(self.db)
        self.assertEqual(sorted(report['datasets_removed']), sorted([old, shared, build_a_older]))
        with self.db.transaction() as c:
            self.assertEqual(c.execute('SELECT count(*) FROM research_datasets').fetchone()[0], 6, 'dry run deletes nothing')
        report = prune_superseded(self.db, apply=True)
        self.assertEqual(report['documents_removed'], 1)
        with self.db.transaction() as c:
            remaining = {r[0] for r in c.execute('SELECT id FROM research_datasets')}
            self.assertEqual(remaining, {new, build_a, build_b})
            documents = {r[0] for r in c.execute('SELECT id FROM source_documents')}
            self.assertEqual(documents, {kept_doc, shared_doc, unrelated}, 'only documents named by removed versions go')
            self.assertIsNone(c.execute('SELECT 1 FROM reagent_facts WHERE recipe_fact_id=?', (old_recipe,)).fetchone())
            self.assertEqual(c.execute('SELECT count(*) FROM reagent_facts').fetchone()[0], 1)
            self.assertEqual(c.execute('PRAGMA foreign_key_check').fetchall(), [])
        self.assertEqual(prune_superseded(self.db, apply=True)['datasets_removed'], [])


if __name__ == '__main__':
    unittest.main()
