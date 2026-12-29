#!/usr/bin/env python3
"""Build the Bowel HarmonyOS HAP (debug, unsigned).

Thin wrapper around `flutter build hap`, with the same toolchain environment as
scripts/env.ps1. libbowel.so is loaded at runtime with dlopen, so its absence
does not block compiling the ArkTS/NAPI side.
"""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FLUTTER = Path(r"D:\tools\flutter-ohos\bin\flutter.bat")
DEVECO = Path(r"D:\homs\DevEcoStudio")
SDK = DEVECO / "sdk"
OHOS_SDK = SDK / "default" / "openharmony"


def build_env() -> dict[str, str]:
    env = os.environ.copy()
    path_entries = [
        str(FLUTTER.parent),
        r"D:\tools\go\bin",
        str(DEVECO / "jbr" / "bin"),
        str(DEVECO / "tools" / "ohpm" / "bin"),
        str(DEVECO / "tools" / "hvigor" / "bin"),
        str(DEVECO / "tools" / "node"),
    ]
    old_path = env.get("Path") or env.get("PATH", "")
    env["Path"] = os.pathsep.join(path_entries + ([old_path] if old_path else []))
    env["DEVECO_SDK_HOME"] = str(SDK)
    env["HOS_SDK_HOME"] = str(OHOS_SDK)
    env["OHOS_SDK_HOME"] = str(OHOS_SDK)
    env["JAVA_HOME"] = str(DEVECO / "jbr")
    return env


def find_hap() -> Path | None:
    candidates: list[Path] = []
    candidates.extend((ROOT / "build" / "ohos" / "hap").glob("*.hap"))
    candidates.extend((ROOT / "ohos" / "entry" / "build" / "default" / "outputs").rglob("*.hap"))
    if not candidates:
        return None
    return max(candidates, key=lambda path: path.stat().st_mtime)


def main() -> int:
    if not FLUTTER.is_file():
        print(f"flutter not found: {FLUTTER}", file=sys.stderr)
        return 2

    command = f'"{FLUTTER}" build hap --debug --no-codesign'
    extra = " ".join(sys.argv[1:])
    if extra:
        command = f"{command} {extra}"

    print(f"$ {command}")
    result = subprocess.run(command, cwd=ROOT, env=build_env(), shell=True)
    if result.returncode != 0:
        print(f"build failed with exit code {result.returncode}", file=sys.stderr)
        return result.returncode

    hap = find_hap()
    if hap is None:
        print("build succeeded but no .hap was found", file=sys.stderr)
        return 1
    print(f"HAP: {hap}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
