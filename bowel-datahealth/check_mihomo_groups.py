"""Offline host race regression. Run: python -I check_mihomo_groups.py"""

import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile


TEST = r'''package outboundgroup

import (
    "context"
    "encoding/json"
    "sync"
    "testing"
    "time"

    "github.com/metacubex/mihomo/adapter"
    "github.com/metacubex/mihomo/adapter/outbound"
    "github.com/metacubex/mihomo/adapter/provider"
    "github.com/metacubex/mihomo/common/utils"
    C "github.com/metacubex/mihomo/constant"
    P "github.com/metacubex/mihomo/constant/provider"
)

type bowelGroup interface {
    ProxyGroup
    SelectAble
    BowelSelection() (C.Proxy, string, uint64)
    BowelCompareAndSet(uint64, string) (uint64, bool)
}

// Base returns ErrNotSupport for TCP/UDP. All delay and health data are local.
type bowelLeaf struct {
    C.Proxy
    delay uint16
    dead bool
    started, release chan struct{}
}

func (p *bowelLeaf) AliveForTestUrl(string) bool { return !p.dead }
func (p *bowelLeaf) LastDelayForTestUrl(string) uint16 { return p.delay }
func (p *bowelLeaf) URLTest(ctx context.Context, _ string, _ utils.IntRanges[uint16]) (uint16, error) {
    close(p.started)
    select {
    case <-p.release: return p.delay, nil
    case <-ctx.Done(): return 0, ctx.Err()
    }
}

func bowelFixture(t *testing.T, kind C.AdapterType) (bowelGroup, *bowelLeaf, *bowelLeaf) {
    t.Helper()
    leaf := func(name string, delay uint16) *bowelLeaf {
        base := outbound.NewBase(outbound.BaseOption{Name: name, Type: C.Trojan})
        return &bowelLeaf{Proxy: adapter.NewProxy(base), delay: delay}
    }
    a, b := leaf("a", 10), leaf("node-two", 15)
    members := []C.Proxy{a, b}
    pd, err := provider.NewCompatibleProvider("local", members, provider.NewHealthCheck(members, "", 0, 0, true, nil))
    if err != nil { t.Fatal(err) }
    t.Cleanup(func() { _ = pd.Close() })
    providers := []P.ProxyProvider{pd}
    opt := GroupCommonOption{Name: "group", URL: "https://test.invalid/"}
    var g bowelGroup
    switch kind {
    case C.Selector: g, err = NewSelector(opt, SelectorOption{}, a, providers)
    case C.URLTest: g, err = NewURLTest(opt, URLTestOption{Tolerance: 100}, a, providers)
    case C.Fallback: g, err = NewFallback(opt, FallbackOption{}, a, providers)
    }
    if err != nil { t.Fatal(err) }
    return g, a, b
}

func TestBowelCommitAndRollback(t *testing.T) {
    for _, kind := range []C.AdapterType{C.Selector, C.URLTest, C.Fallback} {
        t.Run(kind.String(), func(t *testing.T) {
            g, a, b := bowelFixture(t, kind)
            check := func(want C.Proxy, fixed string) uint64 {
                t.Helper()
                member, got, rev := g.BowelSelection()
                if member != want || got != fixed || g.Now() != want.Name() || g.Unwrap(nil, true) != want {
                    t.Fatalf("want %s/%q, got %s/%q", want.Name(), fixed, member.Name(), got)
                }
                return rev
            }
            rev := check(a, "") // warm URLTest's 10-second cache
            if g.Set("missing") == nil || check(a, "") != rev { t.Fatal("invalid Set wrote state") }
            next, ok := g.BowelCompareAndSet(rev, b.Name())
            if !ok || next == rev || check(b, b.Name()) != next { t.Fatal("commit") }
            // b is within tolerance, but clearing the override must drop its cached win.
            if _, ok := g.BowelCompareAndSet(next, ""); !ok { t.Fatal("rollback") }
            rev = check(a, "")
            g.ForceSet("")
            if _, ok := g.BowelCompareAndSet(rev, b.Name()); ok { t.Fatal("overrode manual clear") }
            if err := g.Set(a.Name()); err != nil { t.Fatal(err) }
            rev = check(a, a.Name())
            if g.Set(b.Name()) != nil || g.Set(a.Name()) != nil { t.Fatal("manual ABA") }
            if _, ok := g.BowelCompareAndSet(rev, b.Name()); ok { t.Fatal("stale commit won ABA") }
            next, ok = g.BowelCompareAndSet(check(a, a.Name()), b.Name())
            if !ok || g.Set(b.Name()) != nil { t.Fatal("same-name manual selection") }
            if _, ok := g.BowelCompareAndSet(next, a.Name()); ok { t.Fatal("rolled back over manual choice") }
            check(b, b.Name())
        })
    }
}

func TestBowelFallbackDeadOverride(t *testing.T) {
    g, a, b := bowelFixture(t, C.Fallback)
    b.dead = true
    g.ForceSet(b.Name())
    member, fixed, rev := g.BowelSelection()
    if member != a || fixed != "" || rev != 2 { t.Fatal("dead selection not cleared atomically") }
    b.started, b.release = make(chan struct{}), make(chan struct{})
    done := make(chan error, 1)
    go func() { done <- g.Set(b.Name()) }()
    <-b.started
    manual := make(chan error, 1)
    go func() { manual <- g.Set(a.Name()) }()
    select {
    case err := <-manual: if err != nil { t.Fatal(err) }
    case <-time.After(time.Second): t.Fatal("lock held over Fallback URLTest")
    }
    close(b.release)
    if err := <-done; err != nil { t.Fatal(err) }
    if member, fixed, _ := g.BowelSelection(); member != a || fixed != a.Name() { t.Fatal("late overwrite") }
}

func TestBowelConcurrentSelection(t *testing.T) {
    for _, kind := range []C.AdapterType{C.Selector, C.URLTest, C.Fallback} {
        t.Run(kind.String(), func(t *testing.T) {
            g, a, b := bowelFixture(t, kind)
            names := []string{a.Name(), b.Name()}
            start := make(chan struct{})
            var wg sync.WaitGroup
            run := func(work func(int)) {
                wg.Add(1)
                go func() {
                    defer wg.Done()
                    <-start
                    for i := 0; i < 1500; i++ { work(i) }
                }()
            }
            // The same calls made by controller PUT and DELETE, without a listener.
            run(func(i int) { if err := g.Set(names[i%2]); err != nil { t.Error(err) } })
            run(func(i int) { if i%3 == 0 { g.ForceSet("") } else { g.ForceSet(names[i%2]) } })
            run(func(i int) {
                member, fixed, rev := g.BowelSelection()
                if fixed != "" && member.Name() != fixed { t.Error("inconsistent snapshot") }
                if next, ok := g.BowelCompareAndSet(rev, names[i%2]); ok {
                    g.BowelCompareAndSet(next, fixed)
                }
            })
            run(func(i int) {
                if p := g.Unwrap(nil, i%2 == 0); p != a && p != b { t.Error("unexpected proxy") }
                _ = g.Now()
                _ = g.SupportUDP()
                _ = g.IsL3Protocol(&C.Metadata{})
                if _, err := g.DialContext(context.Background(), &C.Metadata{}); err != C.ErrNotSupport { t.Error(err) }
                if _, err := g.ListenPacketContext(context.Background(), &C.Metadata{}); err != C.ErrNotSupport { t.Error(err) }
            })
            run(func(int) {
                data, err := g.MarshalJSON()
                var state struct { Now, Fixed string }
                if err != nil || json.Unmarshal(data, &state) != nil || state.Now == "" ||
                    (state.Fixed != "" && state.Fixed != state.Now) { t.Errorf("inconsistent JSON %s", data) }
            })
            if u, ok := g.(*URLTest); ok {
                run(func(i int) { if i%10 == 0 { u.healthCheck() } })
            }
            close(start)
            wg.Wait()
        })
    }
}
'''


def main():
    projects = Path(__file__).resolve().parents[1]
    go = shutil.which('go') or r'D:\tools\go\bin\go.exe'
    os.environ.update(GOTOOLCHAIN='local', GOWORK='off', GOFLAGS='', GOPROXY='off',
                      GOSUMDB='off', GONOPROXY='none', GOVCS='*:off')
    host = json.loads(subprocess.check_output([go, 'env', '-json', 'GOHOSTOS', 'GOHOSTARCH', 'GOMODCACHE']))
    proxy = Path(host['GOMODCACHE']) / 'cache/download'
    cc = shutil.which('gcc') or r'D:\tools\w64devkit\w64devkit\bin\gcc.exe'
    os.environ.update(GOOS=host['GOHOSTOS'], GOARCH=host['GOHOSTARCH'], CGO_ENABLED='1', CC=cc,
                      PATH=str(Path(cc).parent) + os.pathsep + os.environ['PATH'])
    for flag in ('CGO_CFLAGS', 'CGO_LDFLAGS', 'CGO_CXXFLAGS', 'CGO_CPPFLAGS'):
        os.environ.pop(flag, None)

    with tempfile.TemporaryDirectory(prefix='bowel-groups-') as temp:
        # The installed cache is a read-only file:// source. No direct/VCS fallback.
        os.environ.update(GOPROXY=proxy.as_uri(), GOMODCACHE=str(Path(temp) / 'mod'))
        digests = set()
        for project, module, helper in [('bowel-ohos', 'core', 'controller_modfile'),
                                        ('bowel-ohos-mygo', 'upstream', 'vpn_modfile')]:
            root, work = projects / project, Path(temp) / project
            work.mkdir()
            print(f'{project}: {helper}, offline go test -race -count=2', flush=True)
            for name in ('go.mod', 'go.sum'):
                shutil.copyfile(root / module / name, work / name)
            prepare = runpy.run_path(str(root / 'scripts/ohos_build.py'))[helper]
            modfile = prepare(go, work, work)
            group = work / 'mihomo/adapter/outboundgroup'
            code = b''.join((group / file).read_bytes() for file in ('selector.go', 'urltest.go', 'fallback.go'))
            digests.add(hashlib.sha256(code).hexdigest())
            (group / 'bowel_selection_test.go').write_text(TEST, encoding='utf-8')
            # Resolve project-relative replaces at their real root. Only the temp
            # modfile/sum may acquire upstream's test-only dependencies (testify).
            subprocess.run([go, 'test', '-race', '-count=2', '-timeout=90s', '-v', '-run=^TestBowel',
                            '-mod=mod', f'-modfile={modfile}', 'github.com/metacubex/mihomo/adapter/outboundgroup'],
                           cwd=root / module, check=True)
        if len(digests) != 1:
            raise RuntimeError('group source differs across projects')
        print('Identical Selector/URLTest/Fallback SHA-256:', digests.pop())


if __name__ == '__main__':
    main()
