from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class ProgressColorTests(unittest.TestCase):
    def test_style_selection_and_extended_rgb(self):
        compiler = shutil.which('c++') or shutil.which('g++') or shutil.which('clang++')
        if compiler is None:
            self.skipTest('C++17 compiler not found')
        root = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / 'progress-color-test'
            subprocess.run([
                compiler, '-std=c++17', '-Wall', '-Wextra', '-Werror',
                '-I', str(root / 'Tweak/Features/Playback'),
                str(root / 'Tests/progress_color_test.cpp'), '-o', str(binary),
            ], check=True, capture_output=True, text=True)
            subprocess.run([str(binary)], check=True, capture_output=True, text=True)
