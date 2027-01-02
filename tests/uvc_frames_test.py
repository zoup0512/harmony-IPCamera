"""Run: python tests/uvc_frames_test.py -v (C++17 host compiler)."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from recorder_archive_test import find_vcvars


class UvcFramesTest(unittest.TestCase):
    def test_descriptors_and_payloads(self):
        source = Path(__file__).resolve().with_suffix('.cpp')
        production = source.parents[1] / 'entry/src/main/cpp/uvc_frames.cpp'
        with tempfile.TemporaryDirectory(prefix='ipcam-uvc-') as temp:
            work = Path(temp)
            exe = work / ('uvc.exe' if os.name == 'nt' else 'uvc')
            if os.name == 'nt' and not os.environ.get('CXX'):
                args = ['cl', '/nologo', '/std:c++17', '/utf-8', '/EHsc', '/W4',
                        str(source), str(production), f'/Fe:{exe}']
                vcvars = find_vcvars()
                if vcvars:
                    batch = work / 'build.cmd'
                    batch.write_text(f'@call "{vcvars}" >nul || exit /b 1\n'
                                     + subprocess.list2cmdline(args), encoding='utf-8')
                    args = [os.environ['COMSPEC'], '/d', '/c', str(batch)]
            else:
                args = [os.environ.get('CXX') or 'c++', '-std=c++17', '-Wall', '-Wextra',
                        str(source), str(production), '-o', str(exe)]
            subprocess.run(args, cwd=work, check=True, timeout=120)
            subprocess.run([exe], cwd=work, check=True, timeout=30)


if __name__ == '__main__':
    unittest.main()
