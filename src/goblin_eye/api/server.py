from __future__ import annotations

from http import HTTPStatus
import errno
from concurrent.futures import Future
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import ipaddress
import mimetypes
import socket
import sqlite3
import threading
from pathlib import Path
from urllib.parse import parse_qs, urlparse

from goblin_eye.config import Settings
from goblin_eye import diagnostics
from goblin_eye.ingestion import AHLedgerWatcher, AuctionatorWatcher, discover_auctionator_files
from goblin_eye.ingestion.professiondb import ProfessionDBWatcher
from goblin_eye.ingestion.foreverguide import ForeverGuideWatcher
from goblin_eye.ingestion.ahledger_local import LocalAHLedgerWatcher
from goblin_eye.ingestion.alts_forever import AltsForeverWatcher
from goblin_eye.ingestion.static_watcher import QuestieDbWatcher, MapzerothWatcher
from goblin_eye.ingestion.official import BlizzardResearchWatcher
from goblin_eye.repository import Database
from goblin_eye.repository.database import is_database_busy
from goblin_eye.services import PROJECT_ROOT, ResearchService


class LocalHTTPServer(ThreadingHTTPServer):
    # Windows SO_REUSEADDR can allow stale and new servers to share the port.
    allow_reuse_address = False

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._overview_lock = threading.Lock()
        self._pending_overview: Future | None = None

    def dashboard_overview(self, service: ResearchService) -> dict:
        # Visible tabs requesting the same overview can share the current read.
        with self._overview_lock:
            pending = self._pending_overview
            if pending is None:
                self._pending_overview = Future()
            current = self._pending_overview
        if pending is not None:
            return pending.result()
        try:
            sources = service.sources()
            overview = {"sources": sources, "summary": service.summary(source_health=sources),
                        "observations": service.market_observations(limit=250)}
            current.set_result(overview)
            return overview
        except BaseException as error:
            current.set_exception(error)
            raise
        finally:
            with self._overview_lock:
                self._pending_overview = None

    def server_bind(self) -> None:
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        super().server_bind()


class RequestHandler(BaseHTTPRequestHandler):
    database: Database
    settings: Settings
    static_roots: tuple[Path, ...]

    def log_message(self, format: str, *args) -> None:
        print(f"[goblin-eye] {self.address_string()} {format % args}\n", end="")

    def handle(self) -> None:
        try:
            super().handle()
        except (BrokenPipeError, ConnectionAbortedError, ConnectionResetError):
            self.close_connection = True

    def _json(self, value, status: HTTPStatus = HTTPStatus.OK) -> None:
        body = json.dumps(value, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if status == HTTPStatus.SERVICE_UNAVAILABLE:
            self.send_header("Retry-After", "5")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        try:
            if len(self.path) > 8192:
                raise ValueError("Request path is too long")
            self._get()
        except (ValueError, TypeError, KeyError) as exc:
            self._json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)
        except sqlite3.OperationalError as exc:
            self._database_error(exc)

    def _database_error(self, error: sqlite3.OperationalError) -> None:
        if not is_database_busy(error):
            raise error
        self._json({"error": "Database is busy. Try again shortly."}, HTTPStatus.SERVICE_UNAVAILABLE)

    def do_POST(self) -> None:
        try:
            length = int(self.headers.get('Content-Length','0'))
            if not 0 < length <= 16_384:
                raise ValueError('JSON body must be between 1 and 16384 bytes')
            raw = self.rfile.read(length)
            if len(raw) != length:
                raise ValueError('Incomplete JSON body')
            if not ipaddress.ip_address(self.client_address[0]).is_loopback:
                self._json({'error':'Companion writes require a local connection'}, HTTPStatus.FORBIDDEN)
                return
            origin = self.headers.get('Origin')
            host = self.headers.get('Host')
            if origin and origin != f'http://{host}':
                self._json({'error':'Cross-origin companion writes are not allowed'}, HTTPStatus.FORBIDDEN)
                return
            if self.headers.get('Content-Type', '').split(';',1)[0].strip().lower() != 'application/json':
                raise ValueError('Content-Type must be application/json')
            body = json.loads(raw)
            if not isinstance(body, dict):
                raise ValueError('JSON body must be an object')
            path = urlparse(self.path).path
            from goblin_eye.mcp_server import McpServer
            service = ResearchService(self.database, self.settings)
            server = McpServer(service, companion_writes=True, companion_author='player')
            if path == '/api/companion/entries':
                value = server._call('add_companion_entry', body, agent_view=False)
                self._json(value, HTTPStatus.CREATED)
                return
            if path.startswith('/api/companion/entries/') and path.endswith('/status'):
                parts = path.split('/')
                if len(parts) != 6 or not parts[4].isdigit():
                    raise ValueError('Invalid companion entry path')
                value = server._call('set_companion_status', {**body,'entry_id':int(parts[4])}, agent_view=False)
                self._json(value)
                return
            self._json({'error':'not found'}, HTTPStatus.NOT_FOUND)
        except (ValueError, TypeError, KeyError, json.JSONDecodeError) as exc:
            self._json({'error':str(exc)}, HTTPStatus.BAD_REQUEST)
        except sqlite3.OperationalError as exc:
            self._database_error(exc)

    def _get(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        service = ResearchService(self.database, self.settings)
        query = parse_qs(parsed.query)
        def arg(key, default=None): return query.get(key,[default])[0]
        if path == '/api/companion/context':
            self._json(service.companion_context());return
        if path == '/api/companion/entries':
            self._json(service.companion.list(arg('kind'),arg('status'),int(arg('limit','30')),int(arg('offset','0'))));return
        if path.startswith('/api/companion/entries/'):
            entry_id = int(path.rsplit('/',1)[-1])
            value = service.companion.get(entry_id)
            self._json(value or {'error':'not found'}, HTTPStatus.OK if value else HTTPStatus.NOT_FOUND)
            return
        if path in ('/api/world-search', '/api/acquisition-search', '/api/item-stat-keys', '/api/items-by-stat', '/api/items-by-effect', '/api/scan-summary', '/api/history-coverage',
                    '/api/killable-mob-values','/api/mob-profile','/api/mob-profiles','/api/mob-valuation', '/api/mob-valuation-coverage', '/api/mob-valuations', '/api/farming'):
            # Use the same schema, bounds and defaults as the agent interface.
            from goblin_eye.mcp_server import McpServer, TOOLS
            name = {'/api/world-search':'search_world_entities', '/api/acquisition-search':'search_acquisition_sources',
                '/api/item-stat-keys':'list_item_stats','/api/items-by-stat':'search_items_by_stat', '/api/items-by-effect':'search_items_by_effect',
                '/api/scan-summary':'get_scan_summary', '/api/history-coverage':'get_history_coverage',
                '/api/mob-valuation':'get_mob_valuation', '/api/mob-valuation-coverage':'get_mob_valuation_coverage',
                '/api/killable-mob-values':'search_killable_mob_values','/api/mob-profile':'get_mob_profile','/api/mob-profiles':'search_mob_profiles',
                '/api/mob-valuations':'search_mob_valuations', '/api/farming':'search_mob_valuations'}[path]
            properties = next(t['inputSchema']['properties'] for t in TOOLS if t['name']==name)
            converters = {'integer': int, 'number': float,
                          'boolean': lambda value: {'true': True, 'false': False}.get(value.lower(), value)}
            arguments = {k: converters.get(properties.get(k,{}).get('type'), str)(v[0])
                for k,v in query.items()}
            self._json(McpServer(service)._call(name, arguments, agent_view=False));return
        if path == '/api/scans':
            self._json(service.history.scans(arg('market_key','wow-forever'),int(arg('limit','50')),int(arg('offset','0'))));return
        if path == '/api/price-history':
            self._json(service.history.points(int(arg('item_id','0')),arg('market_key','wow-forever'),int(arg('limit','100')),
                int(arg('offset','0')),arg('start'),arg('end'),arg('item_key'),arg('period'),arg('source_key')));return
        if path == '/api/scan-history':
            self._json(service.history.local_series(int(arg('item_id','0')),arg('market_key','wow-forever'),arg('start'),arg('end'),int(arg('limit','100')),arg('period')));return
        if path == '/api/price-reference':
            self._json(service.history.reference(int(arg('item_id','0')),arg('market_key','wow-forever'),arg('start'),arg('end'),
                arg('source_key'),arg('period'),arg('item_key'),int(arg('minimum_samples','3'))));return
        if path == '/api/compare-scans':
            self._json(service.history.compare(int(arg('item_id','0')),arg('market_key','wow-forever'),int(arg('before_id','0')),int(arg('after_id','0'))));return
        if path == '/api/assertions':
            from goblin_eye.assertions import get_assertions
            self._json(get_assertions(self.database,arg('entity_type'),arg('entity_key'),int(arg('limit','50')),int(arg('offset','0'))));return
        if path == "/api/characters":
            self._json(service.characters.list())
            return
        if path.startswith("/api/characters/"):
            try:
                if path.endswith('/active-quests'):
                    value = service.characters.active_quests(int(path.split('/')[-2]),int(arg('limit','20')),int(arg('offset','0')))
                else:
                    value = service.characters.get(int(path.rsplit("/", 1)[-1]))
            except ValueError as exc:
                self._json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)
                return
            self._json(value or {"error": "not found"}, HTTPStatus.OK if value else HTTPStatus.NOT_FOUND)
            return
        if path == "/api/dashboard":
            result = self.server.dashboard_overview(service)
            if arg("include_next_data") == "1":
                result = {**result, "nextData": service.next_data()}
            self._json(result)
            return
        if path == "/api/health":
            self._json({"status": "ok", **service.summary()})
            return
        if path == "/api/market-observations":
            query = parse_qs(parsed.query)
            item_id = int(query["item_id"][0]) if query.get("item_id") else None
            market_key = query.get("market_key", [None])[0]
            limit = int(query.get("limit", ["250"])[0])
            self._json(service.market_observations(item_id, market_key, limit))
            return
        if path == "/api/evidence":
            query = parse_qs(parsed.query)
            self._json(service.search_evidence(query.get("q", [""])[0], int(query.get("limit", ["50"])[0])))
            return
        if path == "/api/items":
            query = parse_qs(parsed.query)
            try:
                value = service.graph.search_items(query.get("q", [""])[0],
                    int(query.get("limit", ["50"])[0]), int(query.get("offset", ["0"])[0]))
            except ValueError as exc:
                self._json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)
                return
            self._json(value)
            return
        if path == "/api/research-datasets":
            self._json(service.graph.datasets())
            return
        if path == "/api/acquisition":
            from goblin_eye.mcp_server import McpServer, TOOLS
            properties = next(t['inputSchema']['properties'] for t in TOOLS if t['name']=='get_item_acquisition')
            arguments = {k: int(v[0]) if properties.get(k,{}).get('type')=='integer' else v[0]
                for k,v in query.items()}
            self._json(McpServer(service)._call('get_item_acquisition', arguments, agent_view=False))
            return
        if path == "/api/market-depth":
            query = parse_qs(parsed.query)
            try:
                value = service.graph.market_depth(int(query.get("item_id",["0"])[0]),query.get("market_key",["wow-forever"])[0],
                    int(query.get("limit",["50"])[0]),int(query.get("offset",["0"])[0]),
                    int(query["snapshot_id"][0]) if query.get("snapshot_id") else None)
            except ValueError as exc:
                self._json({"error":str(exc)},HTTPStatus.BAD_REQUEST)
                return
            self._json(value)
            return
        if path.startswith("/api/world/"):
            try:
                _, _, _, entity_type, entity_id = path.split("/")
                query = parse_qs(parsed.query)
                value = service.graph.world_entity(entity_type,int(entity_id),
                    int(query.get("limit",["50"])[0]),int(query.get("offset",["0"])[0]))
            except ValueError as exc:
                self._json({"error":str(exc)},HTTPStatus.BAD_REQUEST)
                return
            self._json(value)
            return
        if path.startswith("/api/recipes/"):
            try:
                fact_id = int(path.rsplit("/", 1)[-1])
            except ValueError:
                self._json({"error": "invalid recipe fact id"}, HTTPStatus.BAD_REQUEST)
                return
            value = service.graph.recipe(fact_id)
            self._json(value or {"error": "not found"}, HTTPStatus.OK if value else HTTPStatus.NOT_FOUND)
            return
        if path.startswith("/api/items/"):
            try:
                item_id = int(path.rsplit("/", 1)[-1])
            except ValueError:
                self._json({"error": "invalid item id"}, HTTPStatus.BAD_REQUEST)
                return
            value = service.item(item_id)
            self._json(value or {"error": "not found"}, HTTPStatus.OK if value else HTTPStatus.NOT_FOUND)
            return
        if path == "/api/sources":
            self._json(service.sources())
            return
        if path == "/api/documents":
            query = parse_qs(parsed.query)
            self._json(service.documents(query.get("source_key", [None])[0], int(query.get("limit", ["100"])[0]),
                                         int(query.get("offset", ["0"])[0])))
            return
        if path.startswith("/api/documents/"):
            try:
                document_id = int(path.rsplit("/", 1)[-1])
            except ValueError:
                self._json({"error": "invalid document id"}, HTTPStatus.BAD_REQUEST)
                return
            value = service.document(document_id,int(arg("offset","0")),int(arg("limit","100000")))
            self._json(value or {"error": "not found"}, HTTPStatus.OK if value else HTTPStatus.NOT_FOUND)
            return
        if path == "/api/next-data":
            self._json(service.next_data())
            return
        if path.startswith("/api/"):
            self._json({"error": "not found"}, HTTPStatus.NOT_FOUND)
            return
        self._static(path)

    def _static(self, request_path: str) -> None:
        relative = "index.html" if request_path in ("", "/") else request_path.lstrip("/")
        if ".." in Path(relative).parts:
            self.send_error(HTTPStatus.BAD_REQUEST)
            return
        candidate = None
        for root in self.static_roots:
            path = (root / relative).resolve()
            if not path.is_relative_to(root.resolve()):
                self.send_error(HTTPStatus.BAD_REQUEST, 'Static path must stay inside the web directory')
                return
            if path.is_file():
                candidate = path
                break
        if not candidate:
            candidate = self.static_roots[-1] / "index.html"
        if not candidate.is_file():
            self.send_error(HTTPStatus.NOT_FOUND, "Build the web UI with `npm install` and `npm run build`.")
            return
        body = candidate.read_bytes()
        content_type = mimetypes.guess_type(candidate.name)[0] or "application/octet-stream"
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def prepare_alts_export(database: Database, settings: Settings, *, periodic=False) -> None:
    if settings.auto_import_alts_forever:
        from goblin_eye.ingestion.item_export_setup import ensure_item_exports
        diagnostics.event('compatibility_check', periodic=periodic)
        try:
            exports=ensure_item_exports(PROJECT_ROOT,settings.alts_forever_paths)
            diagnostics.event('compatibility_result', installations=len(exports),
                              repaired=sum(int(e['changed']) for e in exports))
            if not exports and settings.alts_forever_paths:
                raise ValueError('Alts Forever manifest missing for the configured save. Check the installation path.')
            if exports:
                from datetime import datetime, timezone
                with database.transaction() as c:
                    previous = c.execute("SELECT last_error FROM sources WHERE source_key='local-alts-forever-export'").fetchone()
                if periodic and not any(row['changed'] for row in exports) and previous and not previous[0]:
                    return
                with database.write_transaction() as c:
                    c.execute('''INSERT INTO sources(source_key,name,source_type,trust_rank,last_success_at,notes)
                        VALUES ('local-alts-forever-export','Alts numeric export setup','local_configuration',1,?,?)
                        ON CONFLICT(source_key) DO UPDATE SET last_error=NULL,last_success_at=excluded.last_success_at,notes=excluded.notes''',
                        (datetime.now(timezone.utc).isoformat(),'Verified exporter files in '+str(len(exports))+' Alts installations. After a repair, /reload to load the exporter, then /reload again or log out to save the capture. Check character export times separately.'))
                if previous and previous[0]:
                    diagnostics.event('export_setup_recovered')
        except (OSError,ValueError) as error:
            diagnostics.event('compatibility_failed', reason=diagnostics.reason(error))
            import logging
            with database.transaction() as c:
                previous = c.execute("SELECT last_error FROM sources WHERE source_key='local-alts-forever-export'").fetchone()
            if previous and previous[0] == str(error):
                return
            logging.warning('Alts Forever numeric export setup failed: %s',error)
            with database.write_transaction() as c:
                c.execute('''INSERT INTO sources(source_key,name,source_type,trust_rank,last_error)
                    VALUES ('local-alts-forever-export','Alts numeric export setup','local_configuration',1,?)
                    ON CONFLICT(source_key) DO UPDATE SET last_error=excluded.last_error''',(str(error),))


def log_directory(database: Database) -> Path:
    """Keep diagnostics next to the database in use, so a test or alternate
    database never writes into the project's own logs."""
    project_data = (PROJECT_ROOT / 'data').resolve()
    parent = Path(database.path).resolve().parent
    if parent == project_data or project_data in parent.parents:
        return project_data / 'logs'
    return parent / 'logs'


def serve(database: Database, settings: Settings, *, replaced=lambda: False, open_browser=False) -> None:
    RequestHandler.database = database
    RequestHandler.settings = settings
    RequestHandler.static_roots = (PROJECT_ROOT / "web" / "dist", PROJECT_ROOT / "web" / "public")
    try:
        server = LocalHTTPServer((settings.host, settings.port), RequestHandler)
    except OSError as error:
        if error.errno == errno.EADDRINUSE or getattr(error, 'winerror', None) == 10048:
            raise ValueError(f'Port {settings.port} is in use by another listener. '
                             'Close it or change the port in config.json.') from error
        raise
    diagnostics.start(log_directory(database))
    diagnostics.source_baseline(database)
    if settings.prune_superseded_research:
        from goblin_eye.retention import prune_in_background
        prune_in_background(database)
    prepare_alts_export(database, settings)
    from goblin_eye.ingestion.bounded import WATCHERS
    WATCHERS.clear()
    watcher = None
    ahledger_watcher = None
    professiondb_watcher = None
    foreverguide_watcher = None
    local_ahledger_watcher = None
    alts_watcher = None
    static_watchers = []
    if settings.auto_import_questie_saved:
        from goblin_eye.ingestion.questie_saved import QuestieSavedWatcher
        questie_saved_watcher = QuestieSavedWatcher(database,settings.questie_saved_paths,settings.watch_interval_seconds)
        questie_saved_watcher.start()
        static_watchers.append(questie_saved_watcher)
    for enabled, watcher_type, paths in (
        (settings.auto_import_questiedb, QuestieDbWatcher, settings.questiedb_paths),
        (settings.auto_import_mapzeroth, MapzerothWatcher, settings.mapzeroth_paths),
    ):
        if enabled:
            static_watcher = watcher_type(database, paths)
            static_watcher.start()
            static_watchers.append(static_watcher)
    if settings.auto_sync_official:
        official_watcher = BlizzardResearchWatcher(database, settings.external_refresh_minutes)
        official_watcher.start()
        static_watchers.append(official_watcher)
    if settings.auto_import_alts_forever:
        alts_watcher = AltsForeverWatcher(database, settings.alts_forever_paths, settings.watch_interval_seconds,
            check_export=lambda: prepare_alts_export(database, settings, periodic=True))
        alts_watcher.start()
    if settings.auto_import_ahledger_scans:
        local_ahledger_watcher = LocalAHLedgerWatcher(database,settings.ahledger_scan_paths,settings.watch_interval_seconds)
        local_ahledger_watcher.economic_period = settings.economic_period
        local_ahledger_watcher.history_limit = settings.local_scan_history_limit
        local_ahledger_watcher.start()
    if settings.auto_import_foreverguide:
        foreverguide_watcher = ForeverGuideWatcher(database, settings.foreverguide_paths)
        foreverguide_watcher.start()
    if settings.auto_import_professiondb:
        professiondb_watcher = ProfessionDBWatcher(database, settings.professiondb_paths)
        professiondb_watcher.start()
    if settings.auto_discover_auctionator:
        watcher = AuctionatorWatcher(
            database,
            lambda: discover_auctionator_files(settings.auctionator_paths),
            settings.watch_interval_seconds,
        )
        watcher.adapter.economic_period = settings.economic_period
        watcher.adapter.history_limit = settings.local_scan_history_limit
        watcher.start()
    if settings.auto_sync_ahledger:
        ahledger_watcher = AHLedgerWatcher(database, settings.external_refresh_minutes)
        ahledger_watcher.adapter.economic_period = settings.economic_period
        ahledger_watcher.start()
    url = f"http://{settings.host}:{settings.port}/"
    print(f"{settings.display_name} running at {url}")
    print("Leave this window open while using Goblin Eye. Press Ctrl+C to stop.")
    try:
        # Keep WAL open between requests and watcher passes. Otherwise the
        # last connection can take an exclusive lock for checkpoint/cleanup.
        with closing(database.connect()) as anchor:
            anchor.execute("SELECT 1 FROM sqlite_schema LIMIT 1").fetchall()
            if open_browser and not replaced():
                import webbrowser
                try:
                    webbrowser.open(url)
                except (OSError, webbrowser.Error):
                    print(f"Open {url} in your browser.")
            server.timeout = 0.25
            while not replaced():
                server.handle_request()
            print("Another Goblin Eye launch requested a restart. Closing this dashboard.")
    except KeyboardInterrupt:
        pass
    finally:
        for static_watcher in static_watchers:
            static_watcher.stop()
        if watcher:
            watcher.stop()
        if ahledger_watcher:
            ahledger_watcher.stop()
        if professiondb_watcher:
            professiondb_watcher.stop()
        if foreverguide_watcher:
            foreverguide_watcher.stop()
        if local_ahledger_watcher:
            local_ahledger_watcher.stop()
        if alts_watcher:
            alts_watcher.stop()
        server.server_close()
        diagnostics.event('dashboard_stop')
        diagnostics.stop()
