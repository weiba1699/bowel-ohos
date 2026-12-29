#!/usr/bin/env python3
"""Compile the production callback lifecycle against a small host NAPI mock."""

import argparse
from pathlib import Path
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', type=Path)
    args = parser.parse_args()
    relative = 'ohos/entry/src/main/cpp/entry.cpp'
    if args.baseline:
        with zipfile.ZipFile(args.baseline) as archive:
            source = archive.read(relative).decode('utf-8')
    else:
        source = (ROOT / relative).read_text(encoding='utf-8')
    globals_start = source.index('std::mutex g_emitMutex;') if 'g_emitMutex' in source else source.index('std::atomic<napi_threadsafe_function> g_tsfn')
    globals_end = source.index('void ThrowError', globals_start)
    callbacks_start = source.index('struct EmitPayload')
    callbacks_end = source.index('int HexValue', callbacks_start)
    start = source.index('napi_value StartBridge(')
    end = source.index('/**\n * callBridge', start)
    detach = source.index('napi_value DetachBridge(')
    detach_end = source.index('/** setVpnStatus', detach)
    fixture = (ROOT / 'scripts/native_lifecycle_test.cpp').read_text(encoding='utf-8')
    production = '\n'.join((source[globals_start:globals_end], source[callbacks_start:callbacks_end], source[start:end], source[detach:detach_end]))
    program = fixture.replace('// PRODUCTION_LIFECYCLE', production)
    compiler = Path(r'D:\tools\w64devkit\w64devkit\bin\g++.exe')
    with tempfile.TemporaryDirectory(prefix='bowel-native-lifecycle-') as folder:
        path = Path(folder)
        cpp = path / 'check.cpp'
        executable = path / 'check.exe'
        cpp.write_text(program, encoding='utf-8')
        subprocess.run([str(compiler), '-std=c++17', '-pthread', '-static', '-O0', str(cpp), '-o', str(executable)], check=True)
        return subprocess.run([str(executable)], timeout=15).returncode


if __name__ == '__main__':
    raise SystemExit(main())
