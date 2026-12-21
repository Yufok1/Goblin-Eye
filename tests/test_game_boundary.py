"""Keep the research backend separate from OS/game-control integrations."""
import ast
from pathlib import Path
import re
import unittest

ROOT=Path(__file__).resolve().parents[1]

class GameBoundaryTests(unittest.TestCase):
    # Restart coordination may use named kernel synchronization objects in its
    # own session. It must not load other libraries or call anything else.
    SYNC_ONLY={'dashboard_instance.py':{'CreateMutexW','CreateEventW','CloseHandle','ReleaseMutex',
                                        'SetEvent','ResetEvent','WaitForSingleObject'}}

    def test_research_backend_has_no_process_capture_or_input_dependencies(self):
        forbidden={'ctypes','win32api','win32gui','win32process','pyautogui','pynput','psutil','subprocess','mss','PIL','keyboard','mouse'}
        errors=[]
        for path in (ROOT/'src/goblin_eye').rglob('*.py'):
            body=path.read_text(encoding='utf-8-sig')
            allowed=self.SYNC_ONLY.get(path.name) if path.parent==ROOT/'src/goblin_eye' else None
            for node in ast.walk(ast.parse(body)):
                modules=[alias.name for alias in node.names] if isinstance(node,ast.Import) else [node.module or ''] if isinstance(node,ast.ImportFrom) else []
                for module in modules:
                    if module.split('.')[0]=='ctypes' and allowed: continue
                    if module.split('.')[0] in forbidden: errors.append(f'{path.name}:{node.lineno}: {module}')
            if allowed:
                libraries=set(re.findall(r'WinDLL\(\s*[\'"]([^\'"]+)',body))
                calls=set(re.findall(r"\bapi\(\s*'([A-Za-z0-9_]+)'",body))
                if libraries!={'kernel32'} or not calls or calls-allowed:
                    errors.append(f'{path.name}: kernel access beyond named synchronization objects: {sorted(calls-allowed)} {sorted(libraries)}')
                if re.search(r'\bkernel\.[A-Za-z_]|getattr\(\s*kernel\s*,\s*[\'"]|windll|oledll|CDLL|PyDLL',body):
                    errors.append(f'{path.name}: kernel functions must be bound through api()')
            if re.search(r'\b(ReadProcessMemory|WriteProcessMemory|SendInput|SetForegroundWindow|SetCursorPos|CreateRemoteThread|VirtualAllocEx)\b',body):
                errors.append(f'{path.name}: game/OS access symbol')
        self.assertEqual(errors,[], '\n'.join(errors))

    def test_observation_extension_has_no_gameplay_actions(self):
        body=(ROOT/'integrations/alts-forever/GoblinEyeExport.lua').read_text(encoding='utf-8')
        forbidden=r'\b(RunMacroText|RunScript|CastSpellByName|CastSpellByID|UseAction|UseContainerItem|PickupContainerItem|TargetUnit|InteractUnit|StartAttack|MoveForwardStart|JumpOrAscendStart|PlaceAuctionBid|PostAuction|SendChatMessage)\s*\('
        self.assertIsNone(re.search(forbidden,body))
        self.assertIn('C_TooltipInfo.GetHyperlink',body)
        self.assertIn('ns.char.goblinEyeCharacter',body)

if __name__=='__main__': unittest.main()
