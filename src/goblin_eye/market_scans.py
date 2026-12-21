"""Measured coverage of local listing scans, and the scan prices come from.

AHledger marks every saved scan "full", including scans the game cut short.
A cut-off scan only misses listings, so its cheapest ask for an item can be far
above the real market (one surviving 1g Silk listing instead of hundreds at
2s). Coverage is therefore measured against the scans around it, and prices
default to the newest scan that is not far smaller than the others.
"""
from __future__ import annotations

from statistics import median

SOURCE_KEY = "local-ahledger"
# A scan with fewer than half the rows of its neighbours is treated as cut off.
# Ordinary auction-house swings between scans stay well inside this band.
PARTIAL_SCAN_RATIO = 0.5
# Row counts of tiny markets or fixtures are too noisy to judge.
MIN_BASELINE_SCANS = 2
MIN_BASELINE_ROWS = 500
# Neighbouring scans on each side that form a scan's baseline.
BASELINE_NEIGHBOURS = 5
# Fewer priced listings than this do not establish a market price for an item.
MIN_ASK_LISTINGS = 3
# Older full-size scans consulted when the pricing scan lists an item thinly.
MAX_HISTORY_SCANS = 5

RULES = {
    "partial_scan_ratio": PARTIAL_SCAN_RATIO,
    "min_baseline_scans": MIN_BASELINE_SCANS,
    "min_baseline_rows": MIN_BASELINE_ROWS,
    "min_ask_listings": MIN_ASK_LISTINGS,
    "scan_rule": "A scan with fewer than half the median row count of up to five neighbouring scans on each side "
                 "is suspected_partial. Prices default to the newest scan that is not suspected_partial.",
    "ask_rule": "An item's cheapest buyout counts as its ask only with at least 3 priced listings in the pricing scan. "
                "Otherwise the median cheapest buyout across older full-size scans with at least 3 priced listings is "
                "used; with none, the ask is not used.",
}


def scans(c, market_key):
    """Local AHledger scans for a market, newest first, each with measured coverage.

    Row counts come from the trigger-maintained auction_health_counts; a scan
    without a count row has no auction rows.
    """
    rows = [dict(r) for r in c.execute("""SELECT sn.*,m.market_key,m.name market_name,m.region,m.ruleset,
        m.faction,m.is_verified,s.source_key,
        COALESCE(h.records,0) auction_row_count
        FROM snapshots sn JOIN markets m ON m.id=sn.market_id JOIN sources s ON s.id=sn.source_id
        LEFT JOIN auction_health_counts h ON h.snapshot_id=sn.id
        WHERE m.market_key=? AND s.source_key=?
        ORDER BY sn.captured_at DESC,sn.id DESC""", (market_key, SOURCE_KEY))]
    counts = [row["auction_row_count"] for row in rows]
    for index, row in enumerate(rows):
        neighbours = counts[max(0, index - BASELINE_NEIGHBOURS):index] + counts[index + 1:index + 1 + BASELINE_NEIGHBOURS]
        neighbours = [count for count in neighbours if count]
        row["coverage"] = _coverage(row["auction_row_count"], neighbours)
    return rows


def _coverage(count, neighbours):
    result = dict(auction_row_count=count, baseline_scan_count=len(neighbours),
                  baseline_row_count=None, row_ratio=None)
    if len(neighbours) < MIN_BASELINE_SCANS:
        return dict(result, status="no_baseline",
                    note="Too few neighbouring scans to judge this scan's coverage.")
    baseline = median(neighbours)
    result.update(baseline_row_count=baseline, row_ratio=round(count / baseline, 3) if baseline else None)
    if baseline < MIN_BASELINE_ROWS:
        return dict(result, status="no_baseline",
                    note=f"Neighbouring scans average under {MIN_BASELINE_ROWS} rows; too small to judge coverage.")
    if count < PARTIAL_SCAN_RATIO * baseline:
        return dict(result, status="suspected_partial",
                    note=(f"{count:,} rows against a median of {baseline:,.0f} in neighbouring scans. "
                          "The scan was probably cut off; its cheapest asks can be far above the real market."))
    return dict(result, status="consistent_with_recent_scans",
                note="Row count is in line with neighbouring scans. Completeness is still not independently verified.")


def _brief(scan):
    coverage = scan["coverage"]
    return dict(snapshot_id=scan["id"], captured_at=scan["captured_at"], auction_row_count=scan["auction_row_count"],
                coverage_status=coverage["status"], baseline_row_count=coverage["baseline_row_count"])


def choose(rows, snapshot_id=None):
    """Return (scan, selection) for pricing. An explicit snapshot_id is honoured as asked."""
    if snapshot_id is not None:
        scan = next((row for row in rows if row["id"] == snapshot_id), None)
        if scan is None:
            return None, None
        newest = rows[0]
        return scan, dict(mode="requested_snapshot", snapshot=_brief(scan),
                          newer_scans=[_brief(row) for row in rows if row["captured_at"] > scan["captured_at"]][:5],
                          note=("This scan is suspected_partial; its cheapest asks are unreliable."
                                if scan["coverage"]["status"] == "suspected_partial" else None),
                          newest_snapshot_id=newest["id"])
    if not rows:
        return None, None
    skipped = []
    for row in rows:
        if row["coverage"]["status"] != "suspected_partial":
            note = None
            if skipped:
                note = (f"Skipped {len(skipped)} newer scan(s) suspected of being cut off; prices come from the "
                        f"scan captured {row['captured_at']}. Pass snapshot_id to inspect a skipped scan.")
            return row, dict(mode="newest_full_size_scan", snapshot=_brief(row),
                             skipped_partial_scans=[_brief(scan) for scan in skipped], note=note)
        skipped.append(row)
    newest = rows[0]
    return newest, dict(mode="newest_scan_all_suspected_partial", snapshot=_brief(newest), skipped_partial_scans=[],
                        note="Every retained scan is suspected_partial against its neighbours; the newest is used. "
                             "Run a full auction scan.")


def pricing_scan(c, market_key, snapshot_id=None):
    rows = scans(c, market_key)
    scan, selection = choose(rows, snapshot_id)
    return scan, selection, rows


def listing_stats(c, snapshot_id, item_ids):
    """Per-item listing totals for one scan."""
    stats = {}
    ids = sorted({int(item) for item in item_ids})
    for start in range(0, len(ids), 500):
        chunk = ids[start:start + 500]
        marks = ",".join("?" * len(chunk))
        for row in c.execute(f"""SELECT item_id,COUNT(*) listing_count,COALESCE(SUM(quantity),0) listed_units,
                SUM(buyout_copper>0) buyout_listings,
                COALESCE(SUM(CASE WHEN buyout_copper>0 THEN quantity ELSE 0 END),0) buyout_units,
                SUM(buyout_copper=0) bid_only_listings,
                MIN(CASE WHEN buyout_copper>0 THEN 1.0*buyout_copper/quantity END) min_unit_buyout_copper
                FROM auction_rows WHERE snapshot_id=? AND item_id IN ({marks}) GROUP BY item_id""",
                (snapshot_id, *chunk)):
            stats[row["item_id"]] = dict(row)
    return stats


def empty_stats():
    return dict(listing_count=0, listed_units=0, buyout_listings=0, buyout_units=0,
                bid_only_listings=0, min_unit_buyout_copper=None)


class AskBook:
    """Usable listed asks for one local market, from the newest full-size scan."""

    def __init__(self, c, market_key):
        self.c = c
        self.market_key = market_key
        self.scan, self.selection, rows = pricing_scan(c, market_key)
        self.history = [row for row in rows if self.scan is not None and row["id"] != self.scan["id"]
                        and row["coverage"]["status"] != "suspected_partial"][:MAX_HISTORY_SCANS]
        self._quotes = {}

    def prepare(self, item_ids):
        wanted = {int(item) for item in item_ids} - set(self._quotes)
        if not wanted:
            return
        if self.scan is None:
            for item in wanted:
                self._quotes[item] = None
            return
        current = listing_stats(self.c, self.scan["id"], wanted)
        thin = {item for item in wanted if (current.get(item) or empty_stats())["buyout_listings"] < MIN_ASK_LISTINGS}
        past = {scan["id"]: listing_stats(self.c, scan["id"], thin) for scan in self.history} if thin else {}
        for item in wanted:
            self._quotes[item] = self._quote(item, current.get(item) or empty_stats(), past)

    def quote(self, item_id):
        self.prepare([item_id])
        return self._quotes[int(item_id)]

    def _quote(self, item_id, stats, past):
        scan = self.scan
        quote = dict(item_key=str(item_id), snapshot_id=scan["id"], observed_at=scan["captured_at"],
                     observed_date=scan["captured_at"][:10], retrieved_at=scan["imported_at"], granularity="scan",
                     game_build=scan["game_build"], economic_period=scan["economic_period"],
                     market_key=scan["market_key"], source_key=scan["source_key"],
                     source_complete_claim=scan["source_complete_claim"], is_complete=scan["is_complete"],
                     scan_coverage=scan["coverage"]["status"],
                     available_quantity=stats["buyout_units"], listing_count=stats["listing_count"],
                     buyout_listings=stats["buyout_listings"], bid_only_listings=stats["bid_only_listings"],
                     cheapest_listing_copper=stats["min_unit_buyout_copper"], min_ask_listings=MIN_ASK_LISTINGS)
        if stats["buyout_listings"] >= MIN_ASK_LISTINGS:
            return dict(quote, unit_value_copper=stats["min_unit_buyout_copper"], ask_basis="cheapest_listing",
                        ask_status="quoted")
        samples = []
        for scan_row in self.history:
            older = past.get(scan_row["id"], {}).get(item_id)
            if older and older["buyout_listings"] >= MIN_ASK_LISTINGS:
                samples.append(dict(snapshot_id=scan_row["id"], observed_at=scan_row["captured_at"],
                                    cheapest_listing_copper=older["min_unit_buyout_copper"],
                                    buyout_listings=older["buyout_listings"]))
        if samples:
            return dict(quote, unit_value_copper=median(s["cheapest_listing_copper"] for s in samples),
                        ask_basis="median_of_recent_full_size_scans", ask_status="quoted", history_samples=samples,
                        note=(f"Only {stats['buyout_listings']} priced listing(s) in the pricing scan; the ask is the "
                              f"median cheapest buyout of {len(samples)} older full-size scan(s)."))
        if stats["buyout_listings"]:
            return dict(quote, unit_value_copper=None, ask_basis=None, ask_status="thin_supply",
                        note=(f"Only {stats['buyout_listings']} priced listing(s), and no older full-size scan listed it "
                              f"{MIN_ASK_LISTINGS}+ times; that ask does not establish a market price."))
        return dict(quote, unit_value_copper=None, ask_basis=None, ask_status="not_listed")

    def summary(self):
        if self.scan is None:
            return dict(market_key=self.market_key, source_key=SOURCE_KEY, data_available=False,
                        note="No local AHledger scan is retained for this market.")
        return dict(market_key=self.market_key, source_key=SOURCE_KEY, data_available=True,
                    pricing_snapshot=_brief(self.scan), scan_selection=self.selection,
                    history_snapshot_ids=[scan["id"] for scan in self.history], rules=RULES)
