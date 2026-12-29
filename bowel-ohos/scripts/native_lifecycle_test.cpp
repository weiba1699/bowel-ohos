#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <future>
#include <iostream>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <vector>

using namespace std::chrono_literals;
using napi_env = void*;
using napi_value = void*;
using napi_callback_info = void*;
enum napi_status { napi_ok, napi_closing };
enum napi_valuetype { napi_undefined, napi_function };
enum { napi_tsfn_nonblocking, napi_tsfn_abort };
#define NAPI_AUTO_LENGTH static_cast<size_t>(-1)
#define LOG_APP 0
#define OH_LOG_INFO(...) ((void)0)
#define OH_LOG_WARN(...) ((void)0)

struct MockTsfn {
    std::atomic<bool> dead{false};
    bool closing = false;
    int releases = 0;
    int calls = 0;
};
using napi_threadsafe_function = MockTsfn*;
struct Cleanup { napi_env env; void (*callback)(void*); void* arg; };
std::vector<std::unique_ptr<MockTsfn>> handles;
std::vector<Cleanup> cleanups;
std::atomic<int> deadCalls{0};
bool failHook = false;
bool failStart = false;
bool threw = false;

std::mutex gateMutex;
std::condition_variable gateCv;
bool allocationPaused = false;
bool allowAllocation = false;
thread_local bool pauseAllocation = false;
void* operator new(std::size_t size, const std::nothrow_t&) noexcept {
    if (pauseAllocation) {
        pauseAllocation = false;
        std::unique_lock<std::mutex> lock(gateMutex);
        allocationPaused = true;
        gateCv.notify_all();
        gateCv.wait(lock, [] { return allowAllocation; });
    }
    return std::malloc(size);
}
void operator delete(void* ptr, const std::nothrow_t&) noexcept { std::free(ptr); }

napi_status napi_create_string_utf8(napi_env, const char*, size_t, napi_value* out) {
    *out = reinterpret_cast<void*>(1); return napi_ok;
}
napi_status napi_get_undefined(napi_env, napi_value* out) { *out = nullptr; return napi_ok; }
napi_status napi_call_function(napi_env, napi_value, napi_value, size_t, napi_value*, napi_value*) { return napi_ok; }
napi_status napi_is_exception_pending(napi_env, bool* out) { *out = false; return napi_ok; }
napi_status napi_get_cb_info(napi_env, napi_callback_info, size_t*, napi_value* args, void*, void*) {
    args[0] = reinterpret_cast<void*>(1); args[1] = reinterpret_cast<void*>(2); return napi_ok;
}
napi_status napi_typeof(napi_env, napi_value, napi_valuetype* type) { *type = napi_function; return napi_ok; }
using JsCall = void (*)(napi_env, napi_value, void*, void*);
JsCall deliver = nullptr;
napi_status napi_create_threadsafe_function(napi_env, napi_value, napi_value, napi_value,
    size_t, size_t, void*, void*, void*, JsCall callback, napi_threadsafe_function* out) {
    handles.emplace_back(std::make_unique<MockTsfn>());
    *out = handles.back().get(); deliver = callback; return napi_ok;
}
napi_status napi_call_threadsafe_function(MockTsfn* handle, void* data, int) {
    if (handle->dead.load()) { ++deadCalls; return napi_closing; }
    ++handle->calls;
    if (handle->closing) return napi_closing;
    deliver(nullptr, nullptr, nullptr, data);
    return napi_ok;
}
napi_status napi_release_threadsafe_function(MockTsfn* handle, int) {
    ++handle->releases; handle->dead.store(true); return napi_ok;
}
napi_status napi_add_env_cleanup_hook(napi_env env, void (*fn)(void*), void* arg) {
    if (failHook) return napi_closing;
    cleanups.push_back({env, fn, arg}); return napi_ok;
}
void ThrowError(napi_env, const std::string&) { threw = true; }
void ThrowTypeError(napi_env, const char*) { threw = true; }
napi_value IntResult(napi_env, int32_t) { return reinterpret_cast<void*>(1); }
bool GetStringArg(napi_env, napi_value, std::string* out, const char*) { *out = "/virtual/bowel"; return true; }
bool EnsureLibrary(napi_env, std::string*) { return true; }
void FreeCString(char* value) { std::free(value); }
char* mockStart(const char*, void*) {
    if (!failStart) return nullptr;
    char* text = static_cast<char*>(std::malloc(7)); std::memcpy(text, "failed", 7); return text;
}
struct { char* (*start)(const char*, void*) = mockStart; } g_api;

// PRODUCTION_LIFECYCLE

int failures = 0;
void check(bool condition, const char* name) {
    std::cout << (condition ? "PASS " : "FAIL ") << name << '\n';
    if (!condition) ++failures;
}
void cleanupAll() {
    for (const auto& cleanup : cleanups) cleanup.callback(cleanup.arg);
    cleanups.clear();
}
int main() {
    napi_env a = reinterpret_cast<void*>(11);
    napi_env b = reinterpret_cast<void*>(22);
    StartBridge(a, nullptr);
    MockTsfn* first = handles.back().get();
    Cleanup oldCleanup = cleanups.back();
    DetachBridge(a, nullptr);
    DetachBridge(a, nullptr);
    check(first->releases == 1, "repeated detach releases the callback once");
    StartBridge(b, nullptr);
    MockTsfn* replacement = handles.back().get();
    oldCleanup.callback(oldCleanup.arg);
    check(!replacement->dead, "old environment cleanup preserves the replacement callback");
    DetachBridge(a, nullptr);
    check(!replacement->dead, "old environment detach preserves the replacement callback");
    DetachBridge(b, nullptr);
    cleanupAll();

    StartBridge(a, nullptr);
    MockTsfn* racing = handles.back().get();
    std::thread emitter([] {
        pauseAllocation = true;
        BowelEmitCb("tick", "{}");
    });
    {
        std::unique_lock<std::mutex> lock(gateMutex);
        if (!gateCv.wait_for(lock, 2s, [] { return allocationPaused; })) return 2;
    }
    auto detached = std::async(std::launch::async, [a] { DetachBridge(a, nullptr); });
    detached.wait_for(100ms);
    {
        std::lock_guard<std::mutex> lock(gateMutex);
        allowAllocation = true;
    }
    gateCv.notify_all();
    emitter.join();
    detached.get();
    check(deadCalls == 0, "concurrent detach cannot free a callback before its in-flight enqueue");
    check(racing->releases == 1, "concurrent detach releases exactly once");
    cleanupAll();

    StartBridge(a, nullptr);
    MockTsfn* closing = handles.back().get();
    closing->closing = true;
    BowelEmitCb("job", "{}");
    check(closing->calls == 1, "a closing queue is contained by the production callback");
    DetachBridge(a, nullptr);
    cleanupAll();

    failStart = true; threw = false;
    StartBridge(a, nullptr);
    check(threw && handles.back()->releases == 1, "failed bridge startup releases its registration");
    failStart = false;
    StartBridge(b, nullptr);
    replacement = handles.back().get();
    cleanupAll();
    check(replacement->releases == 1, "failed startup cleanup cannot double-release a replacement");

    failHook = true; threw = false;
    StartBridge(a, nullptr);
    check(threw && handles.back()->releases == 1, "missing environment cleanup hook fails without leaking callback");
    failHook = false;
    DetachBridge(a, nullptr);
    std::cout << "TOTAL failures=" << failures << '\n';
    return failures ? 1 : 0;
}
