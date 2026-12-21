"""Remove superseded static research versions so re-imports do not grow the database.

Kept: every active dataset. For catalogs that tools can query by client build
(catalog_build), also the newest dataset of each other build. Cached
documents are removed only when a removed dataset's manifest names them and no
kept dataset does. Market captures, character data and notes are never touched.
"""
from __future__ import annotations

import json
import logging
import threading
import time


def _manifest_refs(manifest_json):
    ids, hashes = set(), set()

    def visit(value):
        if isinstance(value, dict):
            for key, child in value.items():
                if key == 'document_id' and type(child) is int:
                    ids.add(child)
                elif key == 'sha256' and isinstance(child, str):
                    hashes.add(child)
                else:
                    visit(child)
        elif isinstance(value, list):
            for child in value:
                visit(child)
    try:
        visit(json.loads(manifest_json or '{}'))
    except ValueError:
        pass
    return ids, hashes


# Sources whose older client builds stay selectable through catalog_build.
BUILD_SELECTABLE = frozenset({'everlookdb-catalog'})


def _superseded(c):
    rows = c.execute("""SELECT d.id, d.source_id, s.source_key, d.dataset_key, d.game_build, d.active,
        d.manifest_json, d.sha256 FROM research_datasets d JOIN sources s ON s.id=d.source_id
        ORDER BY d.source_id, d.dataset_key, d.retrieved_at DESC, d.id DESC""").fetchall()
    keep, drop, newest = [], [], set()

    def group_of(r):
        build = r['game_build'] if r['source_key'] in BUILD_SELECTABLE else None
        return (r['source_id'], r['dataset_key'], build)
    active_builds = {group_of(r) for r in rows if r['active']}
    for r in rows:
        group = group_of(r)
        if r['active'] or (group not in active_builds and group not in newest):
            keep.append(r)
        else:
            drop.append(r)
        newest.add(group)
    return keep, drop


def _children(c, table):
    """Tables with a foreign key to table, as (child, column, parent_column)."""
    found = []
    for (name,) in c.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall():
        for fk in c.execute(f'PRAGMA foreign_key_list("{name}")').fetchall():
            if fk[2] == table:
                found.append((name, fk[3], fk[4] or 'id'))
    return found


def _delete(c, table, column, ids, counts, depth=0):
    if not ids or depth > 4:
        return
    marks = ','.join('?' * len(ids))
    for child, child_column, parent_column in _children(c, table):
        child_ids = [r[0] for r in c.execute(
            f'SELECT "{parent_column}" FROM "{table}" WHERE "{column}" IN ({marks})', ids)]
        for start in range(0, len(child_ids), 500):
            _delete(c, child, child_column, child_ids[start:start + 500], counts, depth + 1)
    deleted = c.execute(f'DELETE FROM "{table}" WHERE "{column}" IN ({marks})', ids).rowcount
    if deleted:
        counts[table] = counts.get(table, 0) + deleted


def prune_superseded(database, apply=False):
    """Report (and with apply=True, delete) superseded research versions."""
    with (database.write_transaction() if apply else database.transaction()) as c:
        keep, drop = _superseded(c)
        kept_ids, kept_hashes = set(), set()
        for r in keep:
            ids, hashes = _manifest_refs(r['manifest_json'])
            kept_ids |= ids
            kept_hashes |= hashes | ({r['sha256']} if r['sha256'] else set())
        doc_ids, doc_hashes = set(), set()
        for r in drop:
            ids, hashes = _manifest_refs(r['manifest_json'])
            doc_ids |= ids
            doc_hashes |= hashes | ({r['sha256']} if r['sha256'] else set())
        sources = sorted({r['source_id'] for r in drop})
        documents = []
        if sources:
            marks = ','.join('?' * len(sources))
            for d in c.execute(f"""SELECT id, sha256, LENGTH(body) bytes FROM source_documents
                    WHERE source_id IN ({marks})""", sources).fetchall():
                named = d['id'] in doc_ids or d['sha256'] in doc_hashes
                if named and d['id'] not in kept_ids and d['sha256'] not in kept_hashes:
                    documents.append(d)
        report = {'apply': apply, 'datasets_kept': len(keep), 'datasets_removed': [r['id'] for r in drop],
                  'documents_removed': len(documents),
                  'document_bytes_removed': sum(d['bytes'] or 0 for d in documents), 'rows_removed': {}}
        if not apply:
            report['note'] = 'Dry run: nothing was deleted. Run with --apply to remove these versions.'
            return report
        ids = [r['id'] for r in drop]
        for start in range(0, len(ids), 100):
            _delete(c, 'research_datasets', 'id', ids[start:start + 100], report['rows_removed'])
        doc_list = [d['id'] for d in documents]
        for start in range(0, len(doc_list), 500):
            _delete(c, 'source_documents', 'id', doc_list[start:start + 500], report['rows_removed'])
        report['note'] = ('Removed rows free space inside the database file for reuse. '
                          'To shrink the file itself, stop the dashboard and run prune-research --apply --vacuum.')
        return report


def vacuum(database):
    connection = database.connect() if hasattr(database, 'connect') else None
    if connection is None:
        raise ValueError('Database does not support VACUUM here')
    try:
        connection.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        connection.execute('VACUUM')
    finally:
        connection.close()


def prune_in_background(database, delay_seconds=120):
    """Run retention once after startup, off the request path."""
    def run():
        time.sleep(delay_seconds)
        try:
            report = prune_superseded(database, apply=True)
            if report['datasets_removed'] or report['documents_removed']:
                logging.info('Research retention removed %d superseded datasets and %d documents',
                             len(report['datasets_removed']), report['documents_removed'])
        except Exception as error:  # Retention must never stop the dashboard.
            logging.warning('Research retention skipped: %s', error)
    thread = threading.Thread(target=run, name='goblin-eye-retention', daemon=True)
    thread.start()
    return thread
