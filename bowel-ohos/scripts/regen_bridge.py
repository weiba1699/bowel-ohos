#!/usr/bin/env python3
"""Regenerate core/bridge_patched from upstream/mobile/bridge + core/ohos.patch.

The OHOS build needs a writable copy of the upstream bridge, because the
upstream tree ships read-only here. Keeping a hand-edited copy is what made
54 versions drift: every patch was applied by hand to a fork nobody could
diff against upstream. This script makes the fork an *artifact*:

    upstream/mobile/bridge  +  core/ohos.patch  ->  core/bridge_patched

Change the patch file, run this, and the fork can never drift again.
"""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "upstream" / "mobile" / "bridge"
DST = ROOT / "core" / "bridge"
PATCH = ROOT / "core" / "ohos.patch"
# The fork lives one directory deeper than upstream's own `../..` replace,
# so the module path has to point at the upstream tree explicitly.
UPSTREAM_REPLACE = "replace github.com/oboo/moho => ../../upstream"


def main() -> int:
    if not SRC.is_dir():
        print(f"missing upstream bridge: {SRC}", file=sys.stderr)
        return 2
    if not PATCH.is_file():
        print(f"missing patch: {PATCH}", file=sys.stderr)
        return 2
    DST.mkdir(parents=True, exist_ok=True)

    # 1. pristine copy of every upstream file (go sources, go.mod, tests, docs)
    for item in SRC.iterdir():
        if item.is_file():
            shutil.copy2(item, DST / item.name)

    # 2. apply the one patch that holds every local change
    result = subprocess.run(
        ["patch", "-p1", "--forward", "--batch", "-i", str(PATCH)],
        cwd=DST, capture_output=True, text=True,
    )
    if result.returncode != 0:
        print(result.stdout, result.stderr, file=sys.stderr)
        print("patch failed; the fork is now half-applied", file=sys.stderr)
        return 1

    # 3. point the module replace at the upstream tree one level up
    gomod = DST / "go.mod"
    text = gomod.read_text(encoding="utf-8")
    text = text.replace("replace github.com/oboo/moho => ../..", UPSTREAM_REPLACE)
    # 原文件是 LF；用 write_text 会被 Windows 换成 CRLF，整份 go.mod 就变了样。
    gomod.write_bytes(text.encode("utf-8"))

    print(f"regenerated {DST.name} from upstream + {PATCH.name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())