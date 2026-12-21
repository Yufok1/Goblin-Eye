"""Install only Goblin Eye's owned observation extension into Alts Forever."""
from pathlib import Path
import hashlib
import os
import re
from tempfile import NamedTemporaryFile
from .discovery import discover_addon_paths
from goblin_eye import diagnostics

# Reviewed schema v2 and scanner contracts. Unknown releases still require review.
# Live 1.0.1 retains DB v2, full-link slot keys, incomplete-gear return value,
# container argument layout, ns.db/ns.char and the event registration contract.
# 1.7.0 retains these contracts; ScanGear also returns a changed flag, which
# the extension preserves. Its dispatcher safely ignores unsupported events.
# 1.8.0 retains DB v2 and adds a fourth ScanContainers argument for retained
# variant links. The owned wrapper must forward it to preserve addon behavior.
# Reviewed releases retain DB v2, the four-argument container scanner, the
# gear changed flag and the score/event-dispatch contracts.
LINKED_CONTAINER_VERSIONS = frozenset(('1.8.0', '1.9.1', '1.13.0', '1.13.1', '1.14.3', '1.15.0', '1.16.0', '1.16.1'))
REVIEWED_ALTS_VERSIONS = frozenset(('0.10.0', '0.13.0', '0.16.0', '1.0.1', '1.7.0')) | LINKED_CONTAINER_VERSIONS
REVIEWED_LINKED_PACKAGES = frozenset((
    '8c917744b8778668cf337c4584fa0dcb058d9bee49b511fbf8b650c5deef0358',  # 1.16.0
    '1bc349ea03d832307ee61c909fd02fb0c85e6d7028a5bdd0dbac66c310bb9469',  # 1.16.1
    'd8a53c7bdb295a954ec55817fc449a9039d385cfa82d6bb37b7cd311cf4c0323',  # 1.17.0
    '86d011d7c69757efc012d327932f7b4b2eb6045e5ce9f8a47836a04a2386999b',  # 1.19.1
    # 1.20.0 (reviewed 2026-12-19): guild bank, world buffs, cooldown picker, larger text.
    # DB v2, ScanGear(c) -> incomplete, changed; ScanContainers(bags, out, layout, links);
    # ItemScore(link, role) -> score; ns.On chaining and ns.disabled are unchanged, and
    # every caller goes through ns, so the export's wrappers still apply.
    'bb1b8fb10eeb6cc62ba7c2176ec29ce95da44ed42a81540cd34f753ded5feab5',  # 1.20.0
    # 1.20.1 retains DB v2, chained ns.On handlers, both ScanGear results,
    # four-argument ScanContainers and the single-result ItemScore wrapper.
    '7af53518e64d81e6d539c100c8ecfe2b67a1ef35b7a089ae9f685e9c0ce16f54',
))


def _package_digest(addon, tocs):
    """Identify the reviewed Lua/XML package and manifest load order across version-only releases."""
    digest = hashlib.sha256()
    paths = [p for p in addon.rglob('*') if p.is_file() and p.suffix.lower() in ('.lua', '.xml')
             and p != addon/'GoblinEyeExport.lua']
    for path in sorted([*paths, *tocs], key=lambda p: p.relative_to(addon).as_posix()):
        if path in tocs:
            lines = (line for line in tocs[path].splitlines()
                     if not line.startswith('## Version:') and line.strip() != 'GoblinEyeExport.lua')
            body = '\n'.join(lines).rstrip().encode()
        else:
            body = path.read_bytes()
        digest.update(path.relative_to(addon).as_posix().encode() + b'\0' + hashlib.sha256(body).digest())
    return digest.hexdigest()


def validate_item_export_contract(addon: Path):
    """Check compatibility without installing or changing addon files."""
    addon = Path(addon).resolve()
    # Forever selects its edition-specific manifest when one is present.
    # Validate every supported manifest before changing any file.
    tocs = {addon/name:(addon/name).read_text(encoding='utf-8-sig')
            for name in ('AltsForever_Camelot.toc','AltsForever.toc') if (addon/name).is_file()}
    if not tocs:
        raise ValueError('No supported Alts Forever manifest; export extension not installed')
    versions = set()
    for toc,text in tocs.items():
        if not re.search(r'^## Interface:\s*16001\s*$',text,re.M):
            raise ValueError(f'Unreviewed Alts Forever interface in {toc.name}; export extension not installed')
        version = re.search(r'^## Version:\s*(\S+)\s*$',text,re.M)
        if not version or not re.fullmatch(r'\d+\.\d+\.\d+', version[1]):
            found = version[1] if version else 'missing'
            raise ValueError(f'Unreviewed Alts Forever version {found} in {toc.name}; export extension not installed')
        versions.add(version[1])
        loaded = {line.strip() for line in text.splitlines()}
        entries = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith('#')]
        if 'GoblinEyeExport.lua' in loaded and (entries[-1] != 'GoblinEyeExport.lua' or entries.count('GoblinEyeExport.lua') != 1):
            raise ValueError(f'Unexpected export load order in {toc.name}; review Alts Forever manifest')
        if not {'Core.lua', 'Gear.lua', 'Scanner.lua', 'Upgrades.lua'} <= loaded:
            raise ValueError(f'Alts Forever scanner files missing from {toc.name}; export extension not installed')
    if len(versions) != 1:
        raise ValueError(f'Alts Forever manifest versions disagree ({", ".join(sorted(versions))}); export extension not installed')
    version = versions.pop()
    if version not in REVIEWED_ALTS_VERSIONS and _package_digest(addon, tocs) not in REVIEWED_LINKED_PACKAGES:
        raise ValueError(f'Unreviewed Alts Forever version {version} with changed addon code or manifest; export extension not installed')
    containers = (r'^function ns\.ScanContainers\(\s*bags\s*,\s*out\s*,\s*layout\s*,\s*links\s*\)'
                  if version in LINKED_CONTAINER_VERSIONS or version not in REVIEWED_ALTS_VERSIONS
                  else r'^function ns\.ScanContainers\(\s*bags\s*,\s*out\s*,\s*layout\s*\)')
    contracts = (
        ('Gear.lua', r'^function ns\.ScanGear\(\s*c\s*\)'),
        ('Scanner.lua', containers),
        ('Upgrades.lua', r'^function ns\.ItemScore\(\s*link\s*,\s*role\s*\)'),
        ('Core.lua', r'^function ns\.On\(\s*event\s*,\s*fn\s*\)'),
    )
    for name, pattern in contracts:
        source = (addon/name).read_text(encoding='utf-8-sig')
        if not re.search(pattern, source, re.M):
            raise ValueError('Alts Forever scanner contract changed; review before installing export')
        if name == 'Core.lua' and not re.search(r'^local DB_VERSION\s*=\s*2\s*$', source, re.M):
            raise ValueError('Alts Forever saved schema changed; export extension not installed')
    return tocs


def _replace(path, original, body):
    """Never truncate a live addon file or overwrite a concurrent updater's changes."""
    with NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
    try:
        tmp.write_bytes(body)
        if (path.read_bytes() if path.exists() else None) != original:
            raise ValueError(f'{path.name} changed during export setup; retry after addon update')
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def install_item_export(addon: Path, helper: Path, backup_root: Path):
    addon, helper = Path(addon).resolve(), Path(helper).resolve()
    tocs = validate_item_export_contract(addon)
    version = re.search(r'^## Version:\s*(\d+\.\d+\.\d+)\s*$', next(iter(tocs.values())), re.M)
    diagnostics.event('package_verified', installation=diagnostics.token(addon),
                      version=version[1][:48] if version else None, manifests=len(tocs))
    body=helper.read_bytes()
    target=addon/'GoblinEyeExport.lua'
    existing = target.read_bytes() if target.is_file() else None
    if existing is not None and existing!=body:
        if not existing.startswith(b'-- Goblin Eye\'s optional observation export'):
            raise ValueError('Foreign GoblinEyeExport.lua exists; refusing to overwrite it')
    if existing==body and all('GoblinEyeExport.lua' in (line.strip() for line in text.splitlines()) for text in tocs.values()):
        return False
    diagnostics.event('export_repair_attempt', installation=diagnostics.token(addon),
                      helper_changed=existing!=body)
    backup=Path(backup_root)/hashlib.sha256(str(addon).encode()).hexdigest()[:12]
    backup.mkdir(parents=True,exist_ok=True)
    originals = {toc:toc.read_bytes() for toc in tocs}
    for toc, raw in originals.items():
        if raw.decode('utf-8-sig').replace('\r\n','\n').replace('\r','\n') != tocs[toc]:
            raise ValueError(f'{toc.name} changed during export setup')
    for original, raw in [*originals.items(), (target,existing)]:
        if raw is not None:
            destination=backup/(original.name+'.'+hashlib.sha256(raw).hexdigest()[:16]+'.bak')
            if not destination.exists(): destination.write_bytes(raw)
    # Copy extension first: an interrupted install cannot leave a TOC referencing a missing file.
    if existing != body:
        _replace(target, existing, body)
        diagnostics.event('export_file_installed', digest=hashlib.sha256(body).hexdigest())
    for toc,text in tocs.items():
        if 'GoblinEyeExport.lua' not in (line.strip() for line in text.splitlines()):
            raw = originals[toc]
            newline = b'\r\n' if b'\r\n' in raw else b'\n'
            _replace(toc, raw, raw + (b'' if raw.endswith(b'\n') else newline) + b'GoblinEyeExport.lua' + newline)
            diagnostics.event('manifest_repaired', manifest=toc.name)
    return True

def ensure_item_exports(project_root: Path, saved_paths=()):
    candidates=[]
    for saved in saved_paths:
        path=Path(saved).resolve()
        # Only the known SavedVariables hierarchy supplies an installation root.
        if path.name=='AltsForever.lua' and path.parent.name=='SavedVariables' and len(path.parents)>4:
            client=path.parents[4]
            candidates.append(str(client/'Interface/AddOns/AltsForever'))
    results=[]
    addons=set(discover_addon_paths('AltsForever','AltsForever_Camelot.toc',candidates))
    addons.update(discover_addon_paths('AltsForever','AltsForever.toc',candidates))
    errors = []
    for addon in sorted(addons,key=str):
        try:
            changed=install_item_export(addon,Path(project_root)/'integrations/alts-forever/GoblinEyeExport.lua',
                                        Path(project_root)/'data/addon-backups')
            results.append({'addon':str(addon),'changed':changed})
        except (ValueError, OSError) as error:
            diagnostics.event('export_setup_failed', installation=diagnostics.token(addon), reason=diagnostics.reason(error))
            errors.append(str(error))
    if errors:
        raise ValueError(' / '.join(errors))
    return results
