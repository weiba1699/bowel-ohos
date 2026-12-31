"""Bettbox 鸿蒙端构建公共逻辑：SDK 定位、Go Overlay 补丁、TLS 校验。"""

import hashlib
import json
import os
import re
import runpy
import shutil
import subprocess
from pathlib import Path

NATIVE_COMPILER = Path('llvm') / 'bin' / 'aarch64-unknown-linux-ohos-clang'


def _sdk_candidates():
    candidates = []
    for variable in ('OHOS_NDK_HOME', 'OHOS_NATIVE_SDK'):
        value = os.environ.get(variable)
        if value:
            candidates.append(Path(value).expanduser())

    base_sdk = os.environ.get('OHOS_BASE_SDK_HOME')
    if base_sdk:
        base = Path(base_sdk).expanduser()
        if base.is_dir():
            # 例如：<你的 OHOS SDK 路径>/23
            for entry in base.iterdir():
                if entry.is_dir() and (entry / 'native' / NATIVE_COMPILER).is_file():
                    candidates.append(entry)
            candidates.append(base)

    root = os.environ.get('OHOS_SDK_HOME')
    if root:
        base = Path(root).expanduser()
        if base.is_dir():
            versions = [
                entry for entry in base.iterdir()
                if entry.is_dir() and entry.name.split('.')[0].isdigit()
            ]
            versions.sort(key=lambda entry: [int(part) for part in entry.name.split('.')], reverse=True)
            candidates.extend(versions)
            candidates.append(base)

    deveco = os.environ.get('DEVECO_SDK_HOME')
    if deveco:
        candidates.append(Path(deveco).expanduser() / 'default' / 'openharmony')
    return candidates


def _local_properties_sdk():
    """从 ohos/local.properties 读取 hwsdk.dir（DevEco/hvigor 的 SDK 配置）。"""
    properties = Path(__file__).resolve().parents[1] / 'ohos' / 'local.properties'
    if not properties.is_file():
        return None
    for line in properties.read_text(encoding='utf-8').splitlines():
        key, _, value = line.partition('=')
        if key.strip() in ('hwsdk.dir', 'sdk.dir') and value.strip():
            candidate = Path(value.strip()).expanduser()
            if candidate.is_dir():
                return candidate
    return None


def find_sdk():
    """定位鸿蒙 SDK 根目录，同时提供 native 与 toolchains。"""
    candidates = list(_sdk_candidates())
    local = _local_properties_sdk()
    if local is not None:
        # local.properties 里通常是 sdk 根目录（含 default/openharmony 或版本子目录）
        candidates.append(local)
        if (local / 'default' / 'openharmony').is_dir():
            candidates.append(local / 'default' / 'openharmony')
        for entry in sorted(local.glob('*')):
            if entry.is_dir():
                candidates.append(entry)
    for candidate in candidates:
        if (candidate / 'native' / NATIVE_COMPILER).is_file():
            return candidate
        if (candidate / NATIVE_COMPILER).is_file():
            return candidate.parent
    raise SystemExit(
        '未找到鸿蒙 SDK，请设置 OHOS_BASE_SDK_HOME、OHOS_SDK_HOME 或 DEVECO_SDK_HOME，'
        '或在 ohos/local.properties 中配置 hwsdk.dir。'
    )


def find_native_sdk():
    sdk = find_sdk()
    if (sdk / 'native').is_dir():
        return sdk / 'native'
    return sdk


def controller_modfile(go, module, work):
    """Keep the pinned controller's listen/close operations inside tunnel.Start/Stop."""
    name = 'github.com/metacubex/mihomo'
    dep = json.loads(subprocess.check_output([go, 'mod', 'download', '-json', name], cwd=module))
    # Go forbids overlays in the module cache. Build from a private copy and
    # reject changes to the pinned source instead of patching an unknown server.
    source = Path(dep['Dir'])
    relative = Path('hub/route/server.go')
    original = (source / relative).read_bytes()
    if dep['Version'] != 'v1.19.36' or hashlib.sha256(original).hexdigest() != '01724bd82002cf80b85448ef664ca53a7cb82f529ccf2b7f4a6383282768d256':
        raise RuntimeError('unexpected mihomo controller version or source')
    target = work / 'mihomo'
    shutil.copytree(source, target, copy_function=shutil.copyfile)
    groups = Path(__file__).resolve().parents[2] / 'bowel-datahealth' / 'mihomo_groups.py'
    runpy.run_path(str(groups))['patch_groups'](target)
    # Only the active TUN knows its DNS handler. Expose it in the private copy
    # without opening a port or sending the VPN-only address to the carrier.
    (target / 'listener/bowel_dns.go').write_text('''package listener

import "github.com/metacubex/mihomo/listener/sing_tun"

func BowelTun() *sing_tun.Listener {
    tunMux.Lock()
    defer tunMux.Unlock()
    return tunLister
}
''', encoding='utf-8')
    (target / 'listener/sing_tun/bowel_dns.go').write_text('''package sing_tun

import (
    "context"
    "net"
    "net/netip"
    M "github.com/metacubex/sing/common/metadata"
)

func (l *Listener) BowelDNS(ctx context.Context, conn net.Conn, dst netip.AddrPort) {
    defer conn.Close()
    reader, ok := l.tunStack.(interface{ ProbeRead(context.Context) bool })
    if !ok || !l.handler.ShouldHijackDns(dst) || !reader.ProbeRead(ctx) {
        return
    }
    _ = l.handler.NewConnection(ctx, conn, M.Metadata{Destination: M.SocksaddrFromNetIP(dst)})
}
''', encoding='utf-8')
    code = original.decode().replace('go start', 'start').replace('*http.Server', '*controllerServer')
    code, count = re.subn(r'(\w+Server) = server\n\t\tif err = server.Serve\((.+)\); err != nil \{\n[^\n]+\n\t\t\}',
                          r'\1 = serveController(server, \2)', code)
    if count != 4:
        raise RuntimeError('unexpected mihomo controller listeners')
    # Only Serve blocks. Wait for its listener to be released even when Close
    # wins the race before Serve has registered that listener with http.Server.
    code += '''

type controllerServer struct {
    *http.Server
    done chan struct{}
}

func serveController(server *http.Server, listener net.Listener) *controllerServer {
    s := &controllerServer{server, make(chan struct{})}
    go func() {
        defer close(s.done)
        if err := server.Serve(listener); err != nil && err != http.ErrServerClosed {
            log.Errorln("External controller serve error: %s", err)
        }
    }()
    return s
}

func (s *controllerServer) Close() error {
    err := s.Server.Close()
    <-s.done
    return err
}
'''
    (target / relative).write_text(code, encoding='utf-8')
    tun_replace = _patch_tun(go, module, work, target)
    modfile = work / 'controller.mod'
    modfile.write_text((module / 'go.mod').read_text(encoding='utf-8') +
                       f'\nreplace {name} => "{target.as_posix()}"\n' + tun_replace, encoding='utf-8')
    shutil.copyfile(module / 'go.sum', modfile.with_suffix('.sum'))
    return modfile


def _patch_tun(go, module, work, mihomo):
    """Only the private OHOS build uses a platform-supplied, cancellable TUN."""
    name = 'github.com/metacubex/sing-tun'
    dep = json.loads(subprocess.check_output([go, 'mod', 'download', '-json', name], cwd=module))
    if dep['Version'] != 'v0.4.30':
        raise RuntimeError('unexpected sing-tun version')
    target = work / 'sing-tun'
    shutil.copytree(dep['Dir'], target, copy_function=shutil.copyfile)

    def patch(path, digest, replacements):
        original = path.read_bytes()
        if hashlib.sha256(original).hexdigest() != digest:
            raise RuntimeError(f'unexpected TUN source: {path.name}')
        code = original.decode()
        for old, new in replacements:
            if code.count(old) != 1:
                raise RuntimeError(f'unexpected TUN patch site: {path.name}: {old!r}')
            code = code.replace(old, new)
        path.write_bytes(code.encode())

    # Cleanup and ReCreateTun both call the unlocked closeTunListener. Hold
    # the same mutex as BowelTun while retiring the listener and its fd.
    patch(mihomo / 'listener/listener.go',
          '1a11cda3fb4a87875d817fe29f1e79973cb8cb6eeccc0ae5e22db15df1277758', [
        ('func Cleanup() {\n\tcloseTunListener()\n}', '''func Cleanup() {
    tunMux.Lock()
    defer tunMux.Unlock()
    closeTunListener()
    LastTunConf = LC.Tun{}
}'''),
    ])

    # The VPN extension configures the interface. Its fd need not support
    # Linux TUNGETIFF when neither interface detection nor routing is requested.
    patch(mihomo / 'listener/sing_tun/server.go',
          '4912080479d4b789268e5d07417de78ccf6d2ae61ee7f0ed824147ecb868f2fd', [
        ('if options.FileDescriptor > 0 {',
         'if options.FileDescriptor > 0 && (options.AutoRoute || options.AutoDetectInterface || options.AutoRedirect) {'),
    ])

    # os.NewFile only registers an inherited fd with netpoll if it is already
    # nonblocking. Deadlines belong to that *os.File, never a saved fd number.
    patch(target / 'tun_linux.go',
          'bf30c409d18fbb37a2cd4d1093668a881fe491dac09f2cea745e99918f22c6aa', [
        ('"syscall"', '"syscall"\n\t"time"'),
        ('\t\tnativeTun = &NativeTun{\n\t\t\ttunFd:   options.FileDescriptor,', '''\t\tif err := unix.SetNonblock(options.FileDescriptor, true); err != nil {
            return nil, fmt.Errorf("prepare TUN fd: %w", err)
        }
        nativeTun = &NativeTun{
            tunFd: options.FileDescriptor,'''),
        ('func (t *NativeTun) FrontHeadroom()', '''func (t *NativeTun) SetReadDeadline(deadline time.Time) error {
    return t.tunFile.SetReadDeadline(deadline)
}

func (t *NativeTun) SetDeadline(deadline time.Time) error {
    return t.tunFile.SetDeadline(deadline)
}

func (t *NativeTun) FrontHeadroom()'''),
    ])

    patch(target / 'stack_mipstack.go',
          '0bc87ae1a2cf43abbb71353d10ea356a433c65cbd807b065863a54aa6c146267', [
        ('"context"', '"context"\n\t"errors"\n\t"os"\n\t"sync"\n\t"sync/atomic"\n\t"syscall"'),
        ('type Mipstack struct {', '''type Mipstack struct {
    reading atomic.Bool
    deadline func(time.Time) error
    wakeMu sync.Mutex
    wakeAck chan bool
    loops sync.WaitGroup'''),
        ('\ts.stack = stack\n\tgo s.readLoop()\n\tgo s.writeLoop()', '''    if d, ok := s.tun.(interface{ SetDeadline(time.Time) error }); ok {
        // Reject devices without working netpoll before starting a blocking read.
        if err := d.SetDeadline(time.Time{}); err != nil {
            return fmt.Errorf("TUN cannot interrupt I/O: %w", err)
        }
        s.deadline = d.SetDeadline
    }
    s.stack = stack
    s.reading.Store(true)
    s.loops.Add(2)
    go func() { defer s.loops.Done(); defer s.reading.Store(false); s.readLoop() }()
    go func() { defer s.loops.Done(); s.writeLoop() }()'''),
        ('''\t// The listener owns TUN.Close. Do not wait for its blocking Read here.
\tif s.stack != nil {
\t\treturn s.stack.Close()
\t}
\treturn nil''', '''    if s.stack == nil { return nil }
    if s.deadline == nil { return s.stack.Close() }
    s.wakeMu.Lock()
    s.reading.Store(false)
    // Interrupt Read and reflected writes. Stack.Close wakes the output queue.
    // Only after both workers return may the listener close its own *os.File.
    wakeErr := s.deadline(time.Now())
    s.wakeMu.Unlock()
    err := s.stack.Close()
    s.loops.Wait()
    return errors.Join(wakeErr, err)'''),
        ('func (s *Mipstack) readLoop() {', '''func (s *Mipstack) ReadAlive() bool { return s.reading.Load() }

// An idle TUN is healthy if its actual reader can wake and resume. Never
// interrupt writes or use a saved fd number. Only the reader clears the
// deadline, under the same lock as Close, even if the caller timed out.
func (s *Mipstack) ProbeRead(ctx context.Context) bool {
    d, ok := s.tun.(interface{ SetReadDeadline(time.Time) error })
    if !ok || ctx.Err() != nil { return false }
    s.wakeMu.Lock()
    if !s.reading.Load() || s.wakeAck != nil || d.SetReadDeadline(time.Now()) != nil {
        s.wakeMu.Unlock()
        return false
    }
    ack := make(chan bool, 1)
    s.wakeAck = ack
    s.wakeMu.Unlock()
    select {
    case ok := <-ack: return ok && s.reading.Load() && ctx.Err() == nil
    case <-ctx.Done(): return false
    }
}

func (s *Mipstack) resumeRead() bool {
    s.wakeMu.Lock()
    defer s.wakeMu.Unlock()
    if s.wakeAck == nil || !s.reading.Load() { return false }
    d := s.tun.(interface{ SetReadDeadline(time.Time) error })
    ok := d.SetReadDeadline(time.Time{}) == nil
    s.wakeAck <- ok
    s.wakeAck = nil
    return ok
}

func (s *Mipstack) readLoop() {'''),
        *[(f'\tfor {{\n\t\tn, err := {read}',
           f'\tfor s.reading.Load() {{\n\t\tn, err := {read}\n'
           '\t\tif !s.reading.Load() || errors.Is(err, syscall.EBADF) { return }\n'
           '\t\tif errors.Is(err, os.ErrDeadlineExceeded) { if !s.resumeRead() { return }; err = nil }')
          for read in ('device.Read(buffer)', 'linuxTUN.BatchRead(buffers, offset, sizes)')],
    ])
    return f'replace {name} => "{target.as_posix()}"\n'


def go_overlay(root, goroot):
    """生成鸿蒙 Go 运行时适配：c-shared 在 musl 下改用固定 TLS 槽位存放 g。

    Go 的 linux/arm64 运行时把 g 的 TLS 偏移放在 runtime.tls_g，并用
    initial-exec 模型访问；musl 拒绝 dlopen 这样的库。musl/aarch64 规定
    TP 上方 16 字节为空档（GAP_ABOVE_TP），因此这里把 runtime.tls_g 改成
    普通全局变量（内容固定为 8，即 TP+8），和 Android 使用固定槽位一样。
    另外 musl 调用 .init_array 时不传 argc/argv，需要给 runtime 一个合法的
    空 argv 缓冲，让 sysargs 走 /proc/self/auxv 兜底。
    """
    overlay_directory = root / 'core' / 'build' / 'ohos-go-overlay'
    files = {}

    def write(relative, content):
        destination = overlay_directory / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(content, encoding='utf-8')
        files[str(Path(goroot) / relative)] = str(destination)

    tls_asm = (Path(goroot) / 'src' / 'runtime' / 'tls_arm64.s').read_text(encoding='utf-8')
    if (tls_asm.count('MOVD' + chr(9) + 'runtime·tls_g(SB), R27') != 2
            or tls_asm.count('GLOBL runtime·tls_g+0(SB), TLSBSS, $8') != 1):
        raise SystemExit('Go 的 src/runtime/tls_arm64.s 与预期不一致，无法生成鸿蒙 TLS 适配。')
    tls_asm = tls_asm.replace('runtime·tls_g', 'runtime·ohos_tls_g_offset')
    start = tls_asm.index('#ifdef TLSG_IS_VARIABLE')
    tail = tls_asm.index('GLOBL runtime·ohos_tls_g_offset+0(SB), TLSBSS, $8')
    end = tls_asm.index(chr(10) + '#endif' + chr(10), tail) + len(chr(10) + '#endif' + chr(10))
    replacement = (
        '// 鸿蒙（musl/aarch64）：TP 上方 16 字节为保留空档（GAP_ABOVE_TP），'
        '使用 TP+8 作为 g 的槽位。' + chr(10)
        + 'DATA runtime·ohos_tls_g_offset+0(SB)/8, $8' + chr(10)
        + 'GLOBL runtime·ohos_tls_g_offset+0(SB), NOPTR, $8' + chr(10)
    )
    tls_asm = tls_asm[:start] + replacement + tls_asm[end:]
    if tls_asm.count('$8' + chr(10) + 'GLOBL runtime·ohos_tls_g_offset') != 1:
        raise SystemExit('鸿蒙 TLS 槽位定义生成失败。')
    write('src/runtime/tls_arm64.s', tls_asm)

    settls = (Path(goroot) / 'src' / 'runtime' / 'asm_arm64.s').read_text(encoding='utf-8')
    if settls.count('MOVW' + chr(9) + 'R0, 8(RSP) // argc') != 1 or settls.count('MOVD' + chr(9) + 'R1, 16(RSP) // argv') != 1:
        raise SystemExit('Go 的 src/runtime/asm_arm64.s 缺少 rt0_go 参数入口，无法生成鸿蒙启动适配。')
    # musl 调用 .init_array 时不传参数，R0/R1 是垃圾值。给一个全零 argv 缓冲，
    # sysargs 会走 /proc/self/auxv 兜底读取页大小和硬件能力。
    settls = settls.replace(
        'MOVW' + chr(9) + 'R0, 8(RSP) // argc',
        'MOVW' + chr(9) + 'ZR, 8(RSP) // argc（musl 不向 init_array 传参）',
        1,
    ).replace(
        'MOVD' + chr(9) + 'R1, 16(RSP) // argv',
        'MOVD' + chr(9) + '$runtime·ohos_empty_argv(SB), R1 // argv（全零缓冲，供 sysargs 兜底）'
        + chr(10) + chr(9) + 'MOVD' + chr(9) + 'R1, 16(RSP)',
        1,
    )
    settls = settls.replace(
        'GLOBL _rt0_arm64_lib_argv<>(SB),NOPTR, $8',
        'GLOBL _rt0_arm64_lib_argv<>(SB),NOPTR, $8' + chr(10)
        + 'GLOBL runtime·ohos_empty_argv+0(SB), NOPTR, $24',
        1,
    )
    if 'ohos_empty_argv' not in settls:
        raise SystemExit('Go 的 src/runtime/asm_arm64.s 缺少 argc/argv 定义，无法生成鸿蒙启动适配。')
    write('src/runtime/asm_arm64.s', settls)

    # 根证书：鸿蒙（GOOS=linux）不在 Go 的证书搜索路径里，crypto/x509 会拿到空池，
    # 导致核心自身的 HTTPS 全部校验失败（DoH 解析 proxy-server-nameserver、
    # rule-providers 拉取、带校验的 TLS 节点）。这里补一个同包 init，
    # 把鸿蒙/Android 风格的证书目录追加进 crypto/x509 的搜索列表。
    # 文件名 zz_ 前缀保证 init 顺序在 root_linux.go 之后。
    write('src/crypto/x509/zz_ohos_roots.go', '''package x509

// 鸿蒙（OpenHarmony/HarmonyOS）的 CA 库布局与 Android 一致，
// 但 Go 只会在 GOOS=android 时搜索它们；鸿蒙构建使用 GOOS=linux，
// 因此这里显式追加，缺失的路径会被自动跳过。
func init() {
	certDirectories = append(certDirectories,
		"/system/etc/security/cacerts",    // 鸿蒙/Android 系统根证书
		"/data/misc/keychain/certs-added", // 用户安装的根证书
		"/data/service/el1/public/security/cacerts", // 鸿蒙 EL1 公共证书目录
	)
	certFiles = append(certFiles,
		"/system/etc/ssl/certs/cacert.pem",
		"/etc/ssl/certs/cacert.pem",
	)
}
''')

    # HarmonyOS 禁止应用直接 dump NETLINK_ROUTE。只替换 net 的接口/地址查询，
    # 不改 syscall.NetlinkRIB：mihomo UDP 环路检测与 InterfaceByName 都会走这里。
    # OH_NetConn_* 复用已有 GET_NETWORK_INFO 权限，SO_BINDTODEVICE 仍正常执行。
    interfaces = (Path(goroot) / 'src' / 'net' / 'interface_linux.go').read_text(encoding='utf-8')
    for signature, body in (
        ('func interfaceTable(ifindex int) ([]Interface, error)', 'return ohosInterfaceTable(ifindex)'),
        ('func interfaceAddrTable(ifi *Interface) ([]Addr, error)', 'return ohosInterfaceAddrTable(ifi)'),
    ):
        declaration = signature + ' {'
        if interfaces.count(declaration) != 1:
            raise SystemExit(f'Go 的 net/interface_linux.go 缺少预期入口：{signature}')
        start = interfaces.index(declaration)
        end = interfaces.index('\n}\n', start) + len('\n}\n')
        interfaces = interfaces[:start] + declaration + '\n\t' + body + '\n}\n' + interfaces[end:]
    write('src/net/interface_linux.go', interfaces)
    native_sources = Path(__file__).resolve().parent / 'ohos-net'
    for source in ('interface_records.go', 'interface_cgo.go'):
        write('src/net/zz_ohos_' + source, (native_sources / source).read_text(encoding='utf-8'))

    manifest = overlay_directory / 'overlay.json'
    manifest.write_text(json.dumps({'Replace': files}, indent=2) + chr(10), encoding='utf-8')
    return manifest
