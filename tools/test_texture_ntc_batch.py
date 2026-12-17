"""Focused cache admission checks that need neither the game nor a GPU."""
import hashlib
import os
import subprocess
import sys
import time
import struct
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

import texture_ntc_batch as batch


class PercentageSavingsTests(unittest.TestCase):
    def test_threshold_uses_native_size_and_requires_positive_saving(self):
        self.assertFalse(batch.saves_enough(1000, 951, 5))
        self.assertTrue(batch.saves_enough(1000, 950, 5))
        self.assertTrue(batch.saves_enough(100000, 95000, 5))
        self.assertFalse(batch.saves_enough(1000, 1000, 0))
        self.assertTrue(batch.saves_enough(1000, 999, 0))

    def test_old_fixed_threshold_marker_is_reconsidered(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            raw = struct.pack('<II', 64, 64) + bytes(2048)
            job = root / ('12345678_2_64x64_mip00_' + 'a' * 64 + '.job')
            job.write_bytes(raw)
            args = types.SimpleNamespace(output=root, helper=root / 'helper.py', cli=root / 'cli.exe',
                game_build='b' * 64, steps=100, bpp=2, min_savings_percent=5)
            digest = hashlib.sha256()
            digest.update(struct.pack('<I', 0))
            digest.update(raw)
            digest.update(f'{args.game_build}:{args.steps}:{args.bpp}'.encode())
            name = f'12345678_2_64x64_{digest.hexdigest()}'
            (root / (name + '.min8kib.skip')).write_text('old fixed threshold')

            def encode(command, **_):
                output = Path(command[3])
                output.write_bytes(bytes(1750))
                Path(str(output) + '.json').write_text('{}')
                Path(str(output) + '.vni').write_bytes(b'index')

            with patch.object(batch.subprocess, 'run', side_effect=encode) as encoder:
                self.assertEqual(batch.build_group(('12345678', 2, 64, 64, 1), {0: [job]}, args), 'created')
            self.assertEqual(encoder.call_count, 1)
            self.assertTrue((root / (name + '.ntc.vni')).is_file())


class EncoderLockTests(unittest.TestCase):
    def test_background_locks_share_and_exclude_full_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            code = "import sys,time; from pathlib import Path; from texture_ntc_batch import encoder_lock;\nwith encoder_lock(Path(sys.argv[1])):\n print('locked', flush=True); time.sleep(2)"
            env = os.environ.copy()
            env['PYTHONPATH'] = str(Path(batch.__file__).parent)
            env['VODKA_NTC_BACKGROUND_WORKER'] = '1'
            first = subprocess.Popen([sys.executable, '-c', code, directory], stdout=subprocess.PIPE, text=True, env=env)
            second = None
            try:
                self.assertEqual(first.stdout.readline().strip(), 'locked')
                second = subprocess.Popen([sys.executable, '-c', code, directory], stdout=subprocess.PIPE, text=True, env=env)
                self.assertEqual(second.stdout.readline().strip(), 'locked')
                exclusive = env.copy()
                exclusive.pop('VODKA_NTC_BACKGROUND_WORKER')
                exclusive['VODKA_NTC_STARTUP_DEADLINE'] = str(time.time() + 0.2)
                result = subprocess.run([sys.executable, '-c', code, directory], capture_output=True, text=True, env=exclusive, timeout=5)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('locked', result.stdout)
            finally:
                first.terminate()
                first.wait()
                first.stdout.close()
                if second:
                    second.terminate()
                    second.wait()
                    second.stdout.close()


if __name__ == '__main__':
    unittest.main()
