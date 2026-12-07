CREATE TABLE mob_loot_samples (
    id INTEGER PRIMARY KEY,
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id),
    npc_id INTEGER NOT NULL CHECK(npc_id > 0),
    method TEXT NOT NULL CHECK(method IN ('drop', 'skinning')),
    group_size INTEGER NOT NULL CHECK(group_size BETWEEN 0 AND 5),
    difficulty TEXT NOT NULL DEFAULT 'unknown',
    reported_kills INTEGER CHECK(reported_kills >= 0),
    reported_lootable INTEGER CHECK(reported_lootable BETWEEN 0 AND reported_kills),
    sampled_corpses INTEGER NOT NULL CHECK(sampled_corpses >= 0),
    reported_coin_copper INTEGER CHECK(reported_coin_copper >= 0),
    coin_drops INTEGER CHECK(coin_drops BETWEEN 0 AND sampled_corpses),
    lineage_json TEXT NOT NULL,
    raw_reference TEXT NOT NULL,
    UNIQUE(dataset_id, npc_id, method, group_size, difficulty)
);
CREATE INDEX idx_mob_loot_npc ON mob_loot_samples(npc_id, method, dataset_id);

CREATE TABLE mob_loot_items (
    sample_id INTEGER NOT NULL REFERENCES mob_loot_samples(id),
    item_id INTEGER NOT NULL CHECK(item_id > 0),
    drops INTEGER NOT NULL CHECK(drops > 0),
    quantity INTEGER NOT NULL CHECK(quantity >= drops),
    min_stack INTEGER CHECK(min_stack > 0),
    max_stack INTEGER CHECK(max_stack >= min_stack),
    PRIMARY KEY(sample_id, item_id)
);

CREATE TABLE item_vendor_prices (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id),
    item_id INTEGER NOT NULL CHECK(item_id > 0),
    vendor_sell_copper INTEGER CHECK(vendor_sell_copper >= 0),
    category TEXT,
    quality TEXT,
    binds TEXT,
    max_stack INTEGER CHECK(max_stack > 0),
    raw_reference TEXT NOT NULL,
    PRIMARY KEY(dataset_id, item_id)
);
CREATE INDEX idx_item_vendor_price ON item_vendor_prices(item_id, dataset_id);
