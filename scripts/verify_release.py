"""Verify a built release ZIP the way a recipient receives it.

The portable core validates the archive independently of its manifest, extracts
the archive, migrates a fresh database, and drives both MCP entry points over
stdio. Windows additionally exercises the shipped PowerShell and .cmd
launchers. No game client, addon or network access is used.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
EMPTY_TABLES = ("character_snapshots", "auction_rows", "price_observations",
                "research_datasets", "source_documents", "companion_entries")
FORBIDDEN_PARTS = {
    "data", "tests", "scripts", ".venv", "venv", "node_modules", ".git", ".github",
    "__pycache__", ".idea", ".vscode", ".pytest_cache", ".mypy_cache", "reports",
    "packaging", "fixtures", "characters", "tmp", "research", "mapjobs", "backups",
    "voice-lab", "sig", "ack", "act", "ctl", "presence",
}
# Only rejected at the archive root, so the published web/dist stays allowed.
FORBIDDEN_ROOTS = {"dist", "build", "releases"}
FORBIDDEN_NAMES = {
    ".mcp.json", ".mcp.jsonc", ".codex", ".claude", "config.json", "mcp_config.json",
    "kilo.json", "state.json", "transcripts.json", "speech-settings.json",
    "neural-voice.json", "bridge.lock",
}
EXCLUDED_PRIVATE_DOCS = {
    "docs/HELLFIRE_FARM_HANDOFF.md",
    "docs/LOOT_BASELINE_ACCEPTANCE.md",
}
EXCLUDED_SUFFIXES = {".pyc", ".pyo", ".pyd", ".db", ".sqlite", ".sqlite3", ".log", ".zip"}
DISALLOWED_BINARY_SUFFIXES = {
    ".exe", ".dll", ".so", ".dylib", ".bin", ".png", ".tga", ".jpg", ".jpeg",
    ".gif", ".ico", ".bmp", ".webp", ".wav", ".mp3", ".ogg", ".flac",
    ".woff", ".woff2", ".ttf", ".otf", ".pdf",
}
ALLOWED_ROOT_FILES = {
    ".gitattributes", ".gitignore", "AGENTS.md", "CHANGELOG.md", "CLAUDE.md",
    "CONTRIBUTING.md", "INSTALL-PYTHON.md", "LICENSE", "README.md",
    "REQUIREMENTS.md", "SECURITY.md", "THIRD_PARTY_NOTICES.md",
    "Run-Goblin-Eye.ps1", "Set-Goblin-Eye-Storage.ps1", "runtime-storage.json",
    "Start-Agent.cmd", "Start-Goblin-Eye.cmd",
    "START-HERE.md", "config.example.json", "requirements.txt",
    "pyproject.toml", "package.json", "package-lock.json",
    "Goblin-Eye-Chat/AGENTS.md",
}
ALLOWED_ROOT_TREES = (
    "src", "migrations", "docs", "integrations/alts-forever",
    "python", "web/src", "web/public", "web/dist",
)
REQUIRED_ARCHIVE_FILES = (
    "runtime-storage.json",
    "Set-Goblin-Eye-Storage.ps1",
    "Run-Goblin-Eye.ps1",
    "Start-Goblin-Eye.cmd",
    "Start-Agent.cmd",
    "config.example.json",
    "integrations/alts-forever/GoblinEyeExport.lua",
    "src/goblin_eye/__init__.py",
    "src/goblin_eye/__main__.py",
    "web/dist/assets/main.js",
    "migrations/001_initial.sql",
    "python/python.exe",
    "python/.goblin-eye-python.json",
    "Goblin-Eye-Chat/AGENTS.md",
)
PRIVATE_PATTERNS = (
    (re.compile(rb"\\(?:Users|Documents and Settings|OneDrive)\\[^\\/\r\n]+"), "user profile path"),
    (re.compile(rb"\\\\\\\\[A-Za-z0-9_.-]+\\\\"), "UNC network path"),
    (re.compile(rb"/(?:Users|home|root|Volumes)/[A-Za-z0-9_.-]+/"), "absolute POSIX home path"),
    (re.compile(rb"file:///[A-Za-z]:"), "local file URI"),
)
MINIMUM_TOOLS = 36
HANDSHAKE = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {},
        "clientInfo": {"name": "release-verification", "version": "1"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
        "name": "get_source_health", "arguments": {}}},
]


def fail(message: str) -> None:
    raise SystemExit(f"VERIFICATION FAILED: {message}")


def default_archive() -> Path:
    version = re.search(r'__version__\s*=\s*"([^"]+)"',
                        (ROOT / "src/goblin_eye/__init__.py").read_text(encoding="utf-8")).group(1)
    return ROOT / "dist" / f"Goblin-Eye-{version}-Windows.zip"


def interpreter(root: Path) -> str:
    """Prefer the interpreter bundled in the archive over the verifier's own.

    A player has no system Python, so the shipped interpreter is the only one
    that matters. It is Windows-specific, so other hosts fall back to sys.executable.
    """
    bundled = root / "python" / "python.exe"
    if os.name == "nt" and bundled.is_file():
        return str(bundled)
    return sys.executable


def _python_tree_digest(target: Path) -> str:
    entries = []
    for path in sorted(target.rglob("*")):
        if path.is_file() and path.name != ".goblin-eye-python.json":
            entries.append(f"{path.relative_to(target).as_posix()}:{hashlib.sha256(path.read_bytes()).hexdigest()}")
    return hashlib.sha256("\n".join(entries).encode()).hexdigest()


def verify_bundled_runtime(root: Path) -> str:
    """Prove the archive's own interpreter works before anything depends on it."""
    exe = root / "python" / "python.exe"
    stamp = root / "python" / ".goblin-eye-python.json"
    if not exe.is_file():
        fail("the archive does not contain the bundled python/python.exe")
    if not stamp.is_file():
        fail("the bundled runtime is not stamped with its pinned hash")
    recorded = json.loads(stamp.read_text(encoding="utf-8"))
    if not recorded.get("version") or len(str(recorded.get("sha256", ""))) != 64:
        fail("the bundled runtime stamp does not record a version and archive hash")
    pin_path = ROOT / "scripts" / "python_runtime.json"
    if pin_path.is_file():
        pin = json.loads(pin_path.read_text(encoding="utf-8"))
        if recorded.get("version") != pin.get("version") or recorded.get("sha256") != pin.get("sha256"):
            fail("the bundled runtime stamp disagrees with scripts/python_runtime.json")
        for required_name in pin.get("required_files", ()):
            if not (root / "python" / required_name).is_file():
                fail(f"bundled Python runtime is missing pinned file: {required_name}")
        if _python_tree_digest(root / "python") != pin.get("tree_sha256"):
            fail("bundled Python runtime tree digest does not match scripts/python_runtime.json")
    # The stdlib lives in the bundled python3*.zip and SQLite in _sqlite3.pyd. If either was
    # dropped from the archive, this is where it shows up.
    environment = {k: v for k, v in os.environ.items() if k != "PYTHONPATH"}
    probe = subprocess.run([str(exe), "-c", "import sqlite3, sys; print('%d.%d' % sys.version_info[:2])"],
                           cwd=root, env=environment, capture_output=True, text=True, timeout=120)
    if probe.returncode != 0:
        fail(f"the bundled interpreter cannot start: {probe.stderr.strip()[:300]}")
    return f"Python {probe.stdout.strip()} bundled, hash-stamped, sqlite3 available"


def run(command: list[str], cwd: Path, **kwargs) -> subprocess.CompletedProcess:
    environment = dict(os.environ, PYTHONPATH=str(cwd / "src"), PYTHONUNBUFFERED="1")
    return subprocess.run(command, cwd=cwd, env=environment, capture_output=True, text=True, **kwargs)


def _is_allowed_archive_relpath(rel: str) -> bool:
    if rel in EXCLUDED_PRIVATE_DOCS:
        return False
    if rel == "PACKAGE-MANIFEST.json" or rel in ALLOWED_ROOT_FILES:
        return True
    return any(rel.startswith(f"{tree}/") for tree in ALLOWED_ROOT_TREES)


def _verify_neutral_config_bytes(raw: bytes) -> None:
    try:
        settings = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        fail(f"config.example.json is invalid: {exc}")
    if settings.get("database_path") != "data/goblin-eye.db":
        fail("config.example.json must keep a relative database_path")
    if any(settings.get(key) for key in settings if key.endswith("_paths")):
        fail("config.example.json must not ship configured local paths")
    for key in ("auto_import_questiedb", "auto_import_mapzeroth", "auto_import_foreverguide",
                "auto_import_professiondb", "auto_import_ahledger_scans", "auto_import_alts_forever",
                "auto_discover_auctionator", "auto_sync_ahledger", "auto_sync_official"):
        if settings.get(key) is not True:
            fail(f"config.example.json must enable automatic import: {key}")
    for key in ("local_faction", "local_ruleset", "local_region", "local_realm"):
        if settings.get(key) != "unknown":
            fail(f"config.example.json must not assert a player's market: {key}")


def verify_archive_contents(archive_path: Path) -> tuple[dict, int]:
    """Independently recompute archive contents/hashes and verify against manifest."""
    if not archive_path.is_file():
        fail(f"archive not found: {archive_path}. Run scripts/build_release.py first.")
    actual: dict[str, dict[str, int | str]] = {}
    config_bytes: bytes | None = None
    init_bytes: bytes | None = None
    manifest_bytes: bytes | None = None
    seen_members: set[str] = set()

    with zipfile.ZipFile(archive_path) as archive:
        if archive.testzip() is not None:
            fail("archive integrity")
        for info in archive.infolist():
            if info.is_dir():
                continue
            member_name = info.filename
            if member_name in seen_members:
                fail(f"duplicate archive member: {member_name}")
            seen_members.add(member_name)
            if not member_name or "\\" in member_name or member_name.startswith("/"):
                fail(f"unsafe archive member: {member_name}")
            posix = PurePosixPath(member_name)
            if posix.is_absolute() or any(part in {"", ".", ".."} for part in posix.parts):
                fail(f"unsafe archive member: {member_name}")
            if posix.parts[0] != "Goblin-Eye" or len(posix.parts) < 2:
                fail(f"the archive does not contain a single Goblin-Eye folder: {member_name}")
            rel_parts = posix.parts[1:]
            rel = "/".join(rel_parts)

            if rel_parts[0] in FORBIDDEN_ROOTS:
                fail(f"generated directory shipped in the archive: {member_name}")
            if FORBIDDEN_PARTS.intersection(rel_parts):
                fail(f"excluded path shipped in the archive: {member_name}")
            if FORBIDDEN_NAMES.intersection(rel_parts):
                fail(f"local or agent-local config shipped in the archive: {member_name}")
            if not _is_allowed_archive_relpath(rel):
                fail(f"disallowed or non-allowlisted path shipped in the archive: {member_name}")

            raw = archive.read(member_name)
            actual[rel] = {"bytes": len(raw), "sha256": hashlib.sha256(raw).hexdigest()}

            if rel_parts[0] != "python":
                suffix = PurePosixPath(rel).suffix.lower()
                if suffix in EXCLUDED_SUFFIXES or suffix in DISALLOWED_BINARY_SUFFIXES or PurePosixPath(rel).name.endswith(".egg-info"):
                    fail(f"disallowed binary or excluded file suffix in archive: {member_name}")
                for pattern, description in PRIVATE_PATTERNS:
                    if pattern.search(raw):
                        fail(f"{description} found in {member_name}")
                try:
                    raw.decode("utf-8")
                except UnicodeDecodeError as exc:
                    fail(f"{member_name} is not valid UTF-8 text: {exc}")

            if rel == "config.example.json":
                config_bytes = raw
            elif rel == "src/goblin_eye/__init__.py":
                init_bytes = raw
            elif rel == "PACKAGE-MANIFEST.json":
                manifest_bytes = raw

    for required in REQUIRED_ARCHIVE_FILES:
        if required not in actual:
            fail(f"required archive file is missing: {required}")
        if actual[required]["bytes"] == 0:
            fail(f"required archive file is empty: {required}")

    assert config_bytes is not None and init_bytes is not None
    _verify_neutral_config_bytes(config_bytes)

    if manifest_bytes is None:
        fail("PACKAGE-MANIFEST.json is missing from the archive")
    try:
        manifest = json.loads(manifest_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        fail(f"PACKAGE-MANIFEST.json is invalid: {exc}")

    manifest_files = manifest.get("files")
    if not isinstance(manifest_files, dict):
        fail("PACKAGE-MANIFEST.json does not contain a valid files mapping")

    shipped = {name: details for name, details in actual.items() if name != "PACKAGE-MANIFEST.json"}
    extra_in_archive = sorted(set(shipped) - set(manifest_files))
    if extra_in_archive:
        fail(f"archive contains files omitted from PACKAGE-MANIFEST.json: {extra_in_archive}")
    missing_from_archive = sorted(set(manifest_files) - set(shipped))
    if missing_from_archive:
        fail(f"manifest lists missing file(s): {missing_from_archive}")

    for name, details in manifest_files.items():
        if not isinstance(details, dict):
            fail(f"manifest entry is invalid: {name}")
        if details.get("bytes") != shipped[name]["bytes"]:
            fail(f"manifest byte count mismatch: {name}")
        if details.get("sha256") != shipped[name]["sha256"]:
            fail(f"manifest hash mismatch: {name}")

    version_match = re.search(r'__version__\s*=\s*"([^"]+)"', init_bytes.decode("utf-8"))
    if not version_match or manifest.get("version") != version_match.group(1):
        fail("manifest version does not match src/goblin_eye/__init__.py in the archive")
    if manifest.get("personal_data_included") is not False:
        fail("manifest must record personal_data_included as false")
    if manifest.get("wow_ai_included") or manifest.get("desktop_speech_included"):
        fail("manifest must not claim retired chat or speech components are included")

    return manifest, len(manifest_files)


def extract(archive_path: Path) -> Path:
    verify_archive_contents(archive_path)
    temporary = Path(tempfile.mkdtemp(prefix="goblin-eye-release-"))
    # The extraction parent deliberately contains spaces, which is how a
    # recipient's Documents folder usually looks. Archive members already carry
    # their own "Goblin-Eye" folder.
    workspace = temporary / "Goblin Eye With Spaces"
    workspace.mkdir()
    with zipfile.ZipFile(archive_path) as archive:
        archive.extractall(workspace)
    root = workspace / "Goblin-Eye"
    if not root.is_dir():
        fail("the archive does not contain a single Goblin-Eye folder")
    return root


def verify_fresh_install(root: Path, python: str) -> int:
    for stale in ("config.json", ".venv", "node_modules"):
        if (root / stale).exists():
            fail(f"fresh archive contains {stale}")
    result = run([python, "-m", "goblin_eye", "init"], root, timeout=180)
    if result.returncode != 0:
        fail(f"init failed: {result.stdout}{result.stderr}")
    if (root / "config.json").exists():
        fail("init must not create a config.json")
    database_path = root / "data" / "goblin-eye.db"
    if not database_path.is_file():
        fail("init did not create the database")
    with sqlite3.connect(database_path) as connection:
        for table in EMPTY_TABLES:
            count = connection.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0]
            if count:
                fail(f"a fresh database contains {count} row(s) in {table}")
        applied = connection.execute("SELECT COUNT(*) FROM schema_migrations").fetchone()[0]
    migrations = len(list((root / "migrations").glob("*.sql")))
    if applied != migrations:
        fail(f"applied {applied} migrations but the archive ships {migrations}")
    return applied


def verify_mcp(root: Path, python: str, command: str, expect_write_tool: bool) -> int:
    result = run([python, "-m", "goblin_eye", command], root,
                 input="".join(json.dumps(message) + "\n" for message in HANDSHAKE),
                 timeout=120)
    if result.returncode != 0:
        fail(f"{command} exited {result.returncode}: {result.stdout}{result.stderr}")
    replies = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
    if [reply.get("id") for reply in replies] != [1, 2, 3]:
        fail(f"{command} returned unexpected reply ids: {[r.get('id') for r in replies]}")
    if any("error" in reply or reply.get("result", {}).get("isError") for reply in replies):
        fail(f"{command} returned a protocol or tool error")
    tools = replies[1]["result"]["tools"]
    health = replies[2]["result"]["structuredContent"]["result"]
    if not health.get("research_imports", {}).get("questiedb"):
        fail("questiedb import is not enabled by default")
    if not health.get("research_imports", {}).get("mapzeroth"):
        fail("mapzeroth import is not enabled by default")
    if health.get("price_record_count") or health.get("snapshot_count"):
        fail("a fresh install reported auction evidence")
    context = health.get("auction_context") or {}
    if any(context.get(key) != "unknown" for key in ("faction", "ruleset", "region")):
        fail("a fresh install must not assert a local market identity")
    names = {tool["name"] for tool in tools}
    if len(tools) < MINIMUM_TOOLS:
        fail(f"{command} exposed only {len(tools)} tools (expected at least {MINIMUM_TOOLS})")
    if "get_source_health" not in names:
        fail(f"{command} does not expose get_source_health")
    if expect_write_tool and "add_companion_entry" not in names:
        fail("companion-mcp does not expose companion writes")
    if not expect_write_tool and "add_companion_entry" in names:
        fail("read-only mcp must not expose companion writes")
    return len(tools)


def verify_windows_launchers(root: Path) -> None:
    launcher = ["powershell.exe", "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass",
                "-File", str(root / "Run-Goblin-Eye.ps1")]
    result = subprocess.run(launcher + ["-InitializeOnly"], cwd=root, capture_output=True,
                            text=True, timeout=300)
    if result.returncode != 0:
        fail(f"Run-Goblin-Eye.ps1 -InitializeOnly failed: {result.stdout}{result.stderr}")
    # The launcher must use the bundled interpreter and must not build a venv.
    if (root / ".venv").exists():
        fail("the launcher created a .venv; the bundled runtime removes that step")
    settings = json.loads((root / "config.json").read_text(encoding="utf-8"))
    if not (settings.get("auto_import_questiedb") and settings.get("auto_import_mapzeroth")
            and settings.get("auto_import_alts_forever")):
        fail("the launcher wrote a config.json without the automatic imports")
    # The whole tree already sits under a path containing spaces.
    protocol = "".join(json.dumps(message) + "\n" for message in HANDSHAKE)
    result = subprocess.run(["cmd.exe", "/d", "/c", str(root / "Start-Agent.cmd")], cwd=root,
                            input=protocol, capture_output=True, text=True, timeout=120)
    if result.returncode != 0:
        fail(f"Start-Agent.cmd failed from a path with spaces: {result.stdout}{result.stderr}")
    replies = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
    if any("error" in reply or reply.get("result", {}).get("isError") for reply in replies):
        fail("Start-Agent.cmd returned a protocol or tool error from a spaced path")

    ro_result = subprocess.run(launcher + ["-ReadOnlyMcp"], cwd=root, input=protocol,
                               capture_output=True, text=True, timeout=120)
    if ro_result.returncode != 0:
        fail(f"Run-Goblin-Eye.ps1 -ReadOnlyMcp failed: {ro_result.stdout}{ro_result.stderr}")
    ro_replies = [json.loads(line) for line in ro_result.stdout.splitlines() if line.strip()]
    if len(ro_replies) != 3 or any("error" in reply or reply.get("result", {}).get("isError") for reply in ro_replies):
        fail("Run-Goblin-Eye.ps1 -ReadOnlyMcp returned a protocol or tool error")
    ro_names = {tool["name"] for tool in ro_replies[1]["result"]["tools"]}
    if "get_source_health" not in ro_names or "add_companion_entry" in ro_names:
        fail("Run-Goblin-Eye.ps1 -ReadOnlyMcp tool surface did not match read-only MCP")


def verify_dashboard(root: Path) -> None:
    bundle = (root / "web/dist/assets/main.js").read_text(encoding="utf-8")
    if "World entities:" not in bundle:
        fail("the prebuilt dashboard bundle is stale or incomplete")
    # The local market identity must never be baked into the shipped interface.
    if "Horde / PvP" in bundle or "Horde/PvP" in bundle:
        fail("the shipped dashboard still asserts a faction/ruleset")


def verify_alts_export_and_workspace(root: Path) -> None:
    export_lua = root / "integrations/alts-forever/GoblinEyeExport.lua"
    if not export_lua.is_file() or export_lua.stat().st_size == 0:
        fail("integrations/alts-forever/GoblinEyeExport.lua is missing or empty")
    chat_agents = root / "Goblin-Eye-Chat/AGENTS.md"
    if not chat_agents.is_file() or chat_agents.stat().st_size == 0:
        fail("Goblin-Eye-Chat/AGENTS.md is missing or empty")


def main() -> int:
    archive_path = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else default_archive()
    _, manifest_files = verify_archive_contents(archive_path)
    root = extract(archive_path)
    runtime = verify_bundled_runtime(root)
    python = interpreter(root)
    migrations = verify_fresh_install(root, python)
    verify_dashboard(root)
    verify_alts_export_and_workspace(root)
    tool_count = verify_mcp(root, python, "mcp", expect_write_tool=False)
    companion_tools = verify_mcp(root, python, "companion-mcp", expect_write_tool=True)
    report = {
        "archive": archive_path.name,
        "archive_integrity": "passed",
        "independent_archive_validation": "passed",
        "manifest_files": manifest_files,
        "bundled_runtime": runtime,
        "interpreter_used": "bundled" if python != sys.executable else "host python (bundled runtime is Windows-only)",
        "fresh_install": "passed",
        "empty_personal_database": "passed",
        "migrations": migrations,
        "read_only_mcp": "passed",
        "read_only_tools": tool_count,
        "companion_mcp": "passed",
        "companion_tools": companion_tools,
        "neutral_local_market": "passed",
        "prebuilt_dashboard": "passed",
        "alts_export": "passed",
        "no_ai_subscription_required_for_dashboard": True,
        "personal_data_included": False,
    }
    if os.name == "nt":
        verify_windows_launchers(root)
        report["windows_launchers"] = "passed"
        report["paths_with_spaces"] = "passed"
    else:
        report["windows_launchers"] = "skipped: not a Windows host"
    # The version contains dots, so build the name explicitly.
    report_path = archive_path.with_name(archive_path.name.removesuffix(".zip") + ".validation.json")
    report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
