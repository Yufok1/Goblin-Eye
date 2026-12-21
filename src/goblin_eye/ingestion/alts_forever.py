"""Read inspected Alts Forever SavedVariables v2 and the optional numeric export."""
from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
import logging
from pathlib import Path
import re
import threading
import time

from goblin_eye.repository import Database
from goblin_eye import diagnostics
from .base import AdapterCapability, ImportResult
from .bounded import read_file, resilient_run
from .lua_literals import LuaLiteralReader
from goblin_eye.item_instances import validate_export, import_instances
from goblin_eye.character_capture import character_realm

SOURCE_KEY = "local-alts-forever"
LIMITATIONS = (
    "Saved addon observations are not live game state; import time is not capture time.",
    "Base Alts Forever v2 omits realm/race/build; the optional character-sheet observation supplies client-reported metadata without establishing auction region or ruleset.",
    "Bank contents require visiting a banker; mail requires opening the mailbox; recipes require opening profession windows.",
    "The character updated timestamp does not independently date each inventory, gear or profession observation. Bank bankAt is retained separately.",
    "Absent fields mean unknown/unscanned. Empty mail alone does not establish a complete mailbox survey.",
    "Item links and explicit equipment slots are preserved; enchant and random-suffix interpretations are not verified for this build.",
    "Optional character-sheet, completed/active quest and login/save location observations are timestamped separately. No combat or movement telemetry or sale completion is supplied.",
)


def _integer(value, label, minimum=0, maximum=2**63-1):
    if type(value) is not int or not minimum <= value <= maximum:
        raise ValueError(f"Invalid {label}")
    return value


def _counts(value, label):
    if not isinstance(value, dict):
        raise ValueError(f"Expected {label} table")
    for item_id, count in value.items():
        _integer(item_id, f"{label} item ID", 1)
        _integer(count, f"{label} quantity", 1)


def parse_alts_file(path: Path) -> dict:
    text = read_file(path, 32 * 1024 * 1024).decode("utf-8-sig")
    reader = LuaLiteralReader(text)
    reader.skip()
    reader.expect("AltsForeverDB")
    reader.expect("=")
    root = reader.read()
    reader.skip()
    if reader.position != len(text):
        raise ValueError("Unexpected content after AltsForeverDB")
    if not isinstance(root, dict) or type(root.get("v")) is not int or root["v"] != 2:
        raise ValueError("Only inspected Alts Forever SavedVariables version 2 is supported")
    chars = root.get("chars")
    if not isinstance(chars, dict):
        raise ValueError("Missing characters table")
    validate_export(root)  # Validate every variant before any database mutation.
    for key, char in chars.items():
        if not isinstance(key, str) or not key.strip() or not isinstance(char, dict):
            raise ValueError("Invalid character identity")
        if char.get("name") != key or not isinstance(char.get("class"), str) or not char["class"]:
            raise ValueError("Character name/key mismatch or missing class")
        if char.get("faction") not in ("Horde", "Alliance", None):
            raise ValueError("Unreviewed faction")
        from goblin_eye.character_capture import validate_character_capture
        validate_character_capture(char)
        from goblin_eye.quest_capture import validate_quest_capture
        validate_quest_capture(char)
        _integer(char.get("level"), "level", 1, 1000)
        for field in ("updated", "seen", "playedAt", "bankAt"):
            if char.get(field) is not None:
                _integer(char[field], field, 1, 253402300799)
        for field in ("money", "xp", "xpMax", "rested", "played"):
            if char.get(field) is not None:
                _integer(char[field], field)
        # Equipped item level is an average. Alts Forever 1.15 saves two decimal places.
        ilvl = char.get("ilvl")
        if ilvl is not None and (type(ilvl) not in (int, float) or not 0 <= ilvl <= 2**63-1):
            raise ValueError("Invalid ilvl")
        for field in ("bags", "bank", "mail", "equip"):
            if char.get(field) is not None:
                _counts(char[field], field)
        for field in ("profs", "profMax"):
            if char.get(field) is not None:
                if not isinstance(char[field], dict):
                    raise ValueError(f"Expected {field} table")
                for name, skill in char[field].items():
                    if not isinstance(name, str) or not name:
                        raise ValueError("Invalid profession name")
                    _integer(skill, "profession skill")
        if char.get("gear") is not None:
            if not isinstance(char["gear"], dict):
                raise ValueError("Expected gear table")
            for slot, link in char["gear"].items():
                _integer(slot, "equipment slot", 1, 100)
                if link is not None and (not isinstance(link, str) or not re.search(r"\|Hitem:[1-9]\d*:", link)):
                    raise ValueError("Invalid equipment item link")
        save = char.get('goblinEyeSave')
        if save is not None:
            if not isinstance(save,dict) or any(type(save.get(k)) is not bool for k in ('gear','sheet')):
                raise ValueError('Invalid Alts export save markers')
            _integer(save.get('savedAt'), 'export save time', 1, 253402300799)
            if save.get('baseUpdated') is not None:
                _integer(save['baseUpdated'], 'export base update time', 1, 253402300799)
        capture = char.get('goblinEyeGear')
        if capture is not None:
            if not isinstance(capture,dict) or not isinstance(capture.get('slots'),dict):
                raise ValueError('Invalid exported equipment coverage')
            _integer(capture.get('capturedAt'),'gear capture time',1,253402300799)
            if set(capture['slots']) != set(range(1,20)):
                raise ValueError('Equipment coverage must include all 19 explicit slots')
            if any(v is not False and (not isinstance(v,str) or not re.search(r'\|Hitem:[1-9]\d*:',v))
                   for v in capture['slots'].values()):
                raise ValueError('Invalid covered equipment link')
        for field in ("layout", "recipes", "crafts", "reps", "duraSlots"):
            if char.get(field) is not None and not isinstance(char[field], dict):
                raise ValueError(f"Expected {field} table")
        for bag, slots in (char.get("layout") or {}).items():
            _integer(bag, "bag identifier", -100, 100)
            if not isinstance(slots, dict):
                raise ValueError("Expected bag slot table")
            for slot, packed in slots.items():
                _integer(slot, "bag slot", 0, 10000)
                _integer(packed, "packed bag slot")
        for profession, recipes in (char.get("recipes") or {}).items():
            # Newer saves store relative difficulty (0–3) for known recipes.
            if not isinstance(profession, str) or not isinstance(recipes, dict) or any(
                not isinstance(name, str) or (
                    difficulty is not True and not (type(difficulty) is int and 0 <= difficulty <= 3)
                )
                for name, difficulty in recipes.items()
            ):
                raise ValueError("Invalid learned-recipe table")
    return root


def discover_alts_files(configured: tuple[str, ...] = ()) -> list[Path]:
    from .discovery import discover_saved_files
    return discover_saved_files("AltsForever.lua", configured)


class AltsForeverAdapter:
    capability = AdapterCapability(
        key="alts_forever_savedvariables_v2", display_name="Alts Forever character observations", status="ready",
        input_types=("AltsForever.lua SavedVariables v2",),
        supplies=("character progress", "equipment links and slots", "inventory quantities and layout",
                  "professions", "reputation", "recorded bank/mail/recipes"), needs=("WoW-saved Alts Forever file",),
        documentation_url="https://www.curseforge.com/wow/addons/alts-forever",
        notes="Reviewed saved schema v2 and optional full-link numeric export v1. The base save does not identify the installed addon release. No game access.")

    def import_file(self, database: Database, path: Path) -> ImportResult:
        root = parse_alts_file(path)
        now = datetime.now(timezone.utc).isoformat()
        # Full names are unique only in the addon's account/region context. Never merge accounts by name.
        namespace = hashlib.sha256(str(path.resolve()).casefold().encode()).hexdigest()[:24]
        imported = records = 0
        checks = []
        with database.write_transaction() as connection:
            connection.execute("""INSERT INTO sources(source_key,name,source_type,url,trust_rank,notes,last_success_at)
                VALUES (?,'Alts Forever character observations','local_character_observation',?,1,?,?)
                ON CONFLICT(source_key) DO UPDATE SET last_success_at=excluded.last_success_at,last_error=NULL""",
                (SOURCE_KEY, self.capability.documentation_url, "Saved character evidence; auction workspace is configured separately.", now))
            source_id = connection.execute("SELECT id FROM sources WHERE source_key=?", (SOURCE_KEY,)).fetchone()[0]
            records += import_instances(connection,namespace,validate_export(root),now,path.resolve().as_uri())
            for name, char in root["chars"].items():
                body = json.dumps({"schema_version": 2, "character": char, "factions": root.get("factions"),
                                   "recipeInfo": root.get("recipeInfo"), "namespace": namespace},
                                  sort_keys=False, ensure_ascii=False, separators=(",", ":"))
                # Dict insertion order is stable for a WoW save; canonicalize recursively including mixed Lua keys.
                def canonical(value):
                    if isinstance(value, dict):
                        return [[type(k).__name__, k, canonical(v)] for k,v in sorted(value.items(), key=lambda p:(type(p[0]).__name__, str(p[0])))]
                    return value
                digest = hashlib.sha256(json.dumps(canonical(json.loads(body)), ensure_ascii=False, separators=(",", ":")).encode()).hexdigest()
                prior = connection.execute("SELECT id,imported_at FROM character_snapshots WHERE sha256=?", (digest,)).fetchone()
                if prior:
                    checks.append((prior[0],char,prior[1],False))
                    continue
                times=[char['updated']] if char.get('updated') else []
                times.extend(char[k]['capturedAt'] for k in ('goblinEyeCharacter','goblinEyeQuests','goblinEyeGear','goblinEyeQuestLog','goblinEyeLocation') if char.get(k))
                captured = datetime.fromtimestamp(max(times),timezone.utc).isoformat() if times else None
                identity=char.get('goblinEyeCharacter',{})
                reference = path.resolve().as_uri() + "#AltsForeverDB/chars/" + name
                snapshot_id = connection.execute("""INSERT INTO character_snapshots(character_key,name,realm,race,class_token,
                    level,source_key,source_version,game_build,imported_at,captured_at,evidence_kind,confidence,confidence_basis,
                    raw_reference,sha256,payload_json,limitations_json) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (f"alts-forever:{namespace}:{name}",name,character_realm(char)[0] or 'unknown',identity.get('race') or 'unknown',char["class"],char["level"],SOURCE_KEY,
                     "SavedVariables v2; installed addon release not recorded",identity.get('build') or 'unknown',now,captured,"observed",0.9,
                     "Direct WoW-saved addon observation; coverage and field freshness vary, not a probability.",
                     reference,digest,body,json.dumps(LIMITATIONS))).lastrowid
                checks.append((snapshot_id,char,now,True))
                for slot, link in (char.get("gear") or {}).items():
                    if link is None:
                        continue
                    item_id = int(re.search(r"\|Hitem:(\d+):", link).group(1))
                    _integer(item_id, "equipment item ID", 1)
                    connection.execute("""INSERT INTO character_item_observations
                        (snapshot_id,location,ordinal,item_id,enchant_id,random_suffix,slot_id)
                        VALUES (?,'equipped',?,?,0,0,?)""", (snapshot_id,slot,item_id,slot))
                    records += 1
                for field, location in (("bags","bag"),("bank","bank"),("mail","mail")):
                    rows = [(snapshot_id,location,item_id,quantity) for item_id,quantity in (char.get(field) or {}).items()]
                    connection.executemany("INSERT INTO character_inventory_observations VALUES (?,?,?,?)", rows)
                    records += len(rows)
                imported += 1
            if imported or records:
                connection.execute("""INSERT INTO imports(adapter_key,source_id,started_at,completed_at,status,file_name,record_count)
                    VALUES (?,?,?,?,'complete',?,?)""", (self.capability.key,source_id,now,now,str(path),records))
        for snapshot_id, char, imported_at, new in checks:
            diagnostics.capture(snapshot_id, char, (root.get('goblinEye') or {}).get('items',{}), imported_at, new=new)
        return ImportResult(self.capability.key, SOURCE_KEY, records, imported, LIMITATIONS)


class AltsForeverWatcher:
    def __init__(self, database: Database, paths: tuple[str, ...] = (), interval: int = 3, *, check_export=None):
        self.database, self.paths, self.interval = database, paths, max(3, interval)
        self.check_export = check_export
        self._next_check = time.monotonic() + 60
        self._missing = set()
        self._signatures = {}
        self._failures = {}
        self._stop = threading.Event()
        self._thread = None

    def scan_once(self):
        if self.check_export and time.monotonic() >= self._next_check:
            self._next_check = time.monotonic() + 60
            try:
                self.check_export()
            except Exception as exc:
                diagnostics.event('export_check_error', reason=diagnostics.reason(exc))
                logging.exception("Alts export setup unavailable; continuing saved-file imports")
        results = []
        paths = discover_alts_files(self.paths)
        missing = ({Path(p).resolve() for p in self.paths} | set(self._signatures)) - set(paths)
        for path in missing - self._missing:
            diagnostics.event('save_missing', file_id=diagnostics.token(path))
            self._signatures.pop(path,None)
        for path in self._missing & set(paths):
            diagnostics.event('save_returned', file_id=diagnostics.token(path))
        self._missing = missing
        for path in paths:
            signature = None
            try:
                stat = path.stat()
                signature = (stat.st_mtime_ns, stat.st_size)
                if self._signatures.get(path) == signature:
                    continue
                retry = path in self._failures
                diagnostics.event('save_import_attempt', file_id=diagnostics.token(path), retry=retry,
                                  file_saved_at=datetime.fromtimestamp(stat.st_mtime, timezone.utc).isoformat())
                results.append(AltsForeverAdapter().import_file(self.database, path))
                diagnostics.event('save_import_complete', file_id=diagnostics.token(path), recovered=retry,
                                  records=results[-1].records, snapshots=results[-1].snapshots)
                self._signatures[path] = signature
                self._failures.pop(path, None)
            except Exception as exc:
                diagnostics.event('save_import_failed', file_id=diagnostics.token(path), reason=diagnostics.reason(exc))
                failure = (signature, type(exc), str(exc))
                if self._failures.get(path) != failure:
                    logging.exception("Alts Forever saved-file import failed: %s", path)
                    self._failures[path] = failure
                with self.database.write_transaction() as connection:
                    connection.execute("""INSERT INTO sources(source_key,name,source_type,trust_rank,last_error)
                        VALUES (?,'Alts Forever character observations','local_character_observation',1,?)
                        ON CONFLICT(source_key) DO UPDATE SET last_error=excluded.last_error
                        WHERE sources.last_error IS NOT excluded.last_error""", (SOURCE_KEY,str(exc)))
        return results

    @resilient_run
    def _run(self):
        while not self._stop.is_set():
            self.scan_once()
            self._stop.wait(self.interval)

    def start(self):
        self._thread = threading.Thread(target=self._run, name="alts-forever-watcher", daemon=True)
        self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=3)
