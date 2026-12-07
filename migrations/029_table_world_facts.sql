-- Keep indexed identities searchable when a provider has only encounter evidence.
CREATE VIEW table_world_facts AS
SELECT w.dataset_id,w.entity_type,w.entity_id,w.name,
    CASE WHEN w.entity_type<>'npc'
        OR s.source_key IN ('questiedb-forever','cmangos-classic-db','foreverguide-acquisition',
                            'foreverguide-dungeons','foreverguide-professions')
        OR (s.source_key='everlookdb-catalog' AND
            json_extract(w.attributes_json,'$.catalog_metadata_source') IN ('classicdb','game'))
    THEN w.attributes_json ELSE '{}' END attributes_json,w.raw_reference
FROM world_entity_facts w JOIN research_datasets d ON d.id=w.dataset_id JOIN sources s ON s.id=d.source_id
UNION ALL
SELECT n.dataset_id,'npc',n.npc_id,n.name,
    json_object('min_level',p.profile_json->>'$.min_level','max_level',p.profile_json->>'$.max_level',
        'creature_type',CASE p.profile_json->>'$.creature_type_id'
            WHEN 1 THEN 'Beast' WHEN 2 THEN 'Dragonkin' WHEN 3 THEN 'Demon' WHEN 4 THEN 'Elemental'
            WHEN 5 THEN 'Giant' WHEN 6 THEN 'Undead' WHEN 7 THEN 'Humanoid' WHEN 8 THEN 'Critter'
            WHEN 9 THEN 'Mechanical' WHEN 10 THEN 'Uncategorized' WHEN 11 THEN 'Totem' END),
    'creature_template.Entry=' || n.npc_id
FROM classic_npc n JOIN classic_mob_profile p USING(dataset_id,npc_id)
WHERE EXISTS (SELECT 1 FROM world_entity_facts x JOIN research_datasets xd ON xd.id=x.dataset_id
    WHERE xd.active=1 AND x.entity_type='npc' AND x.entity_id=n.npc_id AND x.name=n.name COLLATE NOCASE);
