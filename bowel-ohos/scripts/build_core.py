#!/usr/bin/env python3
"""交叉编译 Bowel 鸿蒙 Go 内核 libbowel.so。"""

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from ohos_build import controller_modfile, find_native_sdk, go_overlay

root = Path(__file__).resolve().parents[1]
out_dir = root / 'ohos' / 'entry' / 'libs' / 'arm64-v8a'
out_dir.mkdir(parents=True, exist_ok=True)

ndk = find_native_sdk()
clang = ndk / 'llvm' / 'bin' / 'clang.exe'
if not clang.is_file():
    clang = ndk / 'llvm' / 'bin' / 'aarch64-unknown-linux-ohos-clang'
readelf = ndk / 'llvm' / 'bin' / 'llvm-readelf.exe'
nm = ndk / 'llvm' / 'bin' / 'llvm-nm.exe'

if not clang.is_file():
    raise SystemExit(f'缺少鸿蒙 NDK 编译器：{clang}')


def find_go():
    go = shutil.which('go')
    if go:
        return go
    fallback = Path(r'D:\tools\go\bin\go.exe')
    if fallback.is_file():
        return str(fallback)
    raise SystemExit('未找到 Go 工具链，请安装 Go 1.27 或更高版本。')


go = find_go()
env = os.environ.copy()
env.setdefault('GOPROXY', 'https://goproxy.cn,direct')
env.setdefault('GOSUMDB', 'off')

goroot = subprocess.check_output(
    [go, 'env', 'GOROOT'], cwd=root / 'core', env=env, text=True
).strip()
overlay = go_overlay(root, goroot)

flags = f'--target=aarch64-linux-ohos --sysroot={ndk / "sysroot"}'
build_env = env.copy()
build_env.update(
    GOOS='linux',
    GOARCH='arm64',
    CGO_ENABLED='1',
    CC=str(clang),
    CGO_CFLAGS=flags,
    CGO_LDFLAGS=f'{flags} -Wl,-z,max-page-size=16384',
)

dst_so = out_dir / 'libbowel.so'

print(f'Go: {go}', flush=True)
print(f'GOROOT: {goroot}', flush=True)
print(f'NDK: {ndk}', flush=True)
print(f'Go overlay: {overlay}', flush=True)
print(f'输出: {dst_so}', flush=True)

with tempfile.TemporaryDirectory(dir=overlay.parent, prefix='controller-') as work:
    modfile = controller_modfile(go, root / 'core', Path(work))
    subprocess.run(
        [
            go, 'build', '-trimpath', '-buildmode=c-shared', '-tags=with_gvisor,ohos,ohos_tun_probe',
            # Retain DWARF locally for fault symbolication; Hvigor strips the HAP copy.
            '-ldflags=-extldflags "-Wl,-z,max-page-size=16384"',
            f'-overlay={overlay}', f'-modfile={modfile}', '-o', str(dst_so), '.',
        ],
        cwd=root / 'core', env=build_env, check=True,
    )

if not dst_so.is_file():
    raise SystemExit(f'构建结束但没有产物：{dst_so}')

if not readelf.is_file():
    raise SystemExit(f'缺少 llvm-readelf：{readelf}')
relocations = subprocess.check_output([str(readelf), '-r', str(dst_so)], text=True, errors='replace')
if 'R_AARCH64_TLS_TPREL' in relocations:
    raise SystemExit('libbowel.so 仍包含 R_AARCH64_TLS_TPREL，musl 无法 dlopen；请检查 Go overlay 是否生效。')
print('TLS 重定位检查通过：无 R_AARCH64_TLS_TPREL。', flush=True)

if not nm.is_file():
    raise SystemExit(f'缺少 llvm-nm：{nm}')
symbols = subprocess.check_output([str(nm), '-D', str(dst_so)], text=True, errors='replace')
missing = [
    name for name in ('BowelStart', 'BowelCall', 'BowelListenTun', 'BowelStartTunnel', 'BowelStopTunnel', 'BowelTunnelStopping')
    if name not in symbols
]
if missing:
    raise SystemExit(f'缺少动态导出符号：{", ".join(missing)}')
print('动态符号检查通过：BowelStart / BowelCall / BowelListenTun / BowelStartTunnel / BowelStopTunnel / BowelTunnelStopping。', flush=True)

print(f'已生成 Go 内核：{dst_so} ({dst_so.stat().st_size // 1024} KB)', flush=True)
