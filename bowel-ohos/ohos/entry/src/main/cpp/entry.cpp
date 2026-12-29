#include "napi/native_api.h"
#include "hilog/log.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <new>
#include <string>
#include <utility>
#include <vector>

// 必须定义 LOG_DOMAIN/LOG_TAG，否则 OH_LOG_* 会用默认（空 tag）导致日志不落盘
#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x0001
#define LOG_TAG "BowelNative"

namespace {

using BowelStartFn = char* (*)(const char* dir, void* emitFn);
using BowelSetAppDirFn = int (*)(const char* dir);
using BowelCallFn = char* (*)(const char* method, const char* payload);
using BowelSetVPNStatusFn = void (*)(const char* status, const char* errText);
using BowelSetAppRulesFn = void (*)(int on);
using BowelListenTunFn = int (*)(const char* sockPath);
using BowelStartTunnelFn = int (*)(int fd);
using BowelStopTunnelFn = void (*)();
using BowelTunnelRunningFn = int (*)();
using BowelTunnelStoppingFn = int (*)();
using BowelTunnelStatsFn = char* (*)();
using BowelFreeFn = void (*)(char* text);

struct BowelApi {
    void* handle = nullptr;
    BowelStartFn start = nullptr;
    BowelSetAppDirFn setAppDir = nullptr;
    BowelCallFn call = nullptr;
    BowelSetVPNStatusFn setVpnStatus = nullptr;
    BowelSetAppRulesFn setAppRules = nullptr;
    BowelListenTunFn listenTun = nullptr;
    BowelStartTunnelFn startTunnel = nullptr;
    BowelStopTunnelFn stopTunnel = nullptr;
    BowelTunnelRunningFn tunnelRunning = nullptr;
    BowelTunnelStoppingFn tunnelStopping = nullptr;
    BowelTunnelStatsFn tunnelStats = nullptr;
    BowelFreeFn freeFn = nullptr;
};

BowelApi g_api;
std::mutex g_apiMutex;
std::mutex g_emitMutex;
napi_threadsafe_function g_tsfn = nullptr;
napi_env g_emitEnv = nullptr;
uintptr_t g_emitGeneration = 0;

void ThrowError(napi_env env, const std::string& message) {
    napi_throw_error(env, nullptr, message.c_str());
}

void ThrowTypeError(napi_env env, const char* message) {
    napi_throw_type_error(env, nullptr, message);
}

napi_value IntResult(napi_env env, int32_t value) {
    napi_value result;
    napi_create_int32(env, value, &result);
    return result;
}

napi_value BoolResult(napi_env env, bool value) {
    napi_value result;
    napi_get_boolean(env, value, &result);
    return result;
}

napi_value StringResult(napi_env env, const std::string& value) {
    napi_value result;
    napi_create_string_utf8(env, value.c_str(), value.size(), &result);
    return result;
}

bool GetStringArg(napi_env env, napi_value value, std::string* out, const char* name) {
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_string) {
        std::string message = std::string(name) + " must be a string";
        ThrowTypeError(env, message.c_str());
        return false;
    }
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        ThrowTypeError(env, "invalid utf8 string argument");
        return false;
    }
    std::vector<char> buffer(length + 1, '\0');
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, buffer.data(), buffer.size(), &copied) != napi_ok) {
        ThrowTypeError(env, "invalid utf8 string argument");
        return false;
    }
    *out = std::string(buffer.data(), copied);
    return true;
}

void FreeCString(char* text) {
    if (text == nullptr) {
        return;
    }
    if (g_api.freeFn != nullptr) {
        g_api.freeFn(text);
    } else {
        std::free(text);
    }
}

/**
 * dlopen libbowel.so 并解析导出符号。
 * 失败信息必须带 dlerror()，否则 ArkTS 侧只能看到一句没有上下文的异常。
 */
bool LoadBowelLibrary(std::string* error) {
    std::lock_guard<std::mutex> lock(g_apiMutex);
    if (g_api.handle != nullptr) {
        return true;
    }

    dlerror();
    void* handle = dlopen("libbowel.so", RTLD_NOW | RTLD_GLOBAL);
    if (handle == nullptr) {
        const char* reason = dlerror();
        *error = std::string("dlopen(libbowel.so) failed: ") + (reason != nullptr ? reason : "unknown");
        return false;
    }

    std::string missing;
    auto resolve = [&](const char* name) -> void* {
        dlerror();
        void* symbol = dlsym(handle, name);
        const char* reason = dlerror();
        if (symbol == nullptr) {
            if (!missing.empty()) {
                missing += ", ";
            }
            missing += name;
            if (reason != nullptr) {
                missing += " (";
                missing += reason;
                missing += ")";
            }
        }
        return symbol;
    };

    BowelApi loaded;
    loaded.start = reinterpret_cast<BowelStartFn>(resolve("BowelStart"));
    loaded.setAppDir = reinterpret_cast<BowelSetAppDirFn>(resolve("BowelSetAppDir"));
    loaded.call = reinterpret_cast<BowelCallFn>(resolve("BowelCall"));
    loaded.setVpnStatus = reinterpret_cast<BowelSetVPNStatusFn>(resolve("BowelSetVPNStatus"));
    loaded.setAppRules = reinterpret_cast<BowelSetAppRulesFn>(resolve("BowelSetAppRules"));
    loaded.listenTun = reinterpret_cast<BowelListenTunFn>(resolve("BowelListenTun"));
    loaded.startTunnel = reinterpret_cast<BowelStartTunnelFn>(resolve("BowelStartTunnel"));
    loaded.stopTunnel = reinterpret_cast<BowelStopTunnelFn>(resolve("BowelStopTunnel"));
    loaded.tunnelRunning = reinterpret_cast<BowelTunnelRunningFn>(resolve("BowelTunnelRunning"));
    loaded.tunnelStopping = reinterpret_cast<BowelTunnelStoppingFn>(resolve("BowelTunnelStopping"));
    loaded.tunnelStats = reinterpret_cast<BowelTunnelStatsFn>(resolve("BowelTunnelStats"));
    // BowelFree 是可选符号：Go 的 c-shared 导出默认由 libc malloc 分配，free 也能释放。
    dlerror();
    loaded.freeFn = reinterpret_cast<BowelFreeFn>(dlsym(handle, "BowelFree"));

    if (!missing.empty()) {
        dlclose(handle);
        *error = "libbowel.so is missing symbols: " + missing;
        return false;
    }

    loaded.handle = handle;
    g_api = loaded;
    OH_LOG_INFO(LOG_APP, "libbowel.so loaded");
    return true;
}

bool EnsureLibrary(napi_env env, std::string* error) {
    if (LoadBowelLibrary(error)) {
        return true;
    }
    ThrowError(env, *error);
    return false;
}

struct EmitPayload {
    std::string name;
    std::string payload;
};

/**
 * TSFN 的 JS 回调：在 ArkTS 线程上把 (name, payload) 两个字符串交给 Dart 侧。
 */
void CallJs(napi_env env, napi_value jsCallback, void* /*context*/, void* data) {
    EmitPayload* item = static_cast<EmitPayload*>(data);
    if (item == nullptr) {
        return;
    }
    if (env == nullptr || jsCallback == nullptr) {
        delete item;
        return;
    }

    napi_value argv[2] = {nullptr, nullptr};
    napi_create_string_utf8(env, item->name.c_str(), item->name.size(), &argv[0]);
    napi_create_string_utf8(env, item->payload.c_str(), item->payload.size(), &argv[1]);
    napi_value receiver = nullptr;
    napi_get_undefined(env, &receiver);

    napi_status status = napi_call_function(env, receiver, jsCallback, 2, argv, nullptr);
    if (status != napi_ok) {
        bool pending = false;
        napi_is_exception_pending(env, &pending);
        OH_LOG_WARN(LOG_APP, "emit callback failed: status=%{public}d pending=%{public}d",
                    static_cast<int>(status), pending ? 1 : 0);
    }
    delete item;
}

/**
 * 传给 Go 的 C 回调。Go 会在任意 goroutine 上调用它，因此这里只能做
 * 线程安全函数投递，不能碰任何 napi_env / napi_value。
 */
extern "C" void BowelEmitCb(const char* name, const char* payload) {
    std::lock_guard<std::mutex> lock(g_emitMutex);
    napi_threadsafe_function tsfn = g_tsfn;
    if (tsfn == nullptr) {
        return;
    }
    EmitPayload* item = new (std::nothrow) EmitPayload{
        name != nullptr ? name : "",
        payload != nullptr ? payload : ""
    };
    if (item == nullptr) {
        return;
    }
    if (napi_call_threadsafe_function(tsfn, item, napi_tsfn_nonblocking) != napi_ok) {
        delete item;
    }
}

/** 投递与释放共用锁，旧环境或旧注册的清理不能拆掉新回调。 */
void ReleaseTsfn(napi_env expectedEnv = nullptr, uintptr_t expectedGeneration = 0) {
    std::lock_guard<std::mutex> lock(g_emitMutex);
    if ((expectedEnv != nullptr && g_emitEnv != expectedEnv) ||
        (expectedGeneration != 0 && g_emitGeneration != expectedGeneration)) {
        return;
    }
    napi_threadsafe_function tsfn = g_tsfn;
    g_tsfn = nullptr;
    g_emitEnv = nullptr;
    if (tsfn != nullptr) {
        napi_release_threadsafe_function(tsfn, napi_tsfn_abort);
    }
}

void ReleaseTsfnOnEnvCleanup(void* arg) {
    ReleaseTsfn(nullptr, reinterpret_cast<uintptr_t>(arg));
}

int HexValue(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

bool ParseHex4(const std::string& text, size_t pos, uint32_t* value) {
    if (pos + 4 > text.size()) {
        return false;
    }
    uint32_t out = 0;
    for (size_t i = 0; i < 4; ++i) {
        int digit = HexValue(text[pos + i]);
        if (digit < 0) {
            return false;
        }
        out = (out << 4) | static_cast<uint32_t>(digit);
    }
    *value = out;
    return true;
}

void AppendUtf8(std::string* out, uint32_t codePoint) {
    if (codePoint <= 0x7F) {
        out->push_back(static_cast<char>(codePoint));
    } else if (codePoint <= 0x7FF) {
        out->push_back(static_cast<char>(0xC0 | (codePoint >> 6)));
        out->push_back(static_cast<char>(0x80 | (codePoint & 0x3F)));
    } else if (codePoint <= 0xFFFF) {
        out->push_back(static_cast<char>(0xE0 | (codePoint >> 12)));
        out->push_back(static_cast<char>(0x80 | ((codePoint >> 6) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | (codePoint & 0x3F)));
    } else {
        out->push_back(static_cast<char>(0xF0 | (codePoint >> 18)));
        out->push_back(static_cast<char>(0x80 | ((codePoint >> 12) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | ((codePoint >> 6) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | (codePoint & 0x3F)));
    }
}

/**
 * 从 {"__error":"..."} 中取出解码后的 error 字段。
 * 只解析这一个固定形状，解析失败时回退为整段原始 JSON，避免把错误吞掉。
 */
std::string ExtractError(const std::string& text) {
    static const char kPrefix[] = "{\"__error\":";
    const size_t prefixLength = sizeof(kPrefix) - 1;
    if (text.size() < prefixLength || text.compare(0, prefixLength, kPrefix) != 0) {
        return text;
    }

    size_t index = prefixLength;
    while (index < text.size() &&
           (text[index] == ' ' || text[index] == '\t' || text[index] == '\r' || text[index] == '\n')) {
        ++index;
    }
    if (index >= text.size() || text[index] != '"') {
        return text;
    }
    ++index;

    std::string out;
    while (index < text.size()) {
        char c = text[index++];
        if (c == '"') {
            return out;
        }
        if (c != '\\') {
            out.push_back(c);
            continue;
        }
        if (index >= text.size()) {
            break;
        }
        char escape = text[index++];
        switch (escape) {
            case '"':
            case '\\':
            case '/':
                out.push_back(escape);
                break;
            case 'b':
                out.push_back('\b');
                break;
            case 'f':
                out.push_back('\f');
                break;
            case 'n':
                out.push_back('\n');
                break;
            case 'r':
                out.push_back('\r');
                break;
            case 't':
                out.push_back('\t');
                break;
            case 'u': {
                uint32_t codePoint = 0;
                if (!ParseHex4(text, index, &codePoint)) {
                    return text;
                }
                index += 4;
                if (codePoint >= 0xD800 && codePoint <= 0xDBFF &&
                    index + 6 <= text.size() && text[index] == '\\' && text[index + 1] == 'u') {
                    uint32_t low = 0;
                    if (ParseHex4(text, index + 2, &low) && low >= 0xDC00 && low <= 0xDFFF) {
                        codePoint = 0x10000 + ((codePoint - 0xD800) << 10) + (low - 0xDC00);
                        index += 6;
                    }
                }
                AppendUtf8(&out, codePoint);
                break;
            }
            default:
                return text;
        }
    }
    return text;
}

/**
 * startBridge(dir, onEmit): number
 *
 * 只成功一次；Go 的 bridge 是进程级单例，重复注册会覆盖 Go 已持有的回调指针，
 * 因此已启动时直接返回 0。
 */
napi_value StartBridge(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    if (argc < 2) {
        ThrowTypeError(env, "startBridge(dir, onEmit) needs 2 arguments");
        return nullptr;
    }
    std::string dir;
    if (!GetStringArg(env, args[0], &dir, "dir")) {
        return nullptr;
    }
    napi_valuetype emitType = napi_undefined;
    if (napi_typeof(env, args[1], &emitType) != napi_ok || emitType != napi_function) {
        ThrowTypeError(env, "onEmit must be a function");
        return nullptr;
    }

    std::string error;
    if (!EnsureLibrary(env, &error)) {
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(g_emitMutex);
        if (g_tsfn != nullptr && g_emitEnv == env) {
            OH_LOG_INFO(LOG_APP, "startBridge: bridge already started");
            return IntResult(env, 0);
        }
    }

    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "BowelEmit", NAPI_AUTO_LENGTH, &resourceName);

    napi_threadsafe_function tsfn = nullptr;
    napi_status status = napi_create_threadsafe_function(
        env, args[1], nullptr, resourceName, 0, 1,
        nullptr, nullptr, nullptr, CallJs, &tsfn);
    if (status != napi_ok || tsfn == nullptr) {
        ThrowError(env, "napi_create_threadsafe_function failed");
        return nullptr;
    }
    uintptr_t generation;
    {
        std::lock_guard<std::mutex> lock(g_emitMutex);
        if (g_tsfn != nullptr) {
            napi_release_threadsafe_function(g_tsfn, napi_tsfn_abort);
        }
        g_tsfn = tsfn;
        g_emitEnv = env;
        generation = ++g_emitGeneration;
    }
    if (napi_add_env_cleanup_hook(env, ReleaseTsfnOnEnvCleanup,
                                 reinterpret_cast<void*>(generation)) != napi_ok) {
        ReleaseTsfn(env, generation);
        ThrowError(env, "napi_add_env_cleanup_hook failed");
        return nullptr;
    }

    char* result = g_api.start(dir.c_str(), reinterpret_cast<void*>(&BowelEmitCb));
    if (result != nullptr) {
        std::string message(result);
        FreeCString(result);
        if (!message.empty()) {
            ReleaseTsfn(env, generation);
            ThrowError(env, "BowelStart failed: " + message);
            return nullptr;
        }
    }
    OH_LOG_INFO(LOG_APP, "BowelStart ok, dir=%{public}s", dir.c_str());
    return IntResult(env, 0);
}

/**
 * callBridge(method, payload): string；{"__error":...} 抛成 JS 异常。
 *
 * 必须留在平台线程同步调用：Go 的 c-shared 导出函数在 NAPI worker
 * 线程上调用时，该线程 TLS 槽里可能是非零垃圾，Go 会把它当 g 指针，
 * 直接 SIGSEGV（鸿蒙上表现为启动/操作即闪退）。18:44 的同步版能进、
 * 19:18 改成 async work 后必崩，就是这条。
 */
napi_value CallBridge(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    if (argc < 2) {
        ThrowTypeError(env, "callBridge(method, payload) needs 2 arguments");
        return nullptr;
    }
    std::string method;
    std::string payload;
    if (!GetStringArg(env, args[0], &method, "method") ||
        !GetStringArg(env, args[1], &payload, "payload")) {
        return nullptr;
    }

    std::string error;
    if (!EnsureLibrary(env, &error)) {
        return nullptr;
    }

    char* raw = g_api.call(method.c_str(), payload.c_str());
    if (raw == nullptr) {
        napi_value empty = nullptr;
        napi_create_string_utf8(env, "", 0, &empty);
        return empty;
    }
    std::string text(raw);
    FreeCString(raw);
    if (text.compare(0, 11, "{\"__error\":") == 0) {
        ThrowError(env, ExtractError(text));
        return nullptr;
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, text.c_str(), text.size(), &out);
    return out;
}

/**
 * detachBridge(): void
 *
 * 只释放 TSFN，不 dlclose libbowel.so，也不停 Go 核心：Go 的 bridge 单例保留，
 * 重新 startBridge 时 BowelStart 会再次使用同一个 g_api.start，Go 的 Start 自身幂等。
 */
napi_value DetachBridge(napi_env env, napi_callback_info /*info*/) {
    ReleaseTsfn(env);
    OH_LOG_INFO(LOG_APP, "detachBridge: tsfn released");
    return nullptr;
}

/** setVpnStatus(status, error): void */
napi_value SetVpnStatus(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    std::string status;
    std::string error;
    if (argc >= 1 && args[0] != nullptr) {
        if (!GetStringArg(env, args[0], &status, "status")) {
            return nullptr;
        }
    }
    if (argc >= 2 && args[1] != nullptr) {
        if (!GetStringArg(env, args[1], &error, "error")) {
            return nullptr;
        }
    }
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    g_api.setVpnStatus(status.c_str(), error.c_str());
    return nullptr;
}

/** setAppRules(on): void */
napi_value SetAppRules(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    bool on = false;
    if (argc >= 1 && args[0] != nullptr) {
        if (napi_get_value_bool(env, args[0], &on) != napi_ok) {
            ThrowTypeError(env, "on must be a boolean");
            return nullptr;
        }
    }
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    g_api.setAppRules(on ? 1 : 0);
    return nullptr;
}

/** listenTun(sockPath): number（0 成功，负 errno） */
napi_value ListenTun(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    std::string sockPath;
    if (argc < 1 || !GetStringArg(env, args[0], &sockPath, "sockPath")) {
        return nullptr;
    }
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    return IntResult(env, static_cast<int32_t>(g_api.listenTun(sockPath.c_str())));
}

/**
 * startTunnel(fd, session?): number（0 已提交启动，负 errno 表示 dup 失败）
 *
 * 直接把手上的 TUN fd 交给 Go，不再走 listenTun/sendTunFd 的 abstract socket
 * 中转。平台保留 create() 返回的原 fd，Go 只接管 dup 出来的副本；两边各自
 * close 自己的描述符，避免一方关闭后另一方读到被复用的 fd。
 */
napi_value StartTunnel(napi_env env, napi_callback_info info) {
    const auto ts = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    char session[64] = {};
    if (argc > 1) {
        napi_get_value_string_utf8(env, args[1], session, sizeof(session), nullptr);
    }
    OH_LOG_INFO(LOG_APP, "ts=%{public}lld pid=%{public}d session=%{public}s startTunnel: native entry",
                static_cast<long long>(ts), getpid(), session);

    int32_t fd = -1;
    if (argc < 1 || napi_get_value_int32(env, args[0], &fd) != napi_ok) {
        ThrowTypeError(env, "fd must be an integer");
        return nullptr;
    }
    if (fd <= 2) {
        OH_LOG_ERROR(LOG_APP, "StartTunnel: invalid fd %{public}d", fd);
        return IntResult(env, -EBADF);
    }
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }

    int dupFd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (dupFd < 0) {
        dupFd = dup(fd);
    }
    if (dupFd < 0) {
        const int savedErrno = errno;
        OH_LOG_ERROR(LOG_APP, "StartTunnel: dup(%{public}d) failed: %{public}d",
                     fd, savedErrno);
        return IntResult(env, -savedErrno);
    }

    const int code = g_api.startTunnel(dupFd);
    if (code != 0) {
        close(dupFd);
        return IntResult(env, code);
    }
    OH_LOG_INFO(LOG_APP, "StartTunnel ok: fd %{public}d -> dup %{public}d", fd, dupFd);
    return IntResult(env, 0);
}

/**
 * setAppDir(dir): number（0 成功）
 *
 * 只把 appDir 告诉 Go 内核，**不启动 bridge**。:vpn 扩展跑隧道时用它：
 * `startTunnel` 只需要 appDir 去读 config.yaml，而 bridge.Start 会额外打开
 * provider store、规则集、webdav 循环和 stats.json——两份 bridge 抢同一批
 * 文件，正是「没有 UI + 流量全乱」的原因。
 */
napi_value SetAppDir(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    std::string dir;
    if (argc < 1 || !GetStringArg(env, args[0], &dir, "dir")) {
        return nullptr;
    }
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    if (g_api.setAppDir == nullptr) {
        ThrowError(env, "libbowel.so is missing BowelSetAppDir");
        return nullptr;
    }
    return IntResult(env, g_api.setAppDir(dir.c_str()));
}

/** stopTunnel(): void */
napi_value StopTunnel(napi_env env, napi_callback_info /*info*/) {
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    g_api.stopTunnel();
    return nullptr;
}

/** tunnelRunning(): boolean */
napi_value TunnelRunning(napi_env env, napi_callback_info /*info*/) {
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    return BoolResult(env, g_api.tunnelRunning() != 0);
}

/** tunnelStopping(): boolean */
napi_value TunnelStopping(napi_env env, napi_callback_info /*info*/) {
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    return BoolResult(env, g_api.tunnelStopping() != 0);
}

/** tunnelStats(): string */
napi_value TunnelStats(napi_env env, napi_callback_info /*info*/) {
    std::string loadError;
    if (!EnsureLibrary(env, &loadError)) {
        return nullptr;
    }
    char* raw = g_api.tunnelStats();
    if (raw == nullptr) {
        return StringResult(env, "");
    }
    std::string text(raw);
    FreeCString(raw);
    return StringResult(env, text);
}

/**
 * 构造 unix socket 地址。
 * 以 '@' 开头的名字走 Linux 抽象命名空间（无文件、无文件标签，可绕过文件级策略）；
 * 其余按普通路径处理。addrLen 必须精确，否则抽象名会被尾部的 0 撑长。
 */
bool BuildUnixAddr(const char* path, struct sockaddr_un* addr, socklen_t* addrLen) {
    memset(addr, 0, sizeof(*addr));
    addr->sun_family = AF_UNIX;
    const size_t len = strlen(path);
    if (len == 0 || len >= sizeof(addr->sun_path)) {
        return false;
    }
    if (path[0] == '@') {
        addr->sun_path[0] = '\0';
        memcpy(addr->sun_path + 1, path + 1, len - 1);
        *addrLen = static_cast<socklen_t>(offsetof(struct sockaddr_un, sun_path) + len);
    } else {
        memcpy(addr->sun_path, path, len);
        *addrLen = static_cast<socklen_t>(offsetof(struct sockaddr_un, sun_path) + len + 1);
    }
    return true;
}

/**
 * 非阻塞 connect + poll 限时，返回已连接的 fd，失败返回负 errno。
 *
 * 关键：调用发生在 VPN 扩展进程的 JS 线程上，长时间同步阻塞会被系统判定
 * 应用无响应（appfreeze）并杀掉扩展进程 —— 真机日志里 DfxFaultLogger 的
 * 崩溃栈就落在本函数（musl ← libentry.so ← napi ← onCreate）。因此这里
 * 单次最多阻塞 timeoutMs，重试交给 ArkTS 侧的异步循环。
 */
int ConnectUnix(const char* path, int timeoutMs) {
    struct sockaddr_un addr;
    socklen_t addrLen = 0;
    if (!BuildUnixAddr(path, &addr, &addrLen)) {
        return -EINVAL;
    }

    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0) {
        return -errno;
    }

    const int flags = fcntl(sock, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(sock, F_SETFL, flags | O_NONBLOCK);
    }

    int ret = connect(sock, reinterpret_cast<struct sockaddr*>(&addr), addrLen);
    if (ret < 0 && errno == EINPROGRESS) {
        struct pollfd pfd;
        pfd.fd = sock;
        pfd.events = POLLOUT;
        pfd.revents = 0;
        const int polled = poll(&pfd, 1, timeoutMs);
        if (polled > 0) {
            int soError = 0;
            socklen_t errorLen = sizeof(soError);
            if (getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &errorLen) == 0 && soError == 0) {
                ret = 0;
            } else {
                errno = soError != 0 ? soError : ECONNREFUSED;
                ret = -1;
            }
        } else if (polled == 0) {
            errno = ETIMEDOUT;
            ret = -1;
        }
    }

    if (ret < 0) {
        const int savedErrno = errno;
        close(sock);
        return -savedErrno;
    }

    // 恢复阻塞模式：SCM_RIGHTS 的消息必须整体发出
    if (flags >= 0) {
        fcntl(sock, F_SETFL, flags);
    }
    return sock;
}

/**
 * 把 [tunFd] 通过 SCM_RIGHTS 送到 [sockPath] 对应的 unix socket 服务端。
 * 参数：path(string), fd(number), timeoutMs(number, 可选)
 * 返回：0 成功；负数为 -errno（如 -13 EACCES、-2 ENOENT、-111 ECONNREFUSED）
 */
napi_value SendTunFd(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    char sockPath[256] = {0};
    size_t pathLen = 0;
    if (napi_get_value_string_utf8(env, args[0], sockPath, sizeof(sockPath) - 1, &pathLen) != napi_ok) {
        OH_LOG_ERROR(LOG_APP, "SendTunFd: invalid sockPath argument");
        return IntResult(env, -EINVAL);
    }

    int32_t fd = -1;
    napi_get_value_int32(env, args[1], &fd);

    int32_t timeoutMs = 2500;
    if (argc >= 3 && args[2] != nullptr) {
        napi_get_value_int32(env, args[2], &timeoutMs);
    }
    if (timeoutMs <= 0 || timeoutMs > 5000) {
        timeoutMs = 2500;
    }

    const int sock = ConnectUnix(sockPath, timeoutMs);
    if (sock < 0) {
        OH_LOG_ERROR(LOG_APP, "connect(%{public}s) failed: %{public}d", sockPath, sock);
        return IntResult(env, sock);
    }

    char dummy = 'T';
    struct iovec iov;
    iov.iov_base = &dummy;
    iov.iov_len = 1;

    char cmsgBuf[CMSG_SPACE(sizeof(int))];
    memset(cmsgBuf, 0, sizeof(cmsgBuf));

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cmsgBuf;
    msg.msg_controllen = sizeof(cmsgBuf);

    struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_level = SOL_SOCKET;
    cmsg->cmsg_type = SCM_RIGHTS;
    cmsg->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cmsg), &fd, sizeof(int));

    const ssize_t sent = sendmsg(sock, &msg, 0);
    if (sent <= 0) {
        const int savedErrno = errno;
        OH_LOG_ERROR(LOG_APP, "sendmsg(SCM_RIGHTS) failed: %{public}d", savedErrno);
        close(sock);
        return IntResult(env, -savedErrno);
    }

    OH_LOG_INFO(LOG_APP, "SendTunFd ok: fd %{public}d -> %{public}s", fd, sockPath);
    close(sock);
    return IntResult(env, 0);
}

} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"startBridge", nullptr, StartBridge, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setAppDir", nullptr, SetAppDir, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"detachBridge", nullptr, DetachBridge, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callBridge", nullptr, CallBridge, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setVpnStatus", nullptr, SetVpnStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setAppRules", nullptr, SetAppRules, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"listenTun", nullptr, ListenTun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startTunnel", nullptr, StartTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopTunnel", nullptr, StopTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tunnelRunning", nullptr, TunnelRunning, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tunnelStopping", nullptr, TunnelStopping, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"tunnelStats", nullptr, TunnelStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendTunFd", nullptr, SendTunFd, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module bowelEntryModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = ((void*)0),
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterBowelEntryModule(void) {
    napi_module_register(&bowelEntryModule);
}
