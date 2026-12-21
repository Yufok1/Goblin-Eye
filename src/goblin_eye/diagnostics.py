"""Bounded dashboard diagnostics. Never record raw addon data, paths or exceptions."""
import hashlib
import json
import logging
from logging.handlers import RotatingFileHandler
import re
from datetime import datetime, timezone


_log = logging.getLogger('goblin_eye.diagnostics')
_log.propagate = False
_log.setLevel(logging.INFO)


def start(directory, *, max_bytes=5 * 1024 * 1024, backups=4):
    stop()
    try:
        directory.mkdir(parents=True, exist_ok=True)
        handler = RotatingFileHandler(directory / 'diagnostics.jsonl', maxBytes=max_bytes,
                                      backupCount=backups, encoding='utf-8')
        _log.addHandler(handler)
        event('dashboard_start')
    except OSError:
        logging.exception('Could not start persistent diagnostics. Imports will continue.')


def stop():
    for handler in list(_log.handlers):
        _log.removeHandler(handler)
        handler.close()


def event(name, **fields):
    if not _log.handlers:
        return
    try:
        row = dict(at=datetime.now(timezone.utc).isoformat(), event=name, **fields)
        _log.info(json.dumps(row, separators=(',', ':'), allow_nan=False))
    except Exception:
        logging.warning('Diagnostic event could not be written: %s', name)


def token(value):
    return hashlib.sha256(str(value).casefold().encode()).hexdigest()[:12]


def reason(error):
    """Extract only known diagnostic labels, never arbitrary input or filesystem paths."""
    text = str(error)
    for label, pattern in (
        ('public_price_schema', r'Unsupported AHledger price row: expected [\d,+ or]+ fields, got \d+'),
        ('auctionator_parts', r'Invalid Auctionator serialized parts'),
        ('unreviewed_release', r'Unreviewed Alts Forever version \d+\.\d+\.\d+'),
        ('manifest', r'manifest|load order'),
        ('scanner_contract', r'scanner contract'),
        ('foreign_exporter', r'Foreign GoblinEyeExport'),
        ('concurrent_change', r'changed during'),
        ('missing_file', r'WinError 2\]|No such file|cannot find the file'),
        ('permission', r'Access is denied|Permission denied'),
        ('locked', r'database is locked'),
        ('item_export', r'item link|equipment|item stat|item export|variant|tooltip'),
        ('sheet', r'character sheet|character stat|talent|buff|save markers'),
        ('schema', r'schema|version|unsupported'),
        ('invalid_data', r'invalid|expected|missing'),
    ):
        match = re.search(pattern, text, re.I)
        if match:
            return match[0][:100] if label in ('public_price_schema','unreviewed_release') else label
    return type(error).__name__ if isinstance(error, Exception) else 'see_source_health'


def source_baseline(database):
    """Record outstanding issues at startup even before any worker retries."""
    try:
        with database.transaction() as c:
            for row in c.execute("SELECT source_key,last_error FROM sources WHERE last_error IS NOT NULL"):
                key = row['source_key']
                event('source_error_at_start', source=key if re.fullmatch('[a-z0-9_-]{1,64}',key) else token(key),
                      reason=reason(row['last_error']))
            for row in c.execute("SELECT path,last_error FROM watched_files WHERE last_status='error'"):
                event('file_error_at_start', file_id=token(row['path']), reason=reason(row['last_error']))
    except Exception as exc:
        event('source_check_failed', reason=reason(exc))


def capture(snapshot_id, char, items, imported_at, *, new):
    """Log only committed data. Old saves are checks, never new capture events."""
    if not _log.handlers:
        return
    try:
        from goblin_eye.character_capture import export_freshness
        from goblin_eye.item_instances import item_string
        state = export_freshness(char)
        state.pop('warning', None)
        sheet = char.get('goblinEyeCharacter') or {}
        missing, no_tooltip = [], []
        for slot, link in (char.get('gear') or {}).items():
            if not link:
                continue
            item = items.get(item_string(link))
            if not item or not sheet.get('build') or item.get('build') != sheet['build']:
                missing.append(int(slot))
            elif not item.get('tooltip'):
                no_tooltip.append(int(slot))
        fields = dict(snapshot_id=snapshot_id, imported_at=imported_at, **state,
                      missing_saved_variants=sorted(missing), missing_saved_tooltips=sorted(no_tooltip),
                      sheet_stat_count=len(sheet.get('stats',{})))
        gaps = bool(missing or no_tooltip or not sheet.get('stats') or
                    state['gear'] != 'recorded' or state['sheet'] != 'recorded')
        event('capture_imported' if new else 'capture_checked', gaps=gaps, **fields)
        if not new:
            return
        # Only known operation names and bounded integers cross the addon boundary.
        save = char.get('goblinEyeSave') or {}
        counters = save.get('diagnostics')
        if isinstance(counters, dict):
            valid = {k:v for k,v in counters.items() if isinstance(k,str)
                     and re.fullmatch(r'(item|gear|container|score|sheet|quests|quest_log|location|save|queue|tooltip)_(ok|failed|deferred|retry|exhausted|full|incomplete|pending|recovered|uncached|unavailable|error)',k)
                     and type(v) is int and 0 <= v <= 100000000}
            event('exporter_session', snapshot_id=snapshot_id, counters=valid)
    except Exception as exc:
        event('capture_check_failed', snapshot_id=snapshot_id, reason=reason(exc))
