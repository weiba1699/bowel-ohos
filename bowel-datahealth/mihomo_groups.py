"""Patch the build's private mihomo v1.19.33 copy, never the Go module cache."""

import hashlib
from pathlib import Path


# The module version is checked by the build before copying. Pin each edit too.
_GROUPS = {
    'Selector': ('selectedProxy', 'db50ca838305e1fef4cad4b1d2a070b7043af6a61ef1192bf5516cb9553b6019'),
    'URLTest': ('fast', '6d58af720ff6bcb368b2d43253a784865fd040d6871598cd2cc7eb8237083565'),
    'Fallback': ('findAliveProxy', '3e9861bdcce02cdc1bfa923c4a402dafce3401542c3d76071c3cfb54b725d7ee'),
}


def _synchronize(code, group, lookup):
    var = group[0].lower()
    recv = f'({var} *{group})'

    def replace(old, new):
        nonlocal code
        if code.count(old) != 1:
            raise RuntimeError(f'unexpected mihomo {group} patch site: {old!r}')
        code = code.replace(old, new)

    replace('"errors"', '"errors"\n\t"sync"')
    replace('\t*GroupBase\n', '\t*GroupBase\n\tselectionMu  sync.Mutex\n\tselectionRev uint64\n\n')
    if group == 'Selector':
        replace('\t\t\ts.selected = name', '\t\t\ts.ForceSet(name)')
    elif group == 'Fallback':
        # A read may clear a dead override. The optional 5s URL test in Set
        # stays outside the selection lock, just like TCP/UDP forwarding.
        replace('f.selected = ""', 'f.setLocked("")')
        replace('f.selected = name\n\tif', 'f.ForceSet(name)\n\tif')
    else:
        # Single.Reset can detach a running Do. Serialize both with fastNode,
        # without holding the lock over GroupBase.healthCheck (network I/O).
        replace('u.fastSingle.Reset()\n\tu.GroupBase.healthCheck()\n\tu.fastSingle.Reset()',
                'u.resetFast()\n\tu.GroupBase.healthCheck()\n\tu.resetFast()')
        replace('u.selected = name\n\tu.fastSingle.Reset()', '''u.selected = name
	u.fastNode = nil
	u.fastSingle.Reset()
}

func (u *URLTest) resetFast() {
	u.selectionMu.Lock()
	defer u.selectionMu.Unlock()
	u.fastSingle.Reset()''')

    if group != 'Selector':
        replace('return json.Marshal(map[string]any{',
                f'member, fixed, _ := {var}.BowelSelection()\n\treturn json.Marshal(map[string]any{{')
        replace(f'{var}.Now(),', 'member.Name(),')
        replace(f'{var}.selected,', 'fixed,')

    # One revision per accepted write, including same-name manual selections.
    # CAS has ForceSet semantics: the adapter validates membership and keeps
    # the returned revision for conditional rollback, never a fresh snapshot.
    force = f'func {recv} ForceSet(name string) {{'
    replace(force, f'''{force}
	{var}.selectionMu.Lock()
	defer {var}.selectionMu.Unlock()
	{var}.setLocked(name)
}}

func {recv} BowelCompareAndSet(revision uint64, name string) (uint64, bool) {{
	{var}.selectionMu.Lock()
	defer {var}.selectionMu.Unlock()
	if revision != {var}.selectionRev {{
		return {var}.selectionRev, false
	}}
	{var}.setLocked(name)
	return {var}.selectionRev, true
}}

func {recv} setLocked(name string) {{
	{var}.selectionRev++''')
    read = f'func {recv} {lookup}(touch bool) C.Proxy {{'
    replace(read, f'''{read}
	{var}.selectionMu.Lock()
	defer {var}.selectionMu.Unlock()
	return {var}.{lookup}Locked(touch)
}}

func {recv} BowelSelection() (C.Proxy, string, uint64) {{
	{var}.selectionMu.Lock()
	defer {var}.selectionMu.Unlock()
	member := {var}.{lookup}Locked(false)
	return member, {var}.selected, {var}.selectionRev
}}

func {recv} {lookup}Locked(touch bool) C.Proxy {{''')
    return code


def patch_log_level(target):
    """Proxy finalizers can log concurrently with the next ApplyConfig."""
    root = Path(target).resolve()
    if '@' in root.name:
        raise RuntimeError('expected a private mihomo copy, not a versioned module cache directory')
    path = root / 'log/log.go'
    original = path.read_bytes()
    if hashlib.sha256(original).hexdigest() != '5ed821bf17536b7a012506baa1fe00550451c81b7f36e291799234ccdd7940df':
        raise RuntimeError('unexpected mihomo v1.19.33 source: log/log.go')
    code = original.decode()
    for old, new in [
        ('"os"', '"os"\n\t"sync/atomic"'),
        ('level  = INFO', 'level atomic.Int32'),
        ('func init() {', 'func init() {\n\tSetLevel(INFO)'),
        ('return level', 'return LogLevel(level.Load())'),
        ('level = newLevel', 'level.Store(int32(newLevel))'),
        ('data.LogLevel < level', 'data.LogLevel < Level()'),
    ]:
        if code.count(old) != 1:
            raise RuntimeError(f'unexpected log level patch site: {old!r}')
        code = code.replace(old, new)
    path.write_bytes(code.encode())


def patch_groups(target):
    """Apply once after copytree and before writing the temporary -modfile."""
    root = Path(target).resolve()
    if '@' in root.name:
        raise RuntimeError('expected a private mihomo copy, not a versioned module cache directory')
    edits = {}
    for group, (lookup, digest) in _GROUPS.items():
        path = root / 'adapter/outboundgroup' / (group.lower() + '.go')
        original = path.read_bytes()
        if hashlib.sha256(original).hexdigest() != digest:
            raise RuntimeError(f'unexpected mihomo v1.19.33 source: {path.name}')
        edits[path] = _synchronize(original.decode(), group, lookup)
    patch_log_level(root)
    for path, code in edits.items():
        path.write_bytes(code.encode())
