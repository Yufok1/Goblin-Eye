"""Build the deterministic Windows share ZIP from an explicit file allowlist.

The archive is built only from files this repository publishes. It never walks
the working directory wholesale, never imports personal evidence, and never
writes into the source checkout. Identical inputs produce an identical ZIP.
"""
from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "dist"

ROOT_FILES = (
    ".gitattributes", ".gitignore", "AGENTS.md", "CHANGELOG.md", "CLAUDE.md",
    "CONTRIBUTING.md", "INSTALL-PYTHON.md", "LICENSE", "README.md",
    "REQUIREMENTS.md", "SECURITY.md", "THIRD_PARTY_NOTICES.md",
    "Run-Goblin-Eye.ps1", "Set-Goblin-Eye-Storage.ps1", "runtime-storage.json",
    "Start-Agent.cmd", "Start-Goblin-Eye.cmd",
    "START-HERE.md", "config.example.json", "requirements.txt",
    "pyproject.toml", "package.json", "package-lock.json",
    "Goblin-Eye-Chat/AGENTS.md",
)
ROOT_TREES = (
    "src", "migrations", "docs", "integrations/alts-forever",
    "python", "web/src", "web/public", "web/dist",
)
VENDORED_ROOT = "python"
# Matched anywhere in a relative path.
EXCLUDED_PARTS = {
    "__pycache__", "node_modules", ".venv", "venv", ".git", ".github", ".idea",
    ".vscode", ".pytest_cache", ".mypy_cache", "data", "tests", "scripts",
    "reports", "packaging", "fixtures", "characters",
}
EXCLUDED_RUNTIME_PARTS = {
    "tmp", "research", "mapjobs", "backups", "voice-lab",
    "sig", "ack", "act", "ctl", "presence",
}
EXCLUDED_PRIVATE_DOCS = {
    "docs/HELLFIRE_FARM_HANDOFF.md",
    "docs/LOOT_BASELINE_ACCEPTANCE.md",
}
# Matched only as a top-level directory, so web/dist stays publishable while the
# generated /dist output directory never is.
EXCLUDED_ROOTS = {"dist", "build", "releases"}
EXCLUDED_SUFFIXES = {".pyc", ".pyo", ".pyd", ".db", ".sqlite", ".sqlite3", ".log", ".zip"}
DISALLOWED_BINARY_SUFFIXES = {
    ".exe", ".dll", ".so", ".dylib", ".bin", ".png", ".tga", ".jpg", ".jpeg",
    ".gif", ".ico", ".bmp", ".webp", ".wav", ".mp3", ".ogg", ".flac",
    ".woff", ".woff2", ".ttf", ".otf", ".pdf",
}
REQUIRED_FILES = (
    "runtime-storage.json", "Set-Goblin-Eye-Storage.ps1",
    "integrations/alts-forever/GoblinEyeExport.lua",
    "src/goblin_eye/__main__.py",
    "src/goblin_eye/ingestion/static_watcher.py",
    "src/goblin_eye/ingestion/discovery.py",
    "src/goblin_eye/ingestion/foreverguide_dungeons.py",
    "web/dist/assets/main.js",
    "migrations/001_initial.sql",
    "python/python.exe",
    "python/.goblin-eye-python.json",
    "Goblin-Eye-Chat/AGENTS.md",
)

# Absolute machine paths must never reach a public archive. These are structural
# patterns, not personal names, so they stay correct for any contributor.
# Documented WoW client locations such as "C:\Program Files\World of Warcraft"
# are legitimate content in discovery.py and the setup docs, so only user-scoped
# locations are rejected here.
PRIVATE_PATTERNS = (
    (re.compile(rb"\\(?:Users|Documents and Settings|OneDrive)\\[^\\/\r\n]+"), "user profile path"),
    (re.compile(rb"\\\\\\\\[A-Za-z0-9_.-]+\\\\"), "UNC network path"),
    (re.compile(rb"/(?:Users|home|root|Volumes)/[A-Za-z0-9_.-]+/"), "absolute POSIX home path"),
    (re.compile(rb"file:///[A-Za-z]:"), "local file URI"),
)
# Agent-local configuration is matched by name, because .gitignore legitimately
# mentions these paths in order to exclude them.
FORBIDDEN_NAMES = {
    ".mcp.json", ".mcp.jsonc", ".codex", ".claude", "config.json", "mcp_config.json",
    "kilo.json", "state.json", "transcripts.json", "speech-settings.json",
    "neural-voice.json", "bridge.lock",
}
# A fixed DOS timestamp keeps the archive byte-identical across runs.
FIXED_TIMESTAMP = (1980, 1, 1, 0, 0, 0)


def is_allowlisted_path(name: str) -> bool:
    if not name or "\\" in name or name.startswith("/"):
        return False
    posix = PurePosixPath(name)
    if posix.is_absolute() or any(part in {"", ".", ".."} for part in posix.parts):
        return False
    if name in EXCLUDED_PRIVATE_DOCS:
        return False
    if name == "PACKAGE-MANIFEST.json" or name in ROOT_FILES:
        return True
    return any(name.startswith(f"{tree}/") for tree in ROOT_TREES)


def project_version(root: Path = ROOT) -> str:
    declared = {}
    init = re.search(r'__version__\s*=\s*"([^"]+)"', (root / "src/goblin_eye/__init__.py").read_text(encoding="utf-8"))
    declared["src/goblin_eye/__init__.py"] = init.group(1) if init else None
    for name in ("pyproject.toml", "package.json", "package-lock.json"):
        body = (root / name).read_text(encoding="utf-8")
        found = re.search(r'^\s*version\s*=\s*"([^"]+)"', body, re.M) if name.endswith(".toml") \
            else re.search(r'"version"\s*:\s*"([^"]+)"', body)
        declared[name] = found.group(1) if found else None
    mismatched = {name: value for name, value in declared.items() if value != declared["pyproject.toml"]}
    if None in declared.values() or mismatched:
        raise SystemExit(f"Version fields disagree; update CHANGELOG.md and every version file: {declared}")
    return declared["pyproject.toml"]


def collect(root: Path = ROOT) -> dict[str, bytes]:
    files: dict[str, bytes] = {}
    for name in ROOT_FILES:
        path = root / name
        if not path.is_file():
            raise SystemExit(f"Required release file missing: {name}")
        files[name] = path.read_bytes()
    for tree in ROOT_TREES:
        base = root / tree
        if not base.is_dir():
            raise SystemExit(f"Required release tree missing: {tree}")
        for path in sorted(base.rglob("*")):
            relative = path.relative_to(root)
            rel_posix = relative.as_posix()
            if rel_posix in EXCLUDED_PRIVATE_DOCS:
                continue
            if not path.is_file() or EXCLUDED_PARTS.intersection(relative.parts):
                continue
            if (path.name in FORBIDDEN_NAMES
                    or FORBIDDEN_NAMES.intersection(relative.parts)
                    or EXCLUDED_RUNTIME_PARTS.intersection(relative.parts)):
                continue
            # The vendored interpreter legitimately ships .zip (the stdlib) and
            # .pyd (extension modules); suffix filtering applies only to project files.
            if tree != VENDORED_ROOT and (path.suffix.lower() in EXCLUDED_SUFFIXES or path.name.endswith(".egg-info")):
                continue
            files[rel_posix] = path.read_bytes()
    missing = [name for name in REQUIRED_FILES if name not in files]
    if missing:
        raise SystemExit(f"Required release file missing: {missing}")
    return files


def audit(files: dict[str, bytes]) -> None:
    for name, body in files.items():
        if not name or "\\" in name or name.startswith("/"):
            raise SystemExit(f"Release path must be relative and POSIX-formatted: {name}")
        parts = PurePosixPath(name).parts
        if any(part in {"", ".", ".."} for part in parts):
            raise SystemExit(f"Unsafe release path: {name}")
        if EXCLUDED_ROOTS.intersection(parts[:1]):
            raise SystemExit(f"Generated directory reached the archive: {name}")
        if EXCLUDED_PARTS.intersection(parts) or EXCLUDED_RUNTIME_PARTS.intersection(parts):
            raise SystemExit(f"Excluded path reached the archive: {name}")
        if FORBIDDEN_NAMES.intersection(parts):
            raise SystemExit(f"Local or agent-local state reached the archive: {name}")
        if not is_allowlisted_path(name):
            raise SystemExit(f"Disallowed or non-allowlisted release path: {name}")
        # The vendored interpreter is a hash-verified upstream artifact. Its
        # binaries are not project text, so the text and privacy scans below
        # would only produce false positives; the pinned SHA-256 is the guarantee.
        if parts[0] == VENDORED_ROOT:
            continue
        suffix = PurePosixPath(name).suffix.lower()
        if suffix in EXCLUDED_SUFFIXES or suffix in DISALLOWED_BINARY_SUFFIXES or PurePosixPath(name).name.endswith(".egg-info"):
            raise SystemExit(f"Disallowed binary or excluded file suffix in {name}")
        for pattern, description in PRIVATE_PATTERNS:
            if pattern.search(body):
                raise SystemExit(f"{description} found in {name}")
        try:
            body.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise SystemExit(f"{name} is not valid UTF-8 text: {exc}") from None
    if "config.example.json" not in files:
        raise SystemExit("Required release file missing: config.example.json")
    settings = json.loads(files["config.example.json"])
    if settings["database_path"] != "data/goblin-eye.db":
        raise SystemExit("config.example.json must keep a relative database_path")
    if any(settings.get(key) for key in settings if key.endswith("_paths")):
        raise SystemExit("config.example.json must not ship configured local paths")
    for key in ("auto_import_questiedb", "auto_import_mapzeroth", "auto_import_foreverguide",
                "auto_import_professiondb", "auto_import_ahledger_scans", "auto_import_alts_forever",
                "auto_discover_auctionator", "auto_sync_ahledger", "auto_sync_official"):
        if settings.get(key) is not True:
            raise SystemExit(f"config.example.json must enable automatic import: {key}")
    for key in ("local_faction", "local_ruleset", "local_region", "local_realm"):
        if settings.get(key) != "unknown":
            raise SystemExit(f"config.example.json must not assert a player's market: {key}")


def write_member(archive: zipfile.ZipFile, name: str, body: bytes) -> None:
    info = zipfile.ZipInfo(name, date_time=FIXED_TIMESTAMP)
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = 0o644 << 16
    archive.writestr(info, body, compresslevel=9)


def verify_vendored_runtime() -> str:
    """The bundled interpreter must match the pin before it can be packaged."""
    check = subprocess.run([sys.executable, str(ROOT / "scripts" / "fetch_python.py"), "--check"],
                           capture_output=True, text=True, timeout=300)
    if check.returncode != 0:
        raise SystemExit(f"The vendored Python runtime failed verification:\n{check.stdout}{check.stderr}")
    pin = json.loads((ROOT / "scripts" / "python_runtime.json").read_text(encoding="utf-8"))
    return f"Python {pin['version']} ({pin['license']}) bundled and hash-verified"


def build_manifest(files: dict[str, bytes], version: str, runtime: str) -> dict:
    return {
        "application": "Goblin Eye",
        "version": version,
        "edition": "Windows standalone edition: dashboard and MCP; neutral market profile",
        "requires": "Windows 10/11. Dashboard and MCP: bundled Python",
        "bundled_runtime": runtime,
        "personal_data_included": False,
        "warcraft_recordings_included": False,
        "files": {name: {"bytes": len(body), "sha256": hashlib.sha256(body).hexdigest()}
                  for name, body in sorted(files.items())},
    }


def write_package(files: dict[str, bytes], version: str, runtime: str, archive_path: Path) -> tuple[dict, str]:
    audit(files)
    manifest = build_manifest(files, version, runtime)
    packaged = dict(files)
    packaged["PACKAGE-MANIFEST.json"] = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")

    archive_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name, body in sorted(packaged.items()):
            write_member(archive, f"Goblin-Eye/{name}", body)

    with zipfile.ZipFile(archive_path) as archive:
        if archive.testzip() is not None:
            raise SystemExit("Archive integrity check failed")
        if len(archive.namelist()) != len(packaged):
            raise SystemExit("Archive member count does not match the manifest")
        for name, details in manifest["files"].items():
            actual = archive.read(f"Goblin-Eye/{name}")
            if len(actual) != details["bytes"] or hashlib.sha256(actual).hexdigest() != details["sha256"]:
                raise SystemExit(f"Archive content does not match the manifest: {name}")
    checksum = hashlib.sha256(archive_path.read_bytes()).hexdigest()
    return manifest, checksum


def main() -> int:
    version = project_version()
    runtime = verify_vendored_runtime()
    files = collect()
    archive_path = DIST / f"Goblin-Eye-{version}-Windows.zip"
    manifest, checksum = write_package(files, version, runtime, archive_path)
    archive_path.with_suffix(".zip.sha256").write_text(f"{checksum}  {archive_path.name}\n", encoding="ascii")
    (DIST / "PACKAGE-MANIFEST.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps({"zip": str(archive_path), "version": version, "bytes": archive_path.stat().st_size,
                      "files": len(manifest["files"]) + 1, "sha256": checksum}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
