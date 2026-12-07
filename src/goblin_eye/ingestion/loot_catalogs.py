"""Import published Forever catalog files without executing addon code."""
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path

from goblin_eye.repository import Database
from goblin_eye.validation import integer, text
from goblin_eye.world_labels import ZONE_NAMES
from .base import AdapterCapability, ImportResult
from .bounded import read_file


DROP_TABLES = "drop-tables-shared"
EVERLOOK = "everlookdb-catalog"
DROP_TABLES_URL = "https://github.com/valcheffnet/DropTables"
SHARED_URL = DROP_TABLES_URL + "/blob/main/data/shared.json"
EVERLOOK_URL = "https://everlookdb.com/data.html"
DROP_LIMITATIONS = (
    "Drop Tables merges, scales and rounds contributor samples. Some missing kill, empty corpse, coin or stack counts are modeled upstream.",
    "The export mixes observation builds and includes legacy beta contributions. Instance difficulty is unavailable.",
    "Loot windows omit unlooted corpses in some sources. Quest items, pickpocketing and container contents are outside this export.",
    "A zero published coin total does not distinguish confirmed zero from unavailable coin observations.",
)
NPC_LIMITATIONS = (
    "This roster mixes client IDs and source-attributed creature metadata. A roster entry does not establish current spawns, combat eligibility or loot.",
)
ITEM_LIMITATIONS = (
    "These are build-labelled client item catalog prices in copper. Item IDs do not identify random suffix variants.",
)


def _object(value, label):
    if not isinstance(value, dict):
        raise ValueError(f"{label} must be a JSON object")
    return value


def _id(value):
    if not isinstance(value, str) or not value.isascii() or not value.isdecimal() or len(value) > 16:
        raise ValueError("Expected a positive decimal ID")
    result = integer(int(value), "ID", 1)
    if str(result) != value:
        raise ValueError("Expected a canonical decimal ID")
    return result


def _count(row, key, maximum=None):
    return integer(row.get(key), key) if maximum is None else integer(row.get(key), key, 0, maximum)


def _optional_integer(row, key, minimum=0):
    value = row.get(key)
    return None if value is None else integer(value, key, minimum)


def _revision(c, *, body, key, name, url, dataset, version, build, manifest, limitations,
              content_type="application/json"):
    retrieved = datetime.now(timezone.utc).isoformat()
    digest = hashlib.sha256(body).hexdigest()
    c.execute("""INSERT INTO sources(source_key,name,source_type,url,trust_rank,last_success_at)
        VALUES (?,?,'community',?,4,?) ON CONFLICT(source_key) DO UPDATE
        SET last_success_at=excluded.last_success_at,last_error=NULL""", (key, name, url, retrieved))
    source_id = c.execute("SELECT id FROM sources WHERE source_key=?", (key,)).fetchone()[0]
    existing = c.execute("""SELECT id FROM research_datasets
        WHERE source_id=? AND dataset_key=? AND sha256=?""", (source_id, dataset, digest)).fetchone()
    if existing:
        return None
    doc_id = c.execute("""INSERT INTO source_documents(source_id,url,retrieved_at,content_type,sha256,body)
        VALUES (?,?,?,?,?,?) RETURNING id""", (source_id, url, retrieved, content_type, digest, body)).fetchone()[0]
    c.execute("UPDATE research_datasets SET active=0 WHERE source_id=? AND dataset_key=? AND active=1",
              (source_id, dataset))
    return c.execute("""INSERT INTO research_datasets(source_id,dataset_key,sha256,source_version,game_build,
        retrieved_at,confidence,evidence_kind,manifest_json,limitations_json)
        VALUES (?,?,?,?,?,?,?,'extracted',?,?) RETURNING id""",
        (source_id, dataset, digest, version, build, retrieved, 0.7,
         json.dumps({**manifest, "document_id": doc_id}), json.dumps(limitations))).fetchone()[0]


def _outcomes(value, denominator):
    outcomes = []
    for item_key, item in _object(value, "items").items():
        item = _object(item, "item counts")
        drops = _count(item, "drops", denominator)
        if not drops:
            raise ValueError("An item outcome must have a positive drop count")
        quantity = integer(item.get("qty"), "qty", drops)
        minimum = _optional_integer(item, "min", 1)
        maximum = _optional_integer(item, "max", 1)
        if minimum is not None and maximum is not None and minimum > maximum:
            raise ValueError("Item stack minimum exceeds maximum")
        outcomes.append((_id(item_key), drops, quantity, minimum, maximum))
    return outcomes


def _store_sample(c, dataset_id, npc_id, method, size, kills, lootable, opened, copper, coin_drops,
                  lineage, reference, items):
    sample_id = c.execute("""INSERT INTO mob_loot_samples(dataset_id,npc_id,method,group_size,
        reported_kills,reported_lootable,sampled_corpses,reported_coin_copper,coin_drops,lineage_json,raw_reference)
        VALUES (?,?,?,?,?,?,?,?,?,?,?) RETURNING id""",
        (dataset_id, npc_id, method, size, kills, lootable, opened, copper, coin_drops,
         json.dumps(lineage), reference)).fetchone()[0]
    c.executemany("""INSERT INTO mob_loot_items(sample_id,item_id,drops,quantity,min_stack,max_stack)
        VALUES (?,?,?,?,?,?)""", ((sample_id, *item) for item in items))
    c.executemany("""INSERT OR IGNORE INTO acquisition_facts(dataset_id,item_id,method,entity_type,entity_id,
        quest_condition,choice_reward,evidence_basis,raw_reference)
        VALUES (?,?,?,'npc',?,0,0,'forever_community',?)""",
        ((dataset_id, item[0], method, npc_id, reference.split("/buckets/")[0]) for item in items))


class DropTablesAdapter:
    capability = AdapterCapability(
        DROP_TABLES, "Drop Tables shared loot", "ready", ("data/shared.json",),
        ("NPC IDs", "corpse and skinning counts", "copper and item quantities"),
        ("downloaded Drop Tables shared export",), SHARED_URL,
    )

    def import_file(self, database: Database, path: Path) -> ImportResult:
        body = read_file(path)
        doc = _object(json.loads(body), "Drop Tables export")
        if doc.get("license") != "CC-BY-SA-4.0" or not isinstance(doc.get("imports"), list):
            raise ValueError("Unrecognized Drop Tables export or missing data license")
        imports = [_object(record, "upstream import") for record in doc["imports"]]
        for record in imports:
            for key in ("id", "url", "license"):
                text(record.get(key), f"upstream {key}", 1024)
        attribution = text(doc.get("attribution"), "attribution")
        built = datetime.fromtimestamp(integer(doc.get("built"), "built", 1, 253402300799), timezone.utc)
        mobs = _object(doc.get("mobs"), "mobs")
        with database.write_transaction() as c:
            dataset_id = _revision(c, body=body, key=DROP_TABLES, name="Drop Tables shared loot",
                url=SHARED_URL, dataset="shared", version=built.isoformat(), build=None,
                manifest={"attribution": attribution, "license": doc["license"],
                          "license_url": DROP_TABLES_URL + "/blob/main/LICENSE-DATA", "imports": imports},
                limitations=DROP_LIMITATIONS)
            if dataset_id is None:
                return ImportResult(DROP_TABLES, DROP_TABLES, 0, 0, ("Dataset already imported.",))
            for npc_key, mob in mobs.items():
                npc_id = _id(npc_key)
                mob = _object(mob, "mob")
                reference = f"{SHARED_URL}#mobs/{npc_id}"
                attributes = {
                    "min_level": _optional_integer(mob, "minLevel", 1),
                    "max_level": _optional_integer(mob, "maxLevel", 1),
                    "ui_map_ids": [_id(key) for key in _object(mob.get("maps"), "maps") if key != "0"],
                    "combat_evidence": "sampled_loot_or_kills",
                }
                name = mob.get("name")
                if name is not None:
                    text(name, "mob name")
                lineage = _object(mob.get("from"), "mob lineage")
                c.execute("""INSERT INTO world_entity_facts(dataset_id,entity_type,entity_id,name,attributes_json,raw_reference)
                    VALUES (?,'npc',?,?,?,?)""", (dataset_id, npc_id, name, json.dumps(attributes), reference))
                for bucket_key, bucket in _object(mob.get("buckets"), "buckets").items():
                    size = integer(_id(bucket_key), "group size", 1, 5)
                    bucket = _object(bucket, "bucket")
                    kills = integer(bucket.get("kills"), "kills", 1)
                    lootable = _count(bucket, "lootable", kills)
                    opened = _count(bucket, "opened", lootable)
                    money = bucket.get("money")
                    copper = coin_drops = None
                    if money is not None:
                        money = _object(money, "money")
                        copper = _count(money, "copper")
                        coin_drops = _count(money, "drops", opened)
                        if bool(copper) != bool(coin_drops):
                            raise ValueError("Positive coin counts and copper totals must agree")
                    _store_sample(c, dataset_id, npc_id, "drop", size, kills, lootable, opened, copper, coin_drops,
                                  lineage, f"{reference}/buckets/{size}", _outcomes(bucket.get("items"), opened))
                if "skins" in mob:
                    skin = _object(mob["skins"], "skins")
                    skinned = integer(skin.get("skinned"), "skinned", 1)
                    _store_sample(c, dataset_id, npc_id, "skinning", 0, None, None, skinned, None, None,
                                  _object(skin.get("from"), "skinning lineage"), reference + "/skins",
                                  _outcomes(skin.get("items"), skinned))
        return ImportResult(DROP_TABLES, DROP_TABLES, len(mobs), 0, DROP_LIMITATIONS)


class EverlookCatalogAdapter:
    capability = AdapterCapability(
        EVERLOOK, "EverlookDB Forever catalogs", "ready", ("items.json", "npcs.json"),
        ("versioned NPC roster", "vendor prices in copper", "item binding and stack metadata"),
        ("downloaded EverlookDB Forever exports",), EVERLOOK_URL,
    )

    def import_file(self, database: Database, path: Path) -> ImportResult:
        body = read_file(path)
        doc = _object(json.loads(body), "EverlookDB export")
        table = doc.get("table")
        rows = doc.get("data")
        if table not in ("items", "npcs") or not isinstance(rows, list) or not rows:
            raise ValueError("Expected an EverlookDB items or NPC catalog")
        build = text(doc.get("build"), "catalog build", 64)
        source = text(doc.get("source"), "catalog attribution", 2048)
        url = f"https://everlookdb.com/downloads/{table}.json"
        limitations = NPC_LIMITATIONS if table == "npcs" else ITEM_LIMITATIONS
        kind = "npc" if table == "npcs" else "item"
        zone_ids = {name.casefold(): map_id for map_id, name in ZONE_NAMES.items()}
        with database.write_transaction() as c:
            dataset_id = _revision(c, body=body, key=EVERLOOK, name="EverlookDB Forever catalogs", url=url,
                dataset=table, version=build, build=build, manifest={"attribution": source}, limitations=limitations)
            if dataset_id is None:
                return ImportResult(EVERLOOK, EVERLOOK, 0, 0, ("Dataset already imported.",))
            for value in rows:
                row = _object(value, "catalog record")
                entity_id = integer(row.get("id"), "catalog ID", 1)
                name = text(row.get("name"), "catalog name")
                reference = text(row.get("url"), "catalog URL", 1024)
                if not reference.startswith(f"https://everlookdb.com/{kind}/{entity_id}/"):
                    raise ValueError("Catalog URL does not match its row")
                if kind == "npc":
                    sells = row.get("sells")
                    if isinstance(sells, str):
                        sells = int(bool(sells.strip()) and sells.strip() != "0")
                    c.execute("INSERT INTO catalog_npc_services VALUES (?,?,?,?,?)",
                              (dataset_id, entity_id, sells, row.get("trains"), row.get("services")))
                    zone = row.get("zone") or None
                    rank = {"normal": 0, "elite": 1, "rareelite": 2, "boss": 3, "rare": 4}.get(row.get("classification"))
                    attributes = {
                        "min_level": _optional_integer(row, "level") or None,
                        "max_level": _optional_integer(row, "maxlevel") or None,
                        "rank": rank, "creature_type": row.get("type") or None, "catalog_kind": row.get("kind") or None,
                        "creature_family": row.get("family") or None, "display_id": row.get("display") or None,
                        "catalog_metadata_source": row.get("evidence"), "zone_name": zone,
                        "ui_map_id": zone_ids.get(zone.casefold()) if isinstance(zone, str) else None,
                    }
                else:
                    c.execute("INSERT INTO catalog_loot_hints VALUES (?,?,?,?,?)",
                              (dataset_id, entity_id, row.get("source"), row.get("source_ids"), row.get("droprate")))
                    attributes = {"vendor_sell_copper": _optional_integer(row, "sell"), "quality": row.get("quality")}
                    binds = row.get("binds")
                    c.execute("""INSERT INTO item_vendor_prices(dataset_id,item_id,vendor_sell_copper,
                        category,quality,binds,max_stack,raw_reference) VALUES (?,?,?,?,?,?,?,?)""",
                        (dataset_id, entity_id, attributes["vendor_sell_copper"], row.get("category"),
                         attributes["quality"], binds if isinstance(binds, str) else None,
                         _optional_integer(row, "stack") or None, reference))
                c.execute("""INSERT INTO world_entity_facts(dataset_id,entity_type,entity_id,name,attributes_json,raw_reference)
                    VALUES (?,?,?,?,?,?)""", (dataset_id, kind, entity_id, name, json.dumps(attributes), reference))
        return ImportResult(EVERLOOK, EVERLOOK, len(rows), 0, limitations)
