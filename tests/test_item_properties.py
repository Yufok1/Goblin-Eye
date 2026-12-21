from pathlib import Path
from tempfile import TemporaryDirectory
import json
import unittest
from unittest.mock import patch

from goblin_eye.repository import Database
from goblin_eye.config import Settings
from goblin_eye.services import ResearchService
from goblin_eye.characters import CharacterStore
from goblin_eye.agent_responses import prepare_response
from goblin_eye.ingestion.alts_forever import AltsForeverAdapter
from goblin_eye.ingestion.foreverguide import ForeverGuideWatcher
from goblin_eye.ingestion.foreverguide_items import ForeverGuideItemAdapter, stat_values, TOOLTIP_STATS

ROOT = Path(__file__).resolve().parents[1]


class ItemPropertyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name)
        self.db = Database(self.path/'test.db')
        self.db.migrate(ROOT/'migrations')
        self.addon = self.path/'ForeverGuide'
        self.addon.mkdir()
        self.write('ForeverGuide.toc','## Interface: 16001\n## Version: fixture\n')
        self.write('ItemCatalogData.lua','-- ItemSparse/Item build 1.60.1.70170\nns.CAT_DATA = [[\n7001 2 19 26 29 0 3 4\n6903 4 1 7 28 23 2 4\n]]\nns.CAT_NAMES = {[7001]="Fixture Wand",[6903]="Fixture Pants"}\n')
        self.write('GearData.lua','-- WoWSims 1.60.1.70205\nns.GEAR_DATA = [[\n7001 26 19 24 3 0 0 spi=3,dps=29\n6903 7 1 23 2 0 0 sp=12,spi=9\n]]\n')
        self.write('ItemStatsData.lua','-- Wowhead Forever / Wowhead Classic build 1.60.1.70170\nns.ITEM_STATS = {[6903]="F\\t3\\t28\\t23\\t1\\t7\\t4\\t1\\t40\\t\\tspi=9,splpwr=12\\t",[7001]="C\\t3\\t29\\t18\\t\\t26\\t2\\t19\\t0\\t30-57@1.50\\tshares=4\\tE:Fixture effect"}\n')
        self.adapter = ForeverGuideItemAdapter()

    def write(self,name,text):
        (self.addon/name).write_text(text,encoding='utf-8')

    def test_stat_search_pages_distinct_items_and_preserves_stat_scope(self):
        from goblin_eye.mcp_server import McpServer
        from goblin_eye.item_instances import import_instances
        gear = self.addon/'GearData.lua'
        gear.write_text(gear.read_text().replace('spi=3,dps=29','crit=14').replace('sp=12,spi=9','scrit=7'))
        self.adapter.import_file(self.db,self.addon)
        with self.db.write_transaction() as c:
            # Simulate an older import that retained the raw gear code only.
            c.execute("""UPDATE item_property_facts SET attributes_json=json_remove(attributes_json,'$.stats.crit_rating')
                         WHERE item_id=7001 AND variant='gear'""")
            key='item:7001:0'
            data=dict(itemId=7001, link='|H'+key+'|h[Fixture]|h', stats={'ITEM_MOD_CRIT_RATING_SHORT':9},
                      capturedAt=1700000000, build='fixture', locale='enUS',metadata={'required_level':18})
            import_instances(c, 'fixture', [(key,data)], '2023-11-14','fixture')
            import_instances(c, 'fixture', [(key,dict(data, capturedAt=1700000010,
                             stats={'ITEM_MOD_HIT_RATING_SHORT':4}))], '2023-11-14','fixture')
        server=McpServer(ResearchService(self.db,Settings()))
        def search(stat,**options):
            return server._call('search_items_by_stat',dict(stat=stat,**options))
        first=search('crit',limit=1)
        self.assertEqual((first['total'], first['records'][0]['item_id'], first['next_offset']), (2,6903,1))
        second=search('crit',limit=1,offset=1)
        self.assertEqual(second['records'][0]['evidence'][0]['stats'], {'crit_rating':14})
        self.assertIsNone(second['next_offset'])
        self.assertEqual(search('spell crit',max_required_level=23)['total'],1)
        self.assertEqual(search('spell_crit_rating',min_value=8)['total'],0)
        self.assertEqual(search('crit',scope='observed')['total'],0)
        self.assertEqual(search('spell hit')['total'],0)
        self.assertEqual(search('spell hit')['stat_key_status'],'not_recorded')
        self.assertNotIn('stat_key_status',search('crit',scope='observed'),'a key recorded in another scope is known')
        self.assertIn('spell_power',search('spel_powr')['close_matches'])
        self.assertEqual(search('hit')['records'][0]['evidence'][0]['item_string'],key)
        self.assertEqual(search('shadow resistance')['total'],0)
        self.assertEqual(search('shadow resistance',include_classic=True)['total'],1)

    def test_discovery_and_search_use_native_fields_and_arbitrary_effect_text(self):
        from goblin_eye.ingestion.loot_catalogs import EverlookCatalogAdapter
        from goblin_eye.mcp_server import McpServer
        path=self.path/'items.json'
        path.write_text(json.dumps(dict(table='items',build='test',source='test fixture',data=[
            dict(id=9001,name='Fixture boots',url='https://everlookdb.com/item/9001/boots',reqlevel=12,
                 undocumented_speed_modifier=-3, armor=0,effect='Use: Increases movement speed for 10 seconds.'),
            dict(id=9002,name='Fixture draught',url='https://everlookdb.com/item/9002/draught',
                 use='Restores 100 mana over 5 seconds.')])) )
        EverlookCatalogAdapter().import_file(self.db,path)
        server=McpServer(ResearchService(self.db,Settings()))
        keys=server._call('list_item_stats',{})['records']
        key='everlook:undocumented_speed_modifier'
        self.assertIn(key,[r['stat'] for r in keys])
        row=server._call('search_items_by_stat',dict(stat=key,max_value=-1))['records'][0]
        self.assertEqual(row['evidence'][0]['stats'],{key:-3})
        self.assertEqual(server._call('search_items_by_stat',dict(stat='armor',min_value=0,max_value=0))['total'],1)
        page=server._call('search_items_by_effect',dict(effect='mana restoration OR movement speed'))
        self.assertEqual([r['item_id'] for r in page['records']], [9001,9002])
        self.assertIn('Restores 100 mana',page['records'][1]['evidence'][0]['effect_lines'][0])
        self.assertEqual(server._call('search_items_by_effect',dict(effect='movement speed',scope='observed'))['total'],0)

    def test_item_tool_keeps_properties_in_compact_response_and_separates_conflicts(self):
        self.adapter.import_file(self.db,self.addon)
        service=ResearchService(self.db,Settings())
        result=prepare_response('get_item_research',service.item(6903))
        props=result['item_properties']['variants']
        self.assertEqual(result['name'],'Fixture Pants')
        self.assertEqual(props['gear']['stats']['spell_power'],12)
        self.assertEqual(props['tooltip']['stats']['spell_power'],12)
        self.assertEqual(props['catalog']['quality'],'UNCOMMON')
        self.assertEqual(props['tooltip']['quality'],'RARE')
        wand=service.item(7001)['item_properties']['variants']['tooltip']
        self.assertEqual(wand['weapon_damage']['dps'],29)
        self.assertEqual(wand['evidence_basis'],'classic_fallback')
        self.assertIsNone(wand['game_build'])
        self.assertEqual(wand['effects'][0]['text'],'Fixture effect')
        self.assertEqual(service.graph.search_items('Fixture')['total'],2)

    def test_character_tool_uses_saved_slots_and_base_stats_without_chat_bridge(self):
        self.adapter.import_file(self.db,self.addon)
        save=self.path/'AltsForever.lua'
        save.write_text('AltsForeverDB={v=2,chars={["Fixture"]={name="Fixture",class="WARLOCK",level=26,updated=1791371090,gear={[7]="|cnIQ3:|Hitem:6903::::::::26::::|h[Fixture Pants]|h|r",[13]=nil,[18]="|cnIQ3:|Hitem:7001::::::::26::::|h[Fixture Wand]|h|r"}}}}')
        AltsForeverAdapter().import_file(self.db,save)
        store=CharacterStore(self.db)
        snap=store.get(store.list()['characters'][0]['snapshot_id'])
        result=prepare_response('get_character_snapshot',snap)
        wand=next(i for i in result['items'] if i['item_id']==7001)
        self.assertEqual(wand['slot_name'],'Ranged')
        self.assertEqual(wand['equipped_name'],'Fixture Wand')
        self.assertEqual(wand['item_properties']['tooltip']['weapon_damage']['dps'],29)
        self.assertEqual(result['equipment_slots'][12]['status'],'recorded_empty')
        self.assertEqual(result['equipment_slots'][13]['status'],'not_recorded')
        self.assertEqual(result['character_stats']['status'],'not_recorded')
        self.assertEqual(wand['instance_stats_status'],'unresolved_bonus_and_enchant')
        self.assertNotIn('equipment_request',json.dumps(result))

    def test_failed_revision_preserves_last_valid_dataset_and_reactivation(self):
        self.adapter.import_file(self.db,self.addon)
        self.assertEqual(self.adapter.import_file(self.db,self.addon).records,0)
        original=(self.addon/'GearData.lua').read_text()
        self.write('GearData.lua',original+'os.execute("never execute")')
        with self.assertRaises(ValueError):self.adapter.import_file(self.db,self.addon)
        self.assertEqual(ResearchService(self.db,Settings()).item(6903)['item_properties']['variants']['gear']['stats']['spell_power'],12)
        self.write('GearData.lua',original.replace('sp=12','sp=13'))
        self.adapter.import_file(self.db,self.addon)
        self.write('GearData.lua',original)
        self.adapter.import_file(self.db,self.addon)
        self.assertEqual(ResearchService(self.db,Settings()).item(6903)['item_properties']['variants']['gear']['stats']['spell_power'],12)

    def test_duplicate_stats_are_preserved_without_adding_or_overwriting(self):
        raw,stats=stat_values('sta=14,shares=20,shares=10',TOOLTIP_STATS)
        self.assertEqual(raw['shares'],[20,10])
        self.assertNotIn('shadow_resistance',stats)
        self.assertEqual(stats['stamina'],14)

    def test_literal_name_corrections_apply_in_source_order_to_all_variants(self):
        original = (self.addon/'ItemCatalogData.lua').read_text()
        original = original.replace('6903 4', '\n \t\n6903 4')
        self.write('ItemCatalogData.lua', original + '\n-- Authored name fixes\n'
                   'ns.CAT_NAMES[7001]="Earlier name"\n'
                   'ns.CAT_NAMES[7001]="Corrected Wand\\tLocalized name\\t3"\n'
                   'ns.CAT_NAMES[6903]="Corrected Pants"\n')
        self.adapter.import_file(self.db, self.addon)
        service = ResearchService(self.db, Settings())
        self.assertEqual(service.item(7001)['name'], 'Corrected Wand')
        variants = service.item(7001)['item_properties']['variants']
        self.assertEqual(variants['catalog']['name'], 'Corrected Wand')
        self.assertEqual(variants['gear']['name'], 'Corrected Wand')
        self.assertEqual(service.item(6903)['name'], 'Corrected Pants')
        self.assertEqual(variants['tooltip']['evidence_basis'], 'classic_fallback')

    def test_invalid_name_corrections_preserve_last_valid_catalog(self):
        original = (self.addon/'ItemCatalogData.lua').read_text()
        self.adapter.import_file(self.db, self.addon)
        bad_tails = ('ns.CAT_NAMES[7001]=os.execute("no")',
                     'ns.CAT_NAMES[7001]="Name" .. "expression"',
                     'ns.CAT_NAMES[7001]=ns.CAT_NAMES[6903]',
                     'ns.CAT_NAMES[true]="Name"', 'ns.CAT_NAMES[0]="Name"',
                     'ns.CAT_NAMES[-1]="Name"', 'ns.CAT_NAMES[1.5]="Name"',
                     'ns.CAT_NAMES["7001"]="Name"', 'ns.CAT_NAMES[7001]={}',
                     'ns.OTHER[7001]="Name"')
        for tail in bad_tails:
            with self.subTest(tail=tail):
                self.write('ItemCatalogData.lua', original + '\n' + tail)
                with self.assertRaises(ValueError):
                    self.adapter.import_file(self.db, self.addon)
                self.assertEqual(ResearchService(self.db, Settings()).item(7001)['name'], 'Fixture Wand')
        with self.db.transaction() as conn:
            self.assertEqual(conn.execute('SELECT count(*) FROM research_datasets').fetchone()[0], 1)

    def test_mixed_gear_builds_do_not_become_a_single_per_item_build(self):
        original = (self.addon/'GearData.lua').read_text()
        self.write('GearData.lua', '-- Base data; build 70291 and documented dungeon updates applied.\n' + original)
        self.adapter.import_file(self.db, self.addon)
        variants = ResearchService(self.db, Settings()).item(6903)['item_properties']['variants']
        self.assertIsNone(variants['gear']['game_build'])
        self.assertIsNone(variants['gear']['catalog_build'])
        self.assertEqual(variants['gear']['source_builds'], ['1.60.1.70205', '70291'])
        self.assertEqual(variants['tooltip']['game_build'], '1.60.1.70170')

    def test_new_catalog_is_collected_by_existing_foreverguide_watcher(self):
        watcher=ForeverGuideWatcher(self.db,(str(self.addon),))
        with patch('goblin_eye.ingestion.discovery.discover_addon_paths',return_value=[self.addon]), \
             patch('goblin_eye.ingestion.foreverguide.discover_professiondb_paths',return_value=[]):
            results=watcher.scan_once()
        self.assertIn('foreverguide-items',[r.source_key for r in results])
        self.assertEqual(ResearchService(self.db,Settings()).item(6903)['item_properties']['status'],'recorded')


if __name__=='__main__':unittest.main()
