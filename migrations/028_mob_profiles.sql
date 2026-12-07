CREATE TABLE classic_mob_profile (
    dataset_id INTEGER NOT NULL REFERENCES research_datasets(id),
    npc_id INTEGER NOT NULL,
    profile_json TEXT NOT NULL,
    PRIMARY KEY(dataset_id,npc_id)
);
CREATE TABLE classic_profile_import (
    dataset_id INTEGER PRIMARY KEY REFERENCES research_datasets(id)
);
