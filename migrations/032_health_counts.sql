-- Keep exact counts transactionally, including imports from an already running
-- dashboard. Group prices by their original timestamps so replacing or deleting
-- the newest observation can move a maximum backwards without a history scan.
CREATE TABLE price_health_counts (
    source_id INTEGER NOT NULL,
    market_id INTEGER NOT NULL,
    observed_date TEXT NOT NULL,
    source_modified_at TEXT NOT NULL,
    imported_at TEXT NOT NULL,
    priced INTEGER NOT NULL,
    records INTEGER NOT NULL CHECK(records >= 0),
    PRIMARY KEY(source_id, market_id, observed_date, source_modified_at, imported_at, priced)
) WITHOUT ROWID;

INSERT INTO price_health_counts
SELECT source_id, market_id, observed_date, source_modified_at, imported_at,
       current_min_unit_copper IS NOT NULL OR daily_min_unit_copper IS NOT NULL, COUNT(*)
FROM price_observations NOT INDEXED GROUP BY 1,2,3,4,5,6;

CREATE TRIGGER price_health_insert AFTER INSERT ON price_observations BEGIN
    INSERT INTO price_health_counts VALUES (
        NEW.source_id, NEW.market_id, NEW.observed_date, NEW.source_modified_at, NEW.imported_at,
        NEW.current_min_unit_copper IS NOT NULL OR NEW.daily_min_unit_copper IS NOT NULL, 1)
    ON CONFLICT DO UPDATE SET records=records+1;
END;

CREATE TRIGGER price_health_delete AFTER DELETE ON price_observations BEGIN
    UPDATE price_health_counts SET records=records-1
    WHERE source_id=OLD.source_id AND market_id=OLD.market_id AND observed_date=OLD.observed_date
      AND source_modified_at=OLD.source_modified_at AND imported_at=OLD.imported_at
      AND priced=(OLD.current_min_unit_copper IS NOT NULL OR OLD.daily_min_unit_copper IS NOT NULL);
END;

CREATE TRIGGER price_health_update AFTER UPDATE OF source_id, market_id, observed_date,
    source_modified_at, imported_at, current_min_unit_copper, daily_min_unit_copper
ON price_observations BEGIN
    UPDATE price_health_counts SET records=records-1
    WHERE source_id=OLD.source_id AND market_id=OLD.market_id AND observed_date=OLD.observed_date
      AND source_modified_at=OLD.source_modified_at AND imported_at=OLD.imported_at
      AND priced=(OLD.current_min_unit_copper IS NOT NULL OR OLD.daily_min_unit_copper IS NOT NULL);
    INSERT INTO price_health_counts VALUES (
        NEW.source_id, NEW.market_id, NEW.observed_date, NEW.source_modified_at, NEW.imported_at,
        NEW.current_min_unit_copper IS NOT NULL OR NEW.daily_min_unit_copper IS NOT NULL, 1)
    ON CONFLICT DO UPDATE SET records=records+1;
END;

CREATE TRIGGER price_health_empty AFTER UPDATE ON price_health_counts WHEN NEW.records=0 BEGIN
    DELETE FROM price_health_counts
    WHERE source_id=NEW.source_id AND market_id=NEW.market_id AND observed_date=NEW.observed_date
      AND source_modified_at=NEW.source_modified_at AND imported_at=NEW.imported_at AND priced=NEW.priced;
END;

CREATE TABLE auction_health_counts (
    snapshot_id INTEGER PRIMARY KEY REFERENCES snapshots(id) ON DELETE CASCADE,
    records INTEGER NOT NULL CHECK(records >= 0)
);

INSERT INTO auction_health_counts
SELECT snapshot_id, COUNT(*) FROM auction_rows GROUP BY snapshot_id;

CREATE TRIGGER auction_health_insert AFTER INSERT ON auction_rows BEGIN
    INSERT INTO auction_health_counts VALUES (NEW.snapshot_id, 1)
    ON CONFLICT DO UPDATE SET records=records+1;
END;

CREATE TRIGGER auction_health_delete AFTER DELETE ON auction_rows BEGIN
    UPDATE auction_health_counts SET records=records-1 WHERE snapshot_id=OLD.snapshot_id;
END;

CREATE TRIGGER auction_health_move AFTER UPDATE OF snapshot_id ON auction_rows BEGIN
    UPDATE auction_health_counts SET records=records-1 WHERE snapshot_id=OLD.snapshot_id;
    INSERT INTO auction_health_counts VALUES (NEW.snapshot_id, 1)
    ON CONFLICT DO UPDATE SET records=records+1;
END;

-- One row per immutable capture, including empty and unpriced captures.
-- A missing row means the indexed lookup must be used (e.g. an older writer).
CREATE TABLE capture_health_dates (
    capture_id INTEGER PRIMARY KEY REFERENCES market_captures(id) ON DELETE CASCADE,
    price_date TEXT
);

INSERT INTO capture_health_dates
SELECT h.id, (SELECT p.observed_date FROM market_price_points p
    WHERE p.capture_id=h.id AND (p.minimum_copper IS NOT NULL OR p.median_copper IS NOT NULL)
    ORDER BY p.observed_date DESC LIMIT 1)
FROM market_captures h;

CREATE TRIGGER capture_health_insert AFTER INSERT ON market_price_points BEGIN
    DELETE FROM capture_health_dates WHERE capture_id=NEW.capture_id;
END;
CREATE TRIGGER capture_health_delete AFTER DELETE ON market_price_points BEGIN
    DELETE FROM capture_health_dates WHERE capture_id=OLD.capture_id;
END;
CREATE TRIGGER capture_health_update AFTER UPDATE ON market_price_points BEGIN
    DELETE FROM capture_health_dates WHERE capture_id IN (OLD.capture_id, NEW.capture_id);
END;
