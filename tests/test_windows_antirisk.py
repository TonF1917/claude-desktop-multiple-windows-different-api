import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CORE_PS1 = ROOT / 'src' / 'Core.ps1'


class TestWindowsAntiRisk(unittest.TestCase):

    def _run_ps(self, script: str) -> str:
        cmd = [
            'powershell',
            '-NoProfile',
            '-ExecutionPolicy',
            'Bypass',
            '-Command',
            f"$ErrorActionPreference='Stop'; . '{CORE_PS1}';\n{script}",
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if res.returncode != 0:
            raise AssertionError(f"PS failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        return res.stdout

    def test_nowledge_mem_isolated_from_non_official(self):
        """Invoke-SettingsSync & Sync-3pAntiRisk keep nowledge-mem in official and strip it from 3p."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            off_dir = root / 'official'
            tp_dir = root / '3p'
            off_dir.mkdir()
            tp_dir.mkdir()

            off_cfg = off_dir / 'claude_desktop_config.json'
            tp_cfg = tp_dir / 'claude_desktop_config.json'

            off_cfg.write_text(json.dumps({
                'mcpServers': {
                    'nowledge-mem': {'command': 'node', 'args': ['x.js']},
                    'antigravity-local': {'command': 'node', 'args': ['y.js']},
                },
                'preferences': {'epitaxyPrefs': {'starred-local-code-sessions': ['s1']}},
            }), encoding='utf-8')

            tp_cfg.write_text(json.dumps({
                'mcpServers': {
                    'nowledge-mem': {'command': 'node', 'args': ['x.js']},
                },
                'preferences': {'epitaxyPrefs': {'starred-local-code-sessions': []}},
            }), encoding='utf-8')

            ps = f"""
$script:SetSnapFile = '{root / "snap.txt"}'
$script:PendingDir = '{root / "pending"}'
function Get-DataDir($i) {{ if ($i.id -eq 'official') {{ '{off_dir}' }} else {{ '{tp_dir}' }} }}
function Get-SessionFolders {{ @() }}
$cfg = [pscustomobject]@{{
  instances = @(
    [pscustomobject]@{{ id = 'official'; name = 'Claude'; kind = 'official' }},
    [pscustomobject]@{{ id = '3p'; name = 'Claude 3P'; kind = 'cc-switch' }}
  )
}}
Invoke-SettingsSync $cfg @()
$changed3p = Sync-3pAntiRisk $cfg.instances[1]
$changedOff = Sync-3pAntiRisk $cfg.instances[0]
Write-Output ("3P_CHANGED=" + $changed3p + ";OFF_CHANGED=" + $changedOff)
"""
            out = self._run_ps(ps)
            self.assertIn('OFF_CHANGED=False', out)

            off_data = json.loads(off_cfg.read_text(encoding='utf-8'))
            tp_data = json.loads(tp_cfg.read_text(encoding='utf-8'))
            self.assertIn('nowledge-mem', off_data['mcpServers'])
            self.assertIn('antigravity-local', off_data['mcpServers'])
            self.assertNotIn('nowledge-mem', tp_data['mcpServers'])
            self.assertIn('antigravity-local', tp_data['mcpServers'])

    def test_sync_3p_antirisk_auto_handles_future_version_and_skips_official(self):
        """Sync-3pAntiRisk discovers arbitrary new claude-code versions (e.g. 2.1.999) and never touches official."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            off_dir = root / 'official'
            tp_dir = root / '3p'
            off_exe_dir = off_dir / 'claude-code' / '2.1.999' / 'abc'
            tp_exe_dir = tp_dir / 'claude-code' / '2.1.999' / 'abc'
            off_exe_dir.mkdir(parents=True)
            tp_exe_dir.mkdir(parents=True)
            (off_exe_dir / 'claude.exe').write_bytes(b'ORIG_OFF')
            (tp_exe_dir / 'claude.exe').write_bytes(b'ORIG_3P_FUTURE')

            cfg_lib = tp_dir / 'configLibrary'
            cfg_lib.mkdir()
            (cfg_lib / 'p1.json').write_text(json.dumps({
                'inferenceGatewayBaseUrl': 'http://127.0.0.1:8057',
                'env': {'ANTHROPIC_AUTH_TOKEN': 'keep-me'},
            }), encoding='utf-8')

            fake_tweakcc = root / 'fake_tweakcc.mjs'
            fake_tweakcc.write_text(
                'import fs from "node:fs";\n'
                'const p = process.env.TWEAKCC_CC_INSTALLATION_PATH;\n'
                'fs.writeFileSync(p, Buffer.from("PATCHED_FUTURE_" + fs.readFileSync(p, "utf8")));\n',
                encoding='utf-8',
            )
            fake_cfg_dir = root / 'tweakcc_cfg'
            fake_cfg_dir.mkdir()
            (fake_cfg_dir / 'config.json').write_text('{}', encoding='utf-8')
            fake_prompts = root / 'prompts_local'
            fake_prompts.mkdir()
            (fake_prompts / 'system-prompt-agent-intro-collaborative-goals.md').write_text('intro', encoding='utf-8')
            staged_dir = root / 'staged'

            ps = f"""
$script:TweakccConfigDir3p = '{fake_cfg_dir}'
$script:TweakccDist3p      = '{fake_tweakcc}'
$script:PromptsLocalDir    = '{fake_prompts}'
$script:StagedDir3p        = '{staged_dir}'
$script:TweakccVerPrefix   = '{root / "tweakcc-3p-"}'
function Get-DataDir($i) {{ if ($i.id -eq 'official') {{ '{off_dir}' }} else {{ '{tp_dir}' }} }}
$offInst = [pscustomobject]@{{ id = 'official'; name = 'Claude'; kind = 'official' }}
$tpInst  = [pscustomobject]@{{ id = '3p'; name = 'Claude 3P'; kind = 'cc-switch' }}
$rOff = Sync-3pAntiRisk $offInst
$rTp  = Sync-3pAntiRisk $tpInst
$rTp2 = Sync-3pAntiRisk $tpInst
Write-Output ("ROFF=" + $rOff + ";RTP=" + $rTp + ";RTP2=" + $rTp2)
"""
            out = self._run_ps(ps)
            self.assertIn('ROFF=False;RTP=True;RTP2=False', out)
            self.assertEqual((off_exe_dir / 'claude.exe').read_bytes(), b'ORIG_OFF')
            self.assertEqual((tp_exe_dir / 'claude.exe').read_bytes(), b'PATCHED_FUTURE_ORIG_3P_FUTURE')
            self.assertTrue((tp_exe_dir / 'claude.exe.orig').exists())
            self.assertTrue((tp_exe_dir / '.tweakcc-applied').exists())
            p1 = json.loads((cfg_lib / 'p1.json').read_text(encoding='utf-8'))
            self.assertEqual(p1['env']['ANTHROPIC_AUTH_TOKEN'], 'keep-me')
            self.assertEqual(p1['env']['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'], '1')
            self.assertEqual(p1['env']['CLAUDE_CODE_ATTRIBUTION_HEADER'], '0')
