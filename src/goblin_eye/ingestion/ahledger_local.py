"""Inspected AHledger DB v2 scan section only; no settings, bags, or telemetry import."""
from __future__ import annotations

from .bounded import read_file, read_stream, resilient_run

from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import threading
import time
from goblin_eye.auction_policy import policy, local_market, market_profile, matches_profile

from goblin_eye.repository import Database
from .auctionator import discover_auctionator_files
from .base import AdapterCapability, ImportResult
from .lua_literals import LuaLiteralReader

SOURCE_KEY = "local-ahledger"
REQUIRED_SCAN_FIELDS = frozenset(("realm", "faction", "region", "ts", "build", "addon", "full", "count", "data"))
# AHledger 0.15.1 records how it obtained a realm name. A realm-less scan can
# carry a chosen ruleset, which does not identify the local realm.
OPTIONAL_SCAN_FIELDS = frozenset(("server", "realmBy", "ruleset"))
LIMITATIONS = (
    "Zero buyout means no buyout, not a free item. The bid field is retained as supplied by the addon.",
    "The source claims a full scan but does not retain its skipped-row count; completeness is unverified.",
    "Gear suffixes, variants, sellers and persistent auction IDs are absent; identical rows remain separate listings.",
    "Time-left values are source category codes, not exact expiration times. Listings do not establish completed sales.",
)


def parse_scan_file(path: Path) -> list[dict]:
    if path.stat().st_size > 50_000_000:
        raise ValueError("Saved scan exceeds supported file size")
    text = read_file(path, 50_000_000).decode("utf-8-sig")
    if not re.match(r"\s*AHledgerDB\s*=\s*\{", text):
        raise ValueError("Missing AHledgerDB root")
    versions = re.findall(r'^\["version"\]\s*=\s*(\d+),?\s*$', text, re.MULTILINE)
    if versions != ["2"]:
        raise ValueError("Only inspected AHledger database version 2 is supported")
    matches = list(re.finditer(r'^\["scans"\]\s*=\s*', text, re.MULTILINE))
    if len(matches) != 1:
        raise ValueError("Expected a single AHledger scans section")
    reader = LuaLiteralReader(text, matches[0].end())
    section = reader.read()
    if not isinstance(section, dict) or set(section) != set(range(1, len(section) + 1)):
        raise ValueError("Expected sequential saved scans")
    scans = []
    for raw in section.values():
        if not isinstance(raw, dict) or not REQUIRED_SCAN_FIELDS <= raw.keys() <= REQUIRED_SCAN_FIELDS | OPTIONAL_SCAN_FIELDS:
            raise ValueError("Unreviewed scan schema")
        if type(raw["ts"]) is not int or raw["ts"] <= 0 or type(raw["count"]) is not int or raw["count"] <= 0:
            raise ValueError("Invalid scan timestamp or count")
        if type(raw["full"]) is not bool:
            raise ValueError("Invalid completeness claim")
        if any(not isinstance(raw[key], str) for key in ("realm", "faction", "region", "build", "addon", "data")):
            raise ValueError("Invalid scan text field")
        if any(not raw[key].strip() for key in ("build", "addon", "data")):
            raise ValueError("Missing scan build, addon or auction data")
        if raw["faction"] not in ("Alliance", "Horde", "unknown") and raw["faction"].strip():
            raise ValueError("Unexpected faction value")
        if "server" in raw and (type(raw["server"]) is not int or not 0 < raw["server"] < 2**63):
            raise ValueError("Invalid AHledger server number")
        if "realmBy" in raw and (raw["realmBy"] not in ("server", "records") or not raw["realm"].strip()):
            raise ValueError("Invalid AHledger realm provenance")
        if "ruleset" in raw and (raw["ruleset"] not in ("normal", "pvp", "rp", "rppvp", "hardcore") or raw["realm"].strip()):
            raise ValueError("Invalid AHledger realm-less ruleset")
        rows = []
        for token in raw["data"].split(";"):
            if not re.fullmatch(r"\d+:\d+:\d+:\d+:[0-4]", token):
                raise ValueError("Unsupported packed auction row")
            row = tuple(int(value) for value in token.split(":"))
            if row[0] <= 0 or row[1] <= 0 or any(value > 2**63 - 1 for value in row):
                raise ValueError("Invalid item, quantity or integer overflow")
            rows.append(row)
        if len(rows) != raw["count"]:
            raise ValueError("Auction row count does not match saved scan count")
        scans.append({"source": raw, "rows": rows})
    return scans


def missing_market_identity(raw):
    """An unidentified scan cannot be attributed to the selected local market.

    Preserve the raw header verbatim. An empty realm is emitted by inspected
    AHledger releases when the client cannot supply it; neither the file's
    other scans nor the configured profile establish this scan's realm.
    """
    return tuple(key for key in ('realm', 'faction')
                 if not raw[key].strip() or raw[key].strip().casefold() == 'unknown')


class LocalAHLedgerAdapter:
    economic_period = "unknown"
    history_limit = 0
    capability = AdapterCapability(
        key="ahledger_saved_scans_v2", display_name="Local AHledger auction rows", status="ready",
        input_types=("AHledger.lua database v2 scan section",),
        supplies=("individual auction rows", "stack quantities", "buyout and bid amounts", "scan identity and timestamp"),
        needs=("real saved AHledger scan",), documentation_url="https://www.curseforge.com/wow/addons/ahledger",
        notes="Reviewed saved scan schema v2, including AHledger 0.15.1's server, realm provenance and realm-less ruleset fields. No uploads, inventory or settings import. Completeness is unverified.")

    def import_file(self, database: Database, path: Path) -> ImportResult:
        # Taken before reading: a save that lands mid-import stays visibly pending.
        modified = datetime.fromtimestamp(path.stat().st_mtime, timezone.utc).isoformat()
        scans = parse_scan_file(path)
        now = datetime.now(timezone.utc).isoformat()
        count, imported, skipped = 0, 0, 0
        unidentified = []
        with database.write_transaction() as connection:
            connection.execute("""INSERT INTO sources(source_key,name,source_type,url,trust_rank,notes,last_success_at)
                VALUES (?, 'Local AHledger scans', 'local_addon', ?, 1, ?, ?)
                ON CONFLICT(source_key) DO UPDATE SET last_success_at=excluded.last_success_at,last_error=NULL""",
                (SOURCE_KEY,self.capability.documentation_url,"Only saved auction scans; region unknown remains unknown; no transactions.",now))
            source_id = connection.execute("SELECT id FROM sources WHERE source_key=?",(SOURCE_KEY,)).fetchone()[0]
            # Establish an unset profile from the newest eligible source scan.
            # Afterwards, other saved realms/factions are skipped independently.
            for scan in sorted(scans, key=lambda scan: scan['source']['ts'], reverse=True):
                raw = scan["source"]
                captured = datetime.fromtimestamp(raw["ts"],timezone.utc).isoformat()
                body = json.dumps(raw,sort_keys=True,separators=(",",":"),ensure_ascii=False).encode("utf-8")
                digest = hashlib.sha256(body).hexdigest()
                p = policy(connection)
                if p and datetime.fromisoformat(captured) <= datetime.fromisoformat(p['reset_at']):
                    continue
                missing = missing_market_identity(raw)
                if missing:
                    unidentified.append((captured, missing))
                    continue
                if not matches_profile(market_profile(connection), faction=raw['faction'],
                                       region=raw['region'], realm=raw['realm']):
                    skipped += 1
                    continue
                market_id = local_market(connection,source_id,now,raw['build'], faction=raw['faction'], region=raw['region'], realm=raw['realm'])
                external_id = f"ahledger-local:{raw['ts']}:{digest}"
                if connection.execute("SELECT 1 FROM snapshots WHERE external_id=?",(external_id,)).fetchone():
                    continue
                # A saved file may still contain scans outside the retained window.
                if self.history_limit and connection.execute("""SELECT 1 FROM snapshots
                        WHERE source_id=? AND market_id=? AND captured_at>=?
                        LIMIT 1 OFFSET ?""", (source_id, market_id, captured, self.history_limit-1)).fetchone():
                    continue
                reference = path.resolve().as_uri()+f"#scan/{raw['ts']}/{digest}"
                cursor = connection.execute("""INSERT INTO snapshots(external_id,market_id,captured_at,source_id,game_build,
                    is_complete,confidence,evidence_kind,raw_reference,imported_at,source_complete_claim)
                    VALUES (?,?,?,?,?,0,0.9,'observed',?,?,?)""",
                    (external_id,market_id,captured,source_id,raw["build"],reference,now,int(raw["full"])))
                snapshot_id = cursor.lastrowid
                connection.execute("UPDATE snapshots SET economic_period=? WHERE id=?",(self.economic_period,snapshot_id))
                connection.executemany("""INSERT INTO auction_rows(snapshot_id,ordinal,item_id,quantity,buyout_copper,bid_copper,time_left_code)
                    VALUES (?,?,?,?,?,?,?)""", ((snapshot_id,index,*row) for index,row in enumerate(scan["rows"],1)))
                connection.execute("""INSERT OR IGNORE INTO source_documents(source_id,url,retrieved_at,content_type,sha256,body)
                    VALUES (?,?,?,'application/json',?,?)""",(source_id,reference,now,digest,body))
                count += len(scan["rows"])
                imported += 1
            if imported:
                if self.history_limit:
                    expired = connection.execute("""SELECT id,raw_reference FROM snapshots
                        WHERE source_id=? AND market_id=? ORDER BY captured_at DESC,id DESC
                        LIMIT -1 OFFSET ?""", (source_id, market_id, self.history_limit)).fetchall()
                    for old in expired:
                        connection.execute("DELETE FROM auction_rows WHERE snapshot_id=?", (old['id'],))
                        connection.execute("DELETE FROM snapshots WHERE id=?", (old['id'],))
                        connection.execute("""DELETE FROM source_documents WHERE source_id=? AND url=?
                            AND NOT EXISTS (SELECT 1 FROM snapshots WHERE raw_reference=?)""",
                            (source_id,old['raw_reference'],old['raw_reference']))
                connection.execute("""INSERT INTO imports(adapter_key,source_id,started_at,completed_at,status,file_name,record_count)
                    VALUES (?,?,?,?,'complete',?,?)""",(self.capability.key,source_id,now,
                    datetime.now(timezone.utc).isoformat(),str(path),count))
            # Source health compares this file time with the file on disk to report a pending import.
            connection.execute("""INSERT INTO watched_files(path,adapter_key,last_modified_at,last_hash,
                last_import_at,last_status,last_error) VALUES (?,?,?,NULL,?,'complete',NULL)
                ON CONFLICT(path) DO UPDATE SET adapter_key=excluded.adapter_key,
                last_modified_at=excluded.last_modified_at,last_hash=NULL,
                last_import_at=excluded.last_import_at,last_status='complete',last_error=NULL""",
                (str(path),self.capability.key,modified,datetime.now(timezone.utc).isoformat()))
            identity_warning = ''
            if unidentified:
                examples = '; '.join(f'{captured}: missing {", ".join(fields)}'
                                     for captured, fields in unidentified[:5])
                identity_warning = (f'Skipped {len(unidentified)} scan(s) with missing realm/faction identity '
                                    f'({examples}). No market was inferred for them. '
                                    'Original scans remain in the saved addon file. ')
            connection.execute('UPDATE sources SET notes=? WHERE id=?',
                (f'Only saved auction scans; capture identity is source-reported. Latest file: {imported} new scan(s), {skipped} other-market scan(s) skipped. '
                 + identity_warning + 'No transactions.', source_id))
        notes = LIMITATIONS + ((f'Skipped {skipped} scan(s) from other market profiles; use a separate installation for them.',) if skipped else ())
        if identity_warning:
            notes += (identity_warning.strip(),)
        return ImportResult(self.capability.key,SOURCE_KEY,count,imported,notes)


def discover_local_scans(configured: tuple[str,...] = ()) -> list[Path]:
    from .discovery import discover_saved_files
    candidates = {Path(path) for path in configured}
    candidates.update(path.with_name("AHledger.lua") for path in discover_auctionator_files())
    return discover_saved_files("AHledger.lua", candidates)


class LocalAHLedgerWatcher:
    def __init__(self,database:Database,paths:tuple[str,...]=(),interval:int=3):
        self.database,self.paths,self.interval = database,paths,max(3,interval)
        self._signatures = {}
        self._failures = {}
        self._reported_errors = {}
        self._stop = threading.Event()
        self._thread = None

    def scan_once(self):
        results = []
        for path in discover_local_scans(self.paths):
            signature = None
            key = str(path)
            try:
                stat = path.stat()
                signature = (stat.st_mtime_ns,stat.st_size)
                if self._signatures.get(key) == signature:
                    continue
                failed = self._failures.get(key)
                if failed and failed[0] == signature and time.monotonic() < failed[3]:
                    continue
                adapter = LocalAHLedgerAdapter()
                from goblin_eye import diagnostics
                diagnostics.event('local_ahledger_attempt', retry=bool(failed))
                adapter.economic_period = getattr(self,"economic_period","unknown")
                adapter.history_limit = getattr(self, "history_limit", 0)
                results.append(adapter.import_file(self.database,path))
                diagnostics.event('local_ahledger_complete', recovered=bool(failed))
                self._signatures[key] = signature
                self._failures.pop(key, None)
                self._reported_errors.pop(key, None)
            except Exception as exc:
                import logging
                from goblin_eye import diagnostics
                diagnostics.event('local_ahledger_failed', reason=diagnostics.reason(exc))
                failed = self._failures.get(key)
                failure = (signature, type(exc), str(exc))
                self._failures[key] = (*failure, time.monotonic() + max(60, self.interval))
                # Retain the error in Source health, without parsing, logging
                # and rewriting it on every 3-second poll of an unchanged file.
                if not failed or failed[:3] != failure:
                    logging.exception("Source path failed: %s; unchanged files retry after at least 60 seconds", path)
                if self._reported_errors.get(key) == failure:
                    continue
                try:
                    with self.database.write_transaction() as connection:
                        connection.execute("""INSERT INTO sources(source_key,name,source_type,trust_rank,last_error)
                            VALUES (?,'Local AHledger scans','local_addon',1,?)
                            ON CONFLICT(source_key) DO UPDATE SET last_error=excluded.last_error""", (SOURCE_KEY,str(exc)))
                        connection.execute("""INSERT INTO watched_files(path,adapter_key,last_status,last_error)
                            VALUES (?,?,'error',?) ON CONFLICT(path) DO UPDATE SET
                            last_status='error',last_error=excluded.last_error""",
                            (key,LocalAHLedgerAdapter.capability.key,str(exc)))
                    self._reported_errors[key] = failure
                except Exception:
                    logging.exception("Could not record source error")
        return results


    @resilient_run
    def _run(self):
        while not self._stop.is_set():
            try:
                self.scan_once()
            except Exception as exc:
                with self.database.write_transaction() as connection:
                    connection.execute("""INSERT INTO sources(source_key,name,source_type,trust_rank,last_error)
                        VALUES (?,'Local AHledger scans','local_addon',1,?)
                        ON CONFLICT(source_key) DO UPDATE SET last_error=excluded.last_error""",(SOURCE_KEY,str(exc)))
            self._stop.wait(self.interval)

    def start(self):
        self._thread = threading.Thread(target=self._run,name="local-ahledger-watcher",daemon=True)
        self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=3)
