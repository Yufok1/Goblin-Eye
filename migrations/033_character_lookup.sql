-- Resolve the latest character, historical quest cache and exact-link
-- variants from index entries before loading any SavedVariables payloads.
CREATE INDEX idx_character_capture ON character_snapshots(character_key,captured_at DESC,id DESC);
CREATE INDEX idx_quest_capture ON character_quest_snapshots(
    namespace,character_name,file_saved_at DESC,id DESC,imported_at);
CREATE INDEX idx_instance_version ON item_instance_facts(
    item_id,namespace,item_string,game_build,captured_at DESC,id DESC,imported_at);
