"""Read the pinned ClassicDB base snapshot as data. Never execute dump SQL."""
from collections import defaultdict
from functools import lru_cache
import gzip
import hashlib
import io
import re

from .bounded import read_file
from .loot_catalogs import _revision

VERSION = "ClassicDB_1_12_1_z2815"
REVISION = "28ef6259c782928b08a8dc9cacf6bc02e64f2b29"
URL = f"https://raw.githubusercontent.com/cmangos/classic-db/{REVISION}/Full_DB/{VERSION}.sql.gz"
SHA256 = "4f92db520868ab4e566726f68b5b2e380ae781209beaf22237b4f7f04600d0c0"
METHODS = {"creature_loot_template": "corpse", "reference_loot_template": "reference",
           "skinning_loot_template": "skinning", "pickpocketing_loot_template": "pickpocket"}
NPC_COLUMNS = "Entry Name Faction MinLootGold MaxLootGold LootId SkinningLootId PickpocketLootId".split()
RULE_COLUMNS = "entry item ChanceOrQuestChance groupid mincountOrRef maxcount condition_id".split()
TOKEN = re.compile(r"""('(?:\\.|[^'\\])*'|NULL|-?[0-9]+(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?)([,\)])""")
LIMITS = ("Classic 1.12.1 base snapshot, stock 1x rates, solo corpse, unconditional vendor value. "
          "Equal-chance draws use uniform weights; inventory eligibility, duplicate suppression, "
          "historical patches and Forever server overrides are outside this model.")


def dump_rows(body, projection=None):
    if projection is None:
        projection = {**dict.fromkeys(METHODS, RULE_COLUMNS), "creature_template": NPC_COLUMNS}
    columns = {}
    with gzip.open(io.BytesIO(body), "rt", encoding="utf8") as f:
        for line in f:
            create = re.match(r"CREATE TABLE `(\w+)`", line)
            if create and create[1] in projection:
                names = []
                for line in f:
                    if line.startswith(")"):
                        break
                    col = re.match(r"\s+`(\w+)`", line)
                    if col:
                        names.append(col[1])
                columns[create[1]] = [names.index(n) for n in projection[create[1]]]
            insert = re.match(r"INSERT INTO `(\w+)` VALUES ", line)
            if not insert or insert[1] not in columns:
                continue
            pos = insert.end()
            while line[pos] == "(":
                pos += 1
                fields = []
                while True:
                    match = TOKEN.match(line, pos)
                    if not match:
                        raise ValueError(f"Unsupported SQL literal in {insert[1]}")
                    fields.append(match[1])
                    pos = match.end()
                    if match[2] == ")":
                        break
                yield insert[1], [fields[i] for i in columns[insert[1]]]
                if line[pos] == ";":
                    break
                if line[pos:pos+2] != ",(":
                    raise ValueError("Unexpected dump tuple separator")
                pos += 1


def weights(rows):
    """Expected stack or reference rolls per template invocation, by original row."""
    groups = defaultdict(list)
    for index, (_, chance, group, low, high, cond) in enumerate(rows):
        groups[group].append((index, chance, low, high, cond))
    units = [0.] * len(rows)
    gaps = set()
    for group, entries in groups.items():
        # An unresolved condition changes the pool. Omit the whole affected group.
        if group and any(cond or chance < 0 for _, chance, _, _, cond in entries):
            gaps.add("conditional_group")
            continue
        total = sum(chance for _, chance, _, _, _ in entries) if group else 0
        if total > 100.00001:
            gaps.add("overfull_randomized_group")
            continue
        equal = sum(chance == 0 for _, chance, _, _, _ in entries)
        for i, chance, low, high, cond in entries:
            if chance < 0 or cond:
                gaps.add("quest_or_condition")
                continue
            pct = (max(0., 100-total) / equal) if group and chance == 0 else chance
            units[i] = pct / 100 * (high if low < 0 else (low + high) / 2)
    return units, gaps


def import_classic(database, path):
    body = read_file(path)
    if hashlib.sha256(body).hexdigest() != SHA256:
        raise ValueError(f"Expected {VERSION} from {URL} with SHA-256 {SHA256}")
    with database.transaction() as c:
        if c.execute("SELECT 1 FROM research_datasets WHERE dataset_key='classic-world' AND sha256=? AND active=1", (SHA256,)).fetchone():
            return {"already_imported": True}
    creatures = []
    tables = defaultdict(list)
    for table, fields in dump_rows(body):
        if table == "creature_template":
            entry, quoted, *numbers = fields
            name = re.sub(r"\\(.)", r"\1", quoted[1:-1])
            creatures.append((int(entry), name, *map(int, numbers)))
        else:
            entry, item, chance, group, low, high, condition = fields
            tables[METHODS[table], int(entry)].append((int(item), float(chance), int(group),
                                                        int(low), int(high), int(condition)))
    rules, links, gaps = [], defaultdict(list), defaultdict(set)
    for key, rows in tables.items():
        units, gaps[key] = weights(rows)
        for row, unit in zip(rows, units):
            rules.append((*key, *row, unit))
            if row[3] < 0 and unit:
                links[key].append((("reference", -row[3]), unit))

    @lru_cache(None)
    def paths(key, ancestors=()):
        result = defaultdict(float)
        if key in ancestors or key not in tables:
            return {}, {"missing_or_cyclic_reference"}
        result[key] = 1.
        missing = set(gaps[key])
        for target, factor in links[key]:
            children, issues = paths(target, (*ancestors, key))
            missing.update(issues)
            for child, rolls in children.items():
                result[child] += factor * rolls
        return result, missing

    with database.write_transaction() as c:
        dataset = _revision(c, body=body, key="cmangos-classic-db", name="CMaNGOS ClassicDB",
                            url=URL, dataset="classic-world", version=VERSION, build="Classic 1.12.1",
                            manifest={"commit": REVISION, "attribution": "CMaNGOS ClassicDB contributors",
                                      "scope": "published base dump without subsequent SQL updates"},
                            limitations=[LIMITS], content_type="application/gzip")
        if dataset is None:
            return {"already_imported": True}
        c.executemany("INSERT INTO classic_npc VALUES (?,?,?,?,?,?,?,?,?)",
                      ((dataset, *row) for row in creatures))
        from .classic_profiles import install_profiles
        install_profiles(c, dataset, body)
        c.executemany("INSERT INTO classic_loot_rule VALUES (?,?,?,?,?,?,?,?,?,?)",
                      ((dataset, *row) for row in rules))
        for key in tables:
            resolved, missing = paths(key)
            c.executemany("INSERT INTO classic_loot_path VALUES (?,?,?,?,?,?)",
                          ((dataset, *key, *target, factor) for target, factor in resolved.items()))
            c.executemany("INSERT INTO classic_loot_gap VALUES (?,?,?,?)",
                          ((dataset, *key, reason) for reason in missing))
    return {"creature_templates": len(creatures), "rules": len(rules), "sha256": SHA256}
