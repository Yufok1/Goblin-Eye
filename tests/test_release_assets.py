"""Regression tests for standalone release packaging, allowlisting and verification."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import struct
import unittest
import zipfile
import zlib
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]


def _load_script(module_name: str, relative_path: str):
    spec = importlib.util.spec_from_file_location(module_name, ROOT / relative_path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


release = _load_script("release_assets", "scripts/build_release.py")
verify = _load_script("verify_release", "scripts/verify_release.py")


class ReleaseAssetTests(unittest.TestCase):
    def base_files(self) -> dict[str, bytes]:
        return {"config.example.json": (ROOT / "config.example.json").read_bytes()}

    def png(self) -> bytes:
        def chunk(name: bytes, data: bytes) -> bytes:
            return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

        return (
            b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"\x00\xff\x00\x00\xff"))
            + chunk(b"IEND", b"")
        )

    def tga(self) -> bytes:
        header = bytearray(18)
        header[2] = 2
        header[12:16] = struct.pack("<HH", 1, 1)
        header[16] = 32
        return bytes(header) + b"\xff\x00\x00\xff"

    def create_temp_package_tree(self, root: Path) -> None:
        for name in release.ROOT_FILES:
            target = root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(f"# fixture {name}\n", encoding="utf-8")

        (root / "config.example.json").write_bytes((ROOT / "config.example.json").read_bytes())

        fixture_files: dict[str, bytes] = {
            "src/goblin_eye/__init__.py": b'__version__ = "0.2.0"\n',
            "src/goblin_eye/__main__.py": b"def main() -> None:\n    pass\n",
            "src/goblin_eye/ingestion/static_watcher.py": b"# static watcher\n",
            "src/goblin_eye/ingestion/discovery.py": b"# discovery\n",
            "src/goblin_eye/ingestion/foreverguide_dungeons.py": b"# dungeon ingestion\n",
            "migrations/001_initial.sql": b"CREATE TABLE IF NOT EXISTS schema_migrations (id INTEGER PRIMARY KEY);\n",
            "docs/GUIDE.md": b"# Standalone research guide\n",
            "integrations/alts-forever/GoblinEyeExport.lua": b"-- Alts Forever export fixture\n",
            "web/src/main.ts": b"export const ready = true;\n",
            "web/public/index.html": b"<!doctype html><html><body></body></html>\n",
            "web/dist/assets/main.js": b'"use strict"; const label = "World entities:";\n',
            "python/python.exe": b"MZ-stub-for-packaging-test",
            "python/.goblin-eye-python.json": json.dumps(
                {"version": "3.13.16", "sha256": "a" * 64}
            ).encode("utf-8"),
        }
        for rel, body in fixture_files.items():
            target = root / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(body)

    def build_temp_archive(self, tmp_dir: Path, *, include_stray_files: bool = True) -> tuple[Path, dict[str, bytes], dict]:
        checkout = tmp_dir / "checkout"
        self.create_temp_package_tree(checkout)
        if include_stray_files:
            stray_files: dict[str, bytes] = {
                "wow-ai/README.md": b"# retired fork\n",
                "wow-ai/bridge/speech.js": b"// retired speech\n",
                "wow-ai/addon/WoWAI/WoWAI.lua": b"-- retired addon\n",
                "integrations/theme-studio/GoblinEyeThemes/Theme.lua": b"-- retired theme\n",
                "integrations/theme-studio/GoblinEyeThemes/Art/vellum.tga": self.tga(),
                "integrations/other-addon/Other.lua": b"-- unapproved integration\n",
                "Setup-WoWAI.cmd": b"@echo off\n",
                "Setup-WoWAI.js": b"// retired installer\n",
                "Start-Goblin-Eye-Chat.cmd": b"@echo off\n",
                "Goblin-Eye-Chat/kilo.json": b"{}\n",
                "Goblin-Eye-Chat/.mcp.json": b"{}\n",
                "Goblin-Eye-Chat/.codex/config.toml": b"[mcp_servers]\n",
                "Goblin-Eye-Chat/.agents/mcp_config.json": b"{}\n",
                "Goblin-Eye-Chat/extra.txt": b"should not ship\n",
                "config.json": b'{"local_realm": "Private"}\n',
                "kilo.json": b"{}\n",
                "state.json": b"{}\n",
                "transcripts.json": b"[]\n",
                "speech-settings.json": b"{}\n",
                "neural-voice.json": b"{}\n",
                "bridge.lock": b"123\n",
                "docs/HELLFIRE_FARM_HANDOFF.md": b"# private handoff\n",
                "docs/LOOT_BASELINE_ACCEPTANCE.md": b"# private acceptance\n",
                "data/goblin-eye.db": b"SQLite format 3\x00",
                "src/goblin_eye/__pycache__/cached.pyc": b"\x00\x00",
                "src/goblin_eye/debug.log": b"log line\n",
            }
            for rel, body in stray_files.items():
                target = checkout / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(body)

        collected = release.collect(checkout)
        archive_path = tmp_dir / "dist" / "Goblin-Eye-0.2.0-Windows.zip"
        manifest, _ = release.write_package(
            collected,
            "0.2.0",
            "Python 3.13.16 (PSF-2.0) bundled and hash-verified",
            archive_path,
        )
        return archive_path, collected, manifest

    def rewrite_zip(self, src_zip: Path, dst_zip: Path, mutator) -> None:
        with zipfile.ZipFile(src_zip) as source:
            entries = {
                info.filename: source.read(info.filename)
                for info in source.infolist()
                if not info.is_dir()
            }
        mutator(entries)
        with zipfile.ZipFile(dst_zip, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as target:
            for name, body in sorted(entries.items()):
                release.write_member(target, name, body)

    def test_release_allowlist_retires_chat_theme_speech_and_keeps_alts_only(self):
        self.assertIn("integrations/alts-forever", release.ROOT_TREES)
        self.assertNotIn("integrations", release.ROOT_TREES)
        self.assertIn("Goblin-Eye-Chat/AGENTS.md", release.ROOT_FILES)
        self.assertIn("Goblin-Eye-Chat/AGENTS.md", release.REQUIRED_FILES)
        self.assertIn("integrations/alts-forever/GoblinEyeExport.lua", release.REQUIRED_FILES)
        self.assertFalse(hasattr(release, "THEME_MEDIA"))
        self.assertFalse(hasattr(release, "OWNED_MEDIA"))

        all_configured = (*release.ROOT_FILES, *release.ROOT_TREES, *release.REQUIRED_FILES)
        for retired_fragment in ("wow-ai", "theme-studio", "Setup-WoWAI", "Start-Goblin-Eye-Chat", "speech"):
            self.assertFalse(
                any(retired_fragment in entry for entry in all_configured),
                f"Retired reference {retired_fragment!r} found in release allowlist",
            )

    def test_positive_portable_packaging_from_temp_directory(self):
        with TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            archive_path, collected, manifest = self.build_temp_archive(tmp_dir, include_stray_files=True)

            self.assertIn("integrations/alts-forever/GoblinEyeExport.lua", collected)
            self.assertIn("Goblin-Eye-Chat/AGENTS.md", collected)

            for key in collected:
                self.assertFalse(key.startswith("/"), key)
                self.assertNotIn("\\", key)
                self.assertNotIn("..", key.split("/"))
                self.assertNotIn(":", key)
                self.assertNotIn(tmp_dir.name, key)

            with zipfile.ZipFile(archive_path) as archive:
                names = archive.namelist()

            self.assertIn("Goblin-Eye/integrations/alts-forever/GoblinEyeExport.lua", names)
            self.assertIn("Goblin-Eye/Goblin-Eye-Chat/AGENTS.md", names)
            self.assertIn("Goblin-Eye/PACKAGE-MANIFEST.json", names)
            self.assertTrue(all(name.startswith("Goblin-Eye/") for name in names))

            forbidden_fragments = (
                "wow-ai/", "theme-studio/", "other-addon/", "Setup-WoWAI",
                "Start-Goblin-Eye-Chat", "kilo.json", "state.json",
                "transcripts.json", "speech-settings.json", "neural-voice.json",
                "bridge.lock", "config.json", ".mcp.json", ".codex/",
                "HELLFIRE_FARM_HANDOFF", "LOOT_BASELINE_ACCEPTANCE",
                "goblin-eye.db", "__pycache__", "debug.log", "Goblin-Eye-Chat/extra.txt",
            )
            for name in names:
                for fragment in forbidden_fragments:
                    self.assertNotIn(fragment, name)

            self.assertNotIn("wow_ai_included", manifest)
            self.assertNotIn("desktop_speech_included", manifest)
            self.assertNotIn("third_party_addons_included", manifest)
            self.assertFalse(manifest["personal_data_included"])

            verified_manifest, count = verify.verify_archive_contents(archive_path)
            self.assertEqual(count, len(collected))
            self.assertEqual(verified_manifest, manifest)

    def test_disallowed_binaries_are_rejected(self):
        disallowed_binaries = (
            ("web/public/logo.png", self.png()),
            ("integrations/alts-forever/icon.png", self.png()),
            ("integrations/alts-forever/texture.tga", self.tga()),
            ("src/goblin_eye/payload.py", b"\x89PNG\r\n\x1a\n\xff\xfe\x00"),
            ("src/goblin_eye/helper.exe", b"MZ-ascii-stub"),
            ("src/goblin_eye/helper.dll", b"PE-ascii-stub"),
            ("web/public/favicon.ico", b"ico-ascii-stub"),
        )
        for name, body in disallowed_binaries:
            files = self.base_files()
            files[name] = body
            with self.subTest(name=name), self.assertRaises(SystemExit):
                release.audit(files)

    def test_disallowed_text_files_are_rejected(self):
        disallowed_text = (
            "notes.txt",
            "extra-root.md",
            "docs/HELLFIRE_FARM_HANDOFF.md",
            "docs/LOOT_BASELINE_ACCEPTANCE.md",
            "integrations/other-addon/Other.lua",
            "Goblin-Eye-Chat/notes.md",
            "tests/test_extra.py",
            "scripts/helper.py",
            "data/dump.txt",
            "dist/notes.txt",
            "src/goblin_eye/debug.log",
            "src/goblin_eye/cache.pyc",
            "src/goblin_eye/local.db",
        )
        for name in disallowed_text:
            files = self.base_files()
            files[name] = b"harmless utf-8 text\n"
            with self.subTest(name=name), self.assertRaises(SystemExit):
                release.audit(files)

    def test_fork_theme_chat_installer_and_speech_files_are_rejected(self):
        retired_paths = (
            ("wow-ai/README.md", b"# fork\n"),
            ("wow-ai/setup.js", b"// installer\n"),
            ("wow-ai/bridge/speech.js", b"// speech\n"),
            ("wow-ai/addon/WoWAI/WoWAI.lua", b"-- addon\n"),
            ("wow-ai/addon/WoWAI/Media/GoblinEye.png", self.png()),
            ("integrations/theme-studio/GoblinEyeThemes/Theme.lua", b"-- theme\n"),
            ("integrations/theme-studio/GoblinEyeThemes/Art/vellum.tga", self.tga()),
            ("Setup-WoWAI.cmd", b"@echo off\n"),
            ("Setup-WoWAI.js", b"// installer\n"),
            ("Start-Goblin-Eye-Chat.cmd", b"@echo off\n"),
            ("speech/tts.py", b"# speech\n"),
        )
        for name, body in retired_paths:
            files = self.base_files()
            files[name] = body
            with self.subTest(name=name), self.assertRaises(SystemExit):
                release.audit(files)

    def test_user_and_agent_configs_are_rejected(self):
        config_paths = (
            "config.json",
            "kilo.json",
            "Goblin-Eye-Chat/kilo.json",
            "state.json",
            "transcripts.json",
            "speech-settings.json",
            "neural-voice.json",
            "bridge.lock",
            ".mcp.json",
            ".mcp.jsonc",
            "mcp_config.json",
            "Goblin-Eye-Chat/.agents/mcp_config.json",
            ".codex/config.toml",
            "Goblin-Eye-Chat/.codex/config.toml",
            ".claude/settings.json",
        )
        for name in config_paths:
            files = self.base_files()
            files[name] = b"{}\n"
            with self.subTest(name=name), self.assertRaises(SystemExit):
                release.audit(files)

    def test_personal_data_and_non_neutral_config_are_rejected(self):
        private_samples = (
            b"C:\\Users\\alice\\Documents\\SavedVariables\\AltsForever.lua\n",
            b"/Users/alice/wow/SavedVariables\n",
            b"/home/alice/wow/SavedVariables\n",
            b"\\\\\\\\fileserver\\\\share\\\\AltsForever.lua\n",
            b"file:///C:/Users/alice/goblin-eye.db\n",
        )
        for sample in private_samples:
            files = self.base_files()
            files["docs/GUIDE.md"] = sample
            with self.subTest(sample=sample), self.assertRaises(SystemExit):
                release.audit(files)

        base_cfg = json.loads((ROOT / "config.example.json").read_text(encoding="utf-8"))
        bad_configs = (
            {"database_path": "/tmp/goblin-eye.db"},
            {"auctionator_paths": ["D:/Games/WTF/Auctionator.lua"]},
            {"local_realm": "Forever"},
            {"local_faction": "Horde"},
            {"auto_import_alts_forever": False},
        )
        for override in bad_configs:
            cfg = dict(base_cfg, **override)
            files = {"config.example.json": json.dumps(cfg).encode("utf-8")}
            with self.subTest(override=override), self.assertRaises(SystemExit):
                release.audit(files)

    def test_verify_release_validates_zip_independently_of_manifest(self):
        with TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            valid_zip, _, _ = self.build_temp_archive(tmp_dir, include_stray_files=False)

            def add_unlisted(entries: dict[str, bytes]) -> None:
                entries["Goblin-Eye/docs/unlisted.md"] = b"# unlisted\n"

            def tamper_hash(entries: dict[str, bytes]) -> None:
                manifest = json.loads(entries["Goblin-Eye/PACKAGE-MANIFEST.json"])
                manifest["files"]["docs/GUIDE.md"]["sha256"] = "0" * 64
                entries["Goblin-Eye/PACKAGE-MANIFEST.json"] = json.dumps(manifest).encode("utf-8")

            def tamper_bytes(entries: dict[str, bytes]) -> None:
                manifest = json.loads(entries["Goblin-Eye/PACKAGE-MANIFEST.json"])
                manifest["files"]["docs/GUIDE.md"]["bytes"] += 1
                entries["Goblin-Eye/PACKAGE-MANIFEST.json"] = json.dumps(manifest).encode("utf-8")

            def remove_manifested_file(entries: dict[str, bytes]) -> None:
                del entries["Goblin-Eye/docs/GUIDE.md"]

            def remove_manifest(entries: dict[str, bytes]) -> None:
                del entries["Goblin-Eye/PACKAGE-MANIFEST.json"]

            def add_manifested_fork_file(entries: dict[str, bytes]) -> None:
                body = b"# retired fork\n"
                entries["Goblin-Eye/wow-ai/README.md"] = body
                manifest = json.loads(entries["Goblin-Eye/PACKAGE-MANIFEST.json"])
                manifest["files"]["wow-ai/README.md"] = {
                    "bytes": len(body),
                    "sha256": hashlib.sha256(body).hexdigest(),
                }
                entries["Goblin-Eye/PACKAGE-MANIFEST.json"] = json.dumps(manifest).encode("utf-8")

            def add_manifested_private_data(entries: dict[str, bytes]) -> None:
                body = b"C:\\Users\\alice\\secret.txt\n"
                entries["Goblin-Eye/docs/GUIDE.md"] = body
                manifest = json.loads(entries["Goblin-Eye/PACKAGE-MANIFEST.json"])
                manifest["files"]["docs/GUIDE.md"] = {
                    "bytes": len(body),
                    "sha256": hashlib.sha256(body).hexdigest(),
                }
                entries["Goblin-Eye/PACKAGE-MANIFEST.json"] = json.dumps(manifest).encode("utf-8")

            def tamper_manifest_flags(entries: dict[str, bytes]) -> None:
                manifest = json.loads(entries["Goblin-Eye/PACKAGE-MANIFEST.json"])
                manifest["wow_ai_included"] = True
                entries["Goblin-Eye/PACKAGE-MANIFEST.json"] = json.dumps(manifest).encode("utf-8")

            cases = (
                ("unlisted_archive_file", add_unlisted),
                ("tamper_manifest_hash", tamper_hash),
                ("tamper_manifest_bytes", tamper_bytes),
                ("missing_manifested_file", remove_manifested_file),
                ("missing_manifest", remove_manifest),
                ("manifested_fork_file", add_manifested_fork_file),
                ("manifested_private_data", add_manifested_private_data),
                ("tamper_manifest_flags", tamper_manifest_flags),
            )
            for label, mutator in cases:
                tampered_zip = tmp_dir / f"{label}.zip"
                self.rewrite_zip(valid_zip, tampered_zip, mutator)
                with self.subTest(case=label), self.assertRaises(SystemExit):
                    verify.verify_archive_contents(tampered_zip)


if __name__ == "__main__":
    unittest.main()
