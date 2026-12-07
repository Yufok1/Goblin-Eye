-- Keep reference identities for lookup. Only expose NPC attributes from a
-- Forever static world catalog or an Everlook row attributed to game data.
CREATE VIEW forever_world_facts AS
SELECT w.dataset_id,w.entity_type,w.entity_id,w.name,
    CASE WHEN w.entity_type<>'npc' OR s.source_key='questiedb-forever'
        OR (s.source_key='everlookdb-catalog' AND w.attributes_json->>'$.catalog_metadata_source'='game')
    THEN w.attributes_json ELSE '{}' END attributes_json,w.raw_reference
FROM world_entity_facts w JOIN research_datasets d ON d.id=w.dataset_id JOIN sources s ON s.id=d.source_id;
