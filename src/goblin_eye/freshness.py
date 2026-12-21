"""Freshness stays scoped to a market, source, and observation type."""
from datetime import datetime, timedelta, timezone
from pathlib import Path

# Saved auction files whose import state health reports, by importer key prefix.
_SAVED_AUCTION_FILES = (("ahledger", "local-ahledger"), ("auctionator", "local-auctionator"))
# File times round-trip through ISO text; ignore sub-millisecond differences.
_FILE_TIME_TOLERANCE = timedelta(milliseconds=10)


def saved_file_states(connection):
    """Compare each imported auction file on disk with the version last imported.

    The dashboard imports in its own process. A save that has not finished
    importing is invisible in the database until it commits, so health reads
    the file time instead of trusting the newest committed scan.
    """
    states = {}
    for prefix, source_key in _SAVED_AUCTION_FILES:
        for row in connection.execute("""SELECT path,last_modified_at,last_import_at,last_status,last_error
                FROM watched_files WHERE adapter_key LIKE ? ORDER BY path""", (prefix + "%",)):
            path = Path(row["path"])
            state = dict(file=path.name, imported_file_saved_at=row["last_modified_at"],
                         last_import_at=row["last_import_at"], saved_at=None)
            try:
                saved = datetime.fromtimestamp(path.stat().st_mtime, timezone.utc)
                state["saved_at"] = saved.isoformat()
            except OSError:
                saved = None
            recorded = datetime.fromisoformat(row["last_modified_at"]) if row["last_modified_at"] else None
            if row["last_status"] == "error":
                state.update(status="import_error", last_error=row["last_error"],
                             note="The last import of this file failed; its newer data is not in the database.")
            elif saved is None:
                state.update(status="file_unavailable", note="The saved file could not be read from disk.")
            elif recorded is None or saved > recorded + _FILE_TIME_TOLERANCE:
                state.update(status="pending_import",
                             note="The addon saved this file after the last completed import. Newer data is being "
                                  "imported or waiting; prices and scans can change shortly. Re-query in a few minutes.")
            else:
                state.update(status="imported", note="The database holds the file's current saved version.")
            states.setdefault(source_key, []).append(state)
    return states


def _state(observed_at, observed_date, imported_at, count, stale_hours):
    age = None
    if observed_at:
        stamp = datetime.fromisoformat(observed_at.replace('Z', '+00:00'))
        age = max(0, (datetime.now(timezone.utc) - stamp).total_seconds() / 3600)
    status = ('stale' if age > stale_hours else 'recent') if age is not None else ('date_only' if observed_date else 'missing')
    return dict(observed_at=observed_at, observed_date=observed_date, imported_at=imported_at,
                evidence_count=count, has_evidence=bool(count), status=status,
                timestamp_precision='instant' if observed_at else ('date' if observed_date else 'unknown'),
                age_hours=round(age, 2) if age is not None else None,
                is_stale=age > stale_hours if age is not None else None)


def evidence_freshness(connection, local_market, stale_hours):
    prices = {}
    # An indexed probe per historical capture can still mean thousands of disk
    # seeks. Probe only when the capture changed outside the batch importer.
    for row in connection.execute("""WITH priced_captures AS MATERIALIZED (
            SELECT h.market_id,h.source_id,h.granularity,h.observed_at,h.retrieved_at,
                CASE WHEN d.capture_id IS NOT NULL THEN d.price_date
                ELSE (SELECT p.observed_date FROM market_price_points p
                WHERE p.capture_id=h.id AND (p.minimum_copper IS NOT NULL OR p.median_copper IS NOT NULL)
                ORDER BY p.observed_date DESC LIMIT 1) END price_date
            FROM market_captures h LEFT JOIN capture_health_dates d ON d.capture_id=h.id
        ) SELECT m.market_key,s.source_key,
            MAX(CASE WHEN h.granularity IN ('scan','source_table') THEN h.observed_at END) observed_at,
            MAX(h.price_date) observed_date,MAX(h.retrieved_at) imported_at,COUNT(*) count
            FROM priced_captures h JOIN markets m ON m.id=h.market_id
            JOIN sources s ON s.id=h.source_id WHERE h.price_date IS NOT NULL
            GROUP BY m.market_key,s.source_key"""):
        prices[(row['market_key'], row['source_key'])] = _state(
            row['observed_at'], row['observed_date'], row['imported_at'], row['count'], stale_hours)
    # Old daily tables remain visible without assigning them an intraday time.
    # A modern capture already supplies this state. Only aggregate legacy daily
    # rows for source/market pairs that have no priced capture; never sort all
    # historical daily rows again on every health request.
    for row in connection.execute("""SELECT m.market_key,s.source_key,
            MAX(p.observed_date) observed_date,MAX(p.imported_at) imported_at,SUM(p.records) count
            FROM price_health_counts p JOIN markets m ON m.id=p.market_id
            JOIN sources s ON s.id=p.source_id WHERE p.priced=1 GROUP BY p.source_id,p.market_id"""):
        key = (row['market_key'], row['source_key'])
        if key not in prices:
            prices[key] = _state(None, row['observed_date'], row['imported_at'], row['count'], stale_hours)
    listing_scans = []
    for row in connection.execute("""SELECT s.source_key,MAX(sn.captured_at) observed_at,
            MAX(sn.imported_at) imported_at,COUNT(*) count,
            MAX(CASE WHEN EXISTS(SELECT 1 FROM auction_rows a WHERE a.snapshot_id=sn.id AND a.buyout_copper>0)
                OR EXISTS(SELECT 1 FROM listings l WHERE l.snapshot_id=sn.id AND l.buyout_copper>0)
                THEN sn.captured_at END) price_at
            FROM snapshots sn JOIN markets m ON m.id=sn.market_id JOIN sources s ON s.id=sn.source_id
            WHERE m.market_key=? GROUP BY s.source_key""", (local_market,)):
        listing_scans.append(dict(market_key=local_market, source_key=row['source_key'],
            **_state(row['observed_at'], None, row['imported_at'], row['count'], stale_hours)))
        if row['price_at']:
            prices[(local_market, row['source_key'])] = _state(row['price_at'], None, row['imported_at'], row['count'], stale_hours)
    files = saved_file_states(connection)
    local_prices = []
    for source in ('local-auctionator', 'local-ahledger'):
        local_prices.append(dict(market_key=local_market, source_key=source,
            **prices.get((local_market, source), _state(None, None, None, 0, stale_hours)),
            saved_files=files.get(source, [])))
    if not listing_scans:
        listing_scans.append(dict(market_key=local_market, source_key='local-ahledger',
            **_state(None, None, None, 0, stale_hours)))
    from goblin_eye import market_scans
    local_scans = market_scans.scans(connection, local_market)
    _, selection = market_scans.choose(local_scans)
    for entry in listing_scans:
        if entry['source_key'] != market_scans.SOURCE_KEY:
            continue
        entry['saved_files'] = files.get(market_scans.SOURCE_KEY, [])
        if local_scans:
            entry['newest_scan_coverage'] = local_scans[0]['coverage']
            entry['pricing_scan'] = selection
    pending = [dict(source_key=source, **state) for source, states in files.items()
               for state in states if state['status'] in ('pending_import', 'import_error')]
    references = [dict(market_key=market, source_key=source, **value)
                  for (market, source), value in prices.items() if market != local_market]
    characters = []
    for row in connection.execute("""SELECT name,character_key,captured_at,imported_at FROM character_snapshots
            WHERE id IN (SELECT MAX(id) FROM character_snapshots GROUP BY character_key)
            ORDER BY id DESC LIMIT 101"""):
        characters.append(dict(name=row['name'], character_key=row['character_key'],
            **_state(row['captured_at'], None, row['imported_at'], 1, stale_hours)))
    return dict(local_prices=local_prices, local_listing_scans=listing_scans,
                pending_auction_imports=pending,
                public_references=references, characters=characters[:100], characters_truncated=len(characters)>100,
                interpretation='Import time never establishes observation freshness. Date-only prices have unknown intraday age. '
                    'Public reference markets cannot establish local pricing readiness. pending_auction_imports lists saved '
                    'auction files newer than their last completed import: newer scans are not queryable yet. '
                    'pricing_scan names the scan prices come from; a newer scan suspected of being cut off is skipped.')
