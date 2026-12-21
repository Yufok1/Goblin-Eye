"""Search every available item stat field and item-effect text in the local research data."""
import copy
import difflib
import json
import re
import threading
from functools import lru_cache
from collections import OrderedDict, defaultdict
from .ingestion.foreverguide_items import GEAR_STATS, TOOLTIP_STATS
from .item_instances import normalize_stats


def base_stats(variant, attributes):
    # Older imports retained the original codes even when they had no mapped name.
    labels = GEAR_STATS if variant == 'gear' else TOOLTIP_STATS
    stats = {labels[k]: v for k, v in attributes.get('stats_raw', {}).items()
             if k in labels and type(v) in (int, float)}
    stats.update(attributes.get('stats', {}))
    if 'armor' in attributes:
        stats.setdefault('armor', attributes['armor'])
    if 'dps' in attributes.get('weapon_damage', {}):
        stats.setdefault('weapon_dps', attributes['weapon_damage']['dps'])
    return stats


_EVERLOOK_STATS = {'crit':'crit_percent','hit':'hit_percent','spell_hit':'spell_hit_percent','spell_crit':'spell_crit_percent',
                   'str':'strength','agi':'agility','sta':'stamina','int':'intellect','spi':'spirit','healing':'healing_power',
                   'hp5':'health_per_5_seconds','mp5':'mana_per_5_seconds','spell_pen':'spell_penetration','dps':'weapon_dps','mindmg':'weapon_damage_min','maxdmg':'weapon_damage_max','speed':'weapon_speed',
                   **{k:k for k in ('dodge','parry','block','defense')},
                   **{k:k for k in ('armor','spell_power','attack_power','ranged_attack_power','block_value')},
                   **{s+'_res':s+'_resistance' for s in ('arcane','fire','frost','nature','shadow')}}


def numeric_fields(raw, prefix):
    # Native keys stay searchable even before an adapter knows their meaning.
    # This runs for every catalog row, so it avoids per-value tuple tests.
    prefix += ':'
    out = {}
    for k, v in raw.items():
        kind = type(v)
        if kind is int or kind is float or (kind is list and v and all(type(n) in (int, float) for n in v)):
            out[prefix + k] = v
    return out


def observed_stats(raw):
    return {**normalize_stats(raw), **numeric_fields(raw, 'client')}


def item_evidence(c, scope, include_classic):
    if scope in ('all', 'catalog'):
        # Read the retained source document of the active revision. Older
        # installations have this export even when only vendor columns were indexed.
        catalogs = c.execute("""SELECT d.id,d.game_build,doc.body,s.source_key FROM research_datasets d
            JOIN sources s ON s.id=d.source_id JOIN source_documents doc
            ON doc.id=json_extract(d.manifest_json,'$.document_id') AND doc.source_id=d.source_id AND doc.sha256=d.sha256
            WHERE d.active=1 AND s.source_key='everlookdb-catalog' AND d.dataset_key='items'""")
        for catalog in catalogs:
            for a in json.loads(catalog['body'])['data']:
                stats = {label:a[k] for k,label in _EVERLOOK_STATS.items() if type(a.get(k)) in (int,float)}
                # The export mixes numeric metadata with stats; only stat columns
                # receive normalized names. All numeric columns retain native keys.
                stats.update(numeric_fields(a, 'everlook'))
                lines = [part.strip() for key in ('effect','use','text','description') for part in (a.get(key) or '').split(' / ')
                         if part.strip() and part.strip() != a['name']]
                yield (a['id'], a['name'], a.get('reqlevel'), stats,
                       dict(origin='everlook_catalog', source_key=catalog['source_key'], dataset_id=catalog['id'],
                            game_build=catalog['game_build'], reference=a.get('url')), lines)
        rows = c.execute("""SELECT p.*, d.retrieved_at, s.source_key FROM item_property_facts p
            JOIN research_datasets d ON d.id=p.dataset_id JOIN sources s ON s.id=d.source_id
            WHERE d.active=1
            ORDER BY d.retrieved_at DESC, p.dataset_id DESC, p.item_id, p.variant""")
        for r in rows:
            a = json.loads(r['attributes_json'])
            if not include_classic and a.get('evidence_basis') == 'classic_fallback':
                continue
            stats = base_stats(r['variant'], a)
            stats.update(numeric_fields(a, r['variant']))
            stats.update(numeric_fields(a.get('stats_raw', {}), r['variant']))
            stats.update(numeric_fields(a.get('weapon_damage', {}), 'weapon'))
            yield (r['item_id'], a.get('name'), a.get('required_level'), stats,
                   dict(origin=r['variant'], basis=a.get('evidence_basis'), game_build=a.get('game_build'),
                        source_key=r['source_key'], dataset_id=r['dataset_id'], reference=r['raw_reference']),
                   (e['trigger']+': '+e['text'] for e in a.get('effects',[])))
        for r in c.execute("""SELECT e.enchant_id,e.attributes_json,d.game_build,d.id,s.source_key FROM enchant_facts e
                JOIN research_datasets d ON d.id=e.dataset_id JOIN sources s ON s.id=d.source_id WHERE d.active=1"""):
            for app in json.loads(r['attributes_json'])['applications']:
                if app.get('item_id'):
                    yield (app['item_id'], None, None, observed_stats(app['stats_raw']),
                           dict(origin='applied_enchant', enchant_id=r['enchant_id'], dataset_id=r['id'],
                                game_build=r['game_build'], source_key=r['source_key'], reference=app['raw_reference']), ())
    if scope in ('all', 'observed'):
        rows = c.execute("""WITH versions AS (
            SELECT id, ROW_NUMBER() OVER (PARTITION BY namespace,item_string,game_build
                ORDER BY captured_at DESC,id DESC) AS n FROM item_instance_facts)
            SELECT i.* FROM versions v JOIN item_instance_facts i ON i.id=v.id
            WHERE v.n=1 ORDER BY i.captured_at DESC,i.id DESC""")
        for r in rows:
            a = json.loads(r['attributes_json'])
            meta = a.get('metadata', {})
            stats = observed_stats(a['stats'])
            stats.update(numeric_fields(meta, 'link_metadata'))
            yield (r['item_id'], meta.get('name'), meta.get('required_level'), stats,
                   dict(origin='observed_link', source_key='local-alts-forever', observation_id=r['id'],
                        item_string=r['item_string'], game_build=r['game_build'], captured_at=r['captured_at']),
                   (v for v in a.get('tooltip',{}).values() if v != meta.get('name')))


# Building the evidence stream parses every catalog row (several seconds). Cache
# small per-query results per process, keyed by the database and a fingerprint
# of the active datasets and observed links, so later pages are immediate.
_CACHE = OrderedDict()
_CACHE_LOCK = threading.Lock()
_CACHE_SIZE = 16


def _fingerprint(c):
    datasets = c.execute("""SELECT group_concat(id || ':' || coalesce(sha256, ''), ',')
        FROM (SELECT id, sha256 FROM research_datasets WHERE active=1 ORDER BY id)""").fetchone()[0]
    observed = tuple(c.execute('SELECT count(*), max(id) FROM item_instance_facts').fetchone())
    return datasets, observed


def _cached(key, build):
    with _CACHE_LOCK:
        if key in _CACHE:
            _CACHE.move_to_end(key)
            return _CACHE[key]
    value = build()
    with _CACHE_LOCK:
        _CACHE[key] = value
        while len(_CACHE) > _CACHE_SIZE:
            _CACHE.popitem(last=False)
    return value


def _stat_index(c, scope, include_classic):
    counts = defaultdict(set)
    origins = defaultdict(set)
    for item_id, _, _, stats, source, _ in item_evidence(c, scope, include_classic):
        for key in stats:
            counts[key].add(item_id)
            origins[key].add(source['origin'])
    return {k: len(v) for k, v in counts.items()}, {k: sorted(v) for k, v in origins.items()}


def list_stats(database, scope='all', include_classic=False, limit=100, offset=0):
    with database.transaction() as c:
        c.execute('BEGIN')
        key = ('stats', str(getattr(database, 'path', id(database))), _fingerprint(c), scope, include_classic)
        counts, origins = _cached(key, lambda: _stat_index(c, scope, include_classic))
    keys = sorted(counts, key=str.casefold)
    return dict(records=[dict(stat=k, item_count=counts[k], origins=origins[k])
                         for k in keys[offset:offset+limit]], total=len(keys), offset=offset, limit=limit,
                next_offset=offset+limit if offset+limit<len(keys) else None,
                interpretation='Counts include recorded zeroes. Source-prefixed keys are native fields and may include numeric metadata.')


_WORDS = {'critical':'crit', 'critically':'crit', 'crits':'crit', 'spells':'spell',
          'restores':'restore', 'restoring':'restore', 'restoration':'restore',
          'regeneration':'regen', 'regenerates':'regen', 'resistances':'resistance',
          'increases':'increase', 'increased':'increase', 'heals':'heal', 'healing':'heal'}


def words(value):
    return {_WORDS.get(w, w) for w in re.findall(r'[^\W_]+', value.casefold())
            if w not in ('to', 'a', 'the', 'of', 'your', 'by')}


def search(database, stat=None, effect=None, max_required_level=None, min_value=None, max_value=None,
           scope='all', include_classic=False, limit=20, offset=0):
    query = effect if effect is not None else stat
    if not query or not query.strip():
        raise ValueError('Enter a stat key or effect phrase.')
    if min_value is not None and max_value is not None and min_value > max_value:
        raise ValueError('Minimum value exceeds maximum value.')
    terms = [s.strip().casefold() for s in re.split(r'\s+or\s+', query, flags=re.I) if s.strip()]
    exact = {s.replace(' ', '_').replace('-', '_') for s in terms}
    word_sets = [words(s) for s in terms if words(s)]
    bounded = min_value is not None or max_value is not None

    @lru_cache(maxsize=1024)
    def matches_key(key):
        if key.casefold() in exact:
            return True
        if bounded or ':' in key:
            return False
        field = words(key)
        return any(w <= field for w in word_sets)

    def matches_amount(value):
        values = value if isinstance(value, list) else (value,)
        if bounded:
            return any((min_value is None or v >= min_value) and (max_value is None or v <= max_value) for v in values)
        return any(v != 0 for v in values)

    @lru_cache(maxsize=4096)
    def matches_line(line):
        if any(s in line.casefold() for s in terms):
            return True
        line_words = words(line)
        return any(w <= line_words for w in word_sets)

    def known_key(key):
        folded = key.casefold()
        if folded in exact or (':' in key and key.split(':', 1)[1].casefold() in exact):
            return True
        return not bounded and ':' not in key and any(w <= words(key) for w in word_sets)

    def scan(c):
        hits = {}
        matched_keys = set()
        all_keys = set()
        for item_id,name,level,stats,source,lines in item_evidence(c,scope,include_classic):
            if effect is None:
                all_keys.update(stats)
            if max_required_level is not None and (level is None or level > max_required_level):
                continue
            matched = {k:v for k,v in stats.items() if matches_key(k) and matches_amount(v)}
            if not matched:
                matched = {k:v for k,v in stats.items() if ':' in k and k.split(':',1)[1].casefold() in exact and matches_amount(v)}
            text = [] if bounded or any(':' in k for k in exact) else list(dict.fromkeys(line for line in lines if matches_line(line)))
            if not matched and not text:
                continue
            matched_keys.update(matched)
            item = hits.setdefault(item_id, dict(item_id=item_id, name=name, evidence=[], matching_assertions=0))
            item['matching_assertions'] += 1
            if not item['name']:
                item['name'] = name
            if all(e['origin'] != source['origin'] for e in item['evidence']):
                item['evidence'].append(dict(source, stats=matched, effect_lines=text, required_level=level))
        unknown = None
        if effect is None and not hits and not any(known_key(k) for k in all_keys):
            # Absent from this scope may still be a real key elsewhere: check all evidence.
            path = str(getattr(database, 'path', id(database)))
            everywhere = set(_cached(('stats', path, _fingerprint(c), 'all', True),
                                     lambda: _stat_index(c, 'all', True))[0])
            if not any(known_key(k) for k in everywhere):
                close = difflib.get_close_matches(query.strip().casefold().replace(' ', '_'),
                                                  sorted({k.casefold() for k in everywhere}), n=5, cutoff=0.6)
                unknown = {'stat_key_status': 'not_recorded', 'close_matches': close,
                           'stat_key_note': (f'No recorded stat key matches {query.strip()!r} in any scope. It may be '
                                             'misspelled or absent from every source. Call list_item_stats for the recorded keys.')}
        return hits, matched_keys, unknown

    with database.transaction() as c:
        c.execute('BEGIN')
        key = ('search', str(getattr(database, 'path', id(database))), _fingerprint(c), stat, effect,
               max_required_level, min_value, max_value, scope, include_classic)
        hits, matched_keys, unknown = _cached(key, lambda: scan(c))
        ids = sorted(hits)[offset:offset+limit]
        records = [copy.deepcopy(hits[i]) for i in ids]
        for item in records:
            if not item['name']:
                row = c.execute('SELECT name FROM selected_item_names WHERE item_id=?', (item['item_id'],)).fetchone()
                if row:
                    item['name'] = row[0]
    return dict(**(unknown or {}), records=records, total=len(hits), stat_keys=sorted(matched_keys), limit=limit, offset=offset,
                next_offset=offset+limit if offset+limit<len(hits) else None, scope=scope, include_classic=include_classic,
                interpretation='One item per ID, one matching example per origin. Numeric stats retain their native units. '
                'Text matches are leads: read the wording for duration, conditions and beneficiary. Exact-link stats apply to that variant. '
                'Amount filters use exact stat keys and exclude text-only matches. Missing descriptions and unrecorded stats remain unknown.')
