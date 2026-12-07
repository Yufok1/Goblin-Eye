CREATE TABLE classic_npc (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id), npc_id INTEGER NOT NULL,
    name TEXT NOT NULL, faction_template INTEGER NOT NULL, min_coin INTEGER NOT NULL, max_coin INTEGER NOT NULL,
    corpse INTEGER NOT NULL, skinning INTEGER NOT NULL, pickpocket INTEGER NOT NULL,
    PRIMARY KEY(dataset_id,npc_id)
);
CREATE TABLE classic_loot_rule (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id), method TEXT NOT NULL, entry INTEGER NOT NULL,
    item_id INTEGER NOT NULL, chance_pct REAL NOT NULL, group_id INTEGER NOT NULL,
    min_count_or_ref INTEGER NOT NULL, max_count INTEGER NOT NULL, condition_id INTEGER NOT NULL,
    expected_units REAL NOT NULL
);
CREATE INDEX classic_loot_entry ON classic_loot_rule(dataset_id,method,entry);
CREATE TABLE classic_loot_path (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id), method TEXT NOT NULL, entry INTEGER NOT NULL,
    target_method TEXT NOT NULL, target_entry INTEGER NOT NULL, expected_rolls REAL NOT NULL,
    PRIMARY KEY(dataset_id,method,entry,target_method,target_entry)
);
CREATE TABLE classic_loot_gap (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id), method TEXT NOT NULL, entry INTEGER NOT NULL,
    reason TEXT NOT NULL, PRIMARY KEY(dataset_id,method,entry,reason)
);

-- Reproject previously imported catalog documents as well as future imports.
CREATE VIEW everlook_catalog_rows AS
 SELECT d.id dataset_id,d.dataset_key,j.value record
 FROM research_datasets d JOIN sources s ON s.id=d.source_id
 JOIN source_documents doc ON doc.id=json_extract(d.manifest_json,'$.document_id')
 JOIN json_each(CAST(doc.body AS TEXT),'$.data') j
 WHERE s.source_key='everlookdb-catalog';
CREATE TABLE catalog_loot_hints (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id), item_id INTEGER NOT NULL,
    source TEXT, source_ids TEXT, best_rate_pct REAL, PRIMARY KEY(dataset_id,item_id)
);
INSERT INTO catalog_loot_hints SELECT dataset_id, record->>'$.id',record->>'$.source',
 record->>'$.source_ids',record->>'$.droprate' FROM everlook_catalog_rows WHERE dataset_key='items';
CREATE TABLE catalog_npc_services (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id), npc_id INTEGER NOT NULL,
    sells INTEGER, trains TEXT, services TEXT, PRIMARY KEY(dataset_id,npc_id)
);
INSERT INTO catalog_npc_services SELECT dataset_id,record->>'$.id',record->>'$.sells',
 record->>'$.trains',record->>'$.services' FROM everlook_catalog_rows WHERE dataset_key='npcs';
CREATE INDEX catalog_service_npc ON catalog_npc_services(npc_id);
