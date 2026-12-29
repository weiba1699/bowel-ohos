#!/usr/bin/env python3
"""Build an unsigned release and retain its matching local diagnostic symbols."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import zipfile

from build_hap import FLUTTER, ROOT, build_env


def sha256(path: Path) -> str:
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


HEALTH = ROOT.parent / 'bowel-datahealth'


def source_name(p: Path) -> str:
    if p.parent == HEALTH:
        return f'_shared/bowel-datahealth/{p.name}'
    return p.relative_to(ROOT).as_posix()


def source_files() -> list[Path]:
    files = list((ROOT / 'lib').rglob('*.dart'))
    files.extend((ROOT / 'core').glob('*.go'))
    files.extend((ROOT / 'core/bridge').rglob('*.go'))
    files.extend(ROOT / name for name in ('core/bridge/go.mod', 'core/bridge/go.sum'))
    files.extend((ROOT / 'upstream/internal').rglob('*.go'))
    files.extend((ROOT / 'scripts/ohos-net').glob('*.go'))
    files.extend(ROOT / name for name in ('core/go.mod', 'core/go.sum', 'upstream/go.mod', 'upstream/go.sum', 'scripts/build_core.py', 'scripts/ohos_build.py'))
    for folder in ('ets', 'cpp'):
        files.extend((ROOT / 'ohos/entry/src/main' / folder).rglob('*'))
    files.extend(ROOT / name for name in (
        'pubspec.yaml', 'pubspec.lock', 'scripts/build_diagnostic_release.py',
        'ohos/build-profile.json5', 'ohos/entry/build-profile.json5',
        'ohos/entry/src/main/module.json5', 'ohos/AppScope/app.json5',
        'ohos/entry/src/main/resources/rawfile/buildinfo.json5',
        'ohos/entry/src/main/resources/base/profile/form_config.json',
        'ohos/entry/src/main/resources/base/media/card_preview_1x2.png',
    ))
    files.extend((ROOT / 'ohos/entry/src/main/resources').glob('*/element/string.json'))
    files.extend(HEALTH.glob('*.go'))
    files.extend([HEALTH / 'go.mod', HEALTH / 'go.sum', HEALTH / 'mihomo_groups.py', HEALTH / 'check_mihomo_groups.py'])
    return sorted({p for p in files if p.is_file()}, key=lambda p: source_name(p))


def build_id(path: Path) -> str:
    tool = Path(r'D:\homs\DevEcoStudio\sdk\default\openharmony\native\llvm\bin\llvm-readelf.exe')
    result = subprocess.run([str(tool), '-n', str(path)], capture_output=True, text=True, errors='replace', check=True)
    match = re.search(r'Build ID:\s*([0-9a-f]+)', result.stdout)
    return match.group(1) if match else ''


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--label', required=True)
    args = parser.parse_args()
    if not re.fullmatch(r'[a-zA-Z0-9._-]+', args.label):
        parser.error('label may contain only letters, digits, dots, underscores and hyphens')
    files = source_files()
    sources = {source_name(p): sha256(p) for p in files}
    source_id = hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest()
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    identifier = f'{args.label}-{stamp}-{source_id[:12]}'
    symbols = ROOT / 'build' / 'diagnostic-symbols' / identifier
    symbols.mkdir(parents=True, exist_ok=False)
    core = ROOT / 'ohos/entry/libs/arm64-v8a/libbowel.so'
    metadata = {
        'format': 1,
        'buildId': identifier,
        'label': args.label,
        'builtAt': datetime.now(timezone.utc).isoformat(),
        'sourceId': source_id,
        'abi': 'arm64-v8a',
        'mode': 'release',
        'coreUnstrippedSha256': sha256(core),
        'symbols': 'Flutter split debug info, Go and NAPI DWARF, and ArkTS source maps retained locally',
    }
    resource = ROOT / 'ohos/entry/src/main/resources/rawfile/diagnostic-build.json'
    resource.write_text(json.dumps(metadata, ensure_ascii=True, indent=2) + '\n', encoding='utf-8')
    command = [str(FLUTTER), 'build', 'hap', '--release', '--no-codesign', '--no-pub', f'--split-debug-info={symbols}']
    result = subprocess.run(command, cwd=ROOT, env=build_env())
    if result.returncode:
        return result.returncode
    if sources != {source_name(p): sha256(p) for p in source_files()}:
        raise RuntimeError('source files changed during the build; rebuild before archiving symbols')
    hap = ROOT / 'build/ohos/hap/entry-default-unsigned.hap'
    native = ROOT / 'ohos/entry/build/default/intermediates/cmake/default/obj/arm64-v8a/libentry.so'
    mapping = ROOT / 'ohos/entry/build/default/intermediates/source_map/default/sourceMaps.map'
    if not native.is_file() or not mapping.is_file() or not list(symbols.glob('*.symbols')):
        raise RuntimeError('release succeeded but required diagnostic symbols are missing')
    shutil.copy2(native, symbols / 'libentry-unstripped.so')
    shutil.copy2(core, symbols / 'libbowel-unstripped.so')
    shutil.copy2(mapping, symbols / 'sourceMaps.map')
    with zipfile.ZipFile(hap) as package:
        for name in ('libapp.so', 'libentry.so', 'libbowel.so', 'libflutter.so'):
            (symbols / name).write_bytes(package.read(f'libs/arm64-v8a/{name}'))
        embedded = json.loads(package.read('resources/rawfile/diagnostic-build.json'))
        if embedded != metadata:
            raise RuntimeError('packaged build metadata does not match this build')
    libraries = {
        p.name: {'sha256': sha256(p), 'bytes': p.stat().st_size, 'buildId': build_id(p)}
        for p in symbols.glob('*.so')
    }
    for name in ('libentry', 'libbowel'):
        native_id = libraries[f'{name}.so']['buildId']
        if not native_id or native_id != libraries[f'{name}-unstripped.so']['buildId']:
            raise RuntimeError(f'{name} debug symbols do not match the packaged library')
    manifest = {
        'build': metadata,
        'hap': {'sha256': sha256(hap), 'bytes': hap.stat().st_size},
        'libraries': libraries,
        'sources': sources,
    }
    (symbols / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=True, indent=2) + '\n', encoding='utf-8')
    with zipfile.ZipFile(symbols / 'sources.zip', 'w', zipfile.ZIP_DEFLATED) as snapshot:
        for path in files:
            snapshot.write(path, source_name(path))
    print(json.dumps({'buildId': identifier, 'hap': str(hap), 'sha256': manifest['hap']['sha256'], 'symbols': str(symbols)}, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
