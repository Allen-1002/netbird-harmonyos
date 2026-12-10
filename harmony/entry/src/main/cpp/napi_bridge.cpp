// NetBird 鸿蒙客户端 NAPI 桥 (libnbbridge.so)
//
// 职责很薄：
//   1. dlopen Go 核心 libnetbird.so，取出 NbSetEmitter / NbCall / NbReply / NbFree
//   2. 把 ArkTS 的调用转成 NbCall(method, argsJSON)，同步或在工作线程异步执行
//   3. 把 Go 发出的事件/请求（任意线程）通过线程安全函数投递到 ArkTS 主线程
//
// ArkTS 接口见 types/libnbbridge/index.d.ts
#include "napi/native_api.h"
#include <hilog/log.h>
#include <dlfcn.h>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <mutex>
#include <string>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x4E42  // "NB"
#define LOG_TAG "nbbridge"

extern "C" {
typedef void (*nb_emit_fn)(int64_t id, const char *method, const char *payload);
typedef void (*fn_set_emitter)(nb_emit_fn);
typedef char *(*fn_call)(char *method, char *args);
typedef void (*fn_reply)(int64_t id, char *result, int isError);
typedef void (*fn_free)(char *);
}

namespace {

std::mutex g_loadMu;
bool g_loaded = false;
std::string g_loadError;
fn_set_emitter p_setEmitter = nullptr;
fn_call p_call = nullptr;
fn_reply p_reply = nullptr;
fn_free p_free = nullptr;

std::atomic<napi_threadsafe_function> g_tsfn{nullptr};

bool EnsureCore() {
    std::lock_guard<std::mutex> lk(g_loadMu);
    if (g_loaded) {
        return true;
    }
    // 不能在链接期依赖 libnetbird.so：加载失败时整个 NAPI 模块都会注册失败，
    // 用 dlopen 能把具体的 loader 错误报给 UI。
    void *h = dlopen("libnetbird.so", RTLD_NOW | RTLD_GLOBAL);
    if (h == nullptr) {
        const char *e = dlerror();
        g_loadError = e ? e : "dlopen libnetbird.so failed";
        OH_LOG_ERROR(LOG_APP, "dlopen libnetbird.so failed: %{public}s", g_loadError.c_str());
        return false;
    }
    p_setEmitter = reinterpret_cast<fn_set_emitter>(dlsym(h, "NbSetEmitter"));
    p_call = reinterpret_cast<fn_call>(dlsym(h, "NbCall"));
    p_reply = reinterpret_cast<fn_reply>(dlsym(h, "NbReply"));
    p_free = reinterpret_cast<fn_free>(dlsym(h, "NbFree"));
    if (!p_setEmitter || !p_call || !p_reply || !p_free) {
        g_loadError = "libnetbird.so is missing exported symbols";
        OH_LOG_ERROR(LOG_APP, "%{public}s", g_loadError.c_str());
        return false;
    }
    g_loaded = true;
    g_loadError.clear();
    OH_LOG_INFO(LOG_APP, "Go core loaded");
    return true;
}

std::string GetString(napi_env env, napi_value v) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, v, nullptr, 0, &len) != napi_ok) {
        return "";
    }
    std::string s(len, '\0');
    napi_get_value_string_utf8(env, v, s.data(), len + 1, &len);
    return s;
}

napi_value MakeString(napi_env env, const std::string &s) {
    napi_value v;
    napi_create_string_utf8(env, s.c_str(), s.size(), &v);
    return v;
}

std::string ErrorJSON(const std::string &msg) {
    std::string esc;
    for (char c : msg) {
        if (c == '"' || c == '\\') {
            esc.push_back('\\');
        }
        if (c == '\n') {
            esc += "\\n";
            continue;
        }
        esc.push_back(c);
    }
    return "{\"ok\":false,\"error\":\"" + esc + "\"}";
}

std::string DoCall(const std::string &method, const std::string &args) {
    if (!EnsureCore()) {
        return ErrorJSON("core not loaded: " + g_loadError);
    }
    char *res = p_call(const_cast<char *>(method.c_str()), const_cast<char *>(args.c_str()));
    if (res == nullptr) {
        return ErrorJSON("null result");
    }
    std::string out(res);
    p_free(res);
    return out;
}

// ---------------------------------------------------------------- Go -> ArkTS

struct EmitData {
    int64_t id;
    std::string method;
    std::string payload;
};

void CallJs(napi_env env, napi_value jsCb, void * /*context*/, void *data) {
    auto *d = static_cast<EmitData *>(data);
    if (env != nullptr && jsCb != nullptr) {
        napi_value argv[3];
        napi_create_int64(env, d->id, &argv[0]);
        argv[1] = MakeString(env, d->method);
        argv[2] = MakeString(env, d->payload);
        napi_value undefined;
        napi_get_undefined(env, &undefined);
        napi_call_function(env, undefined, jsCb, 3, argv, nullptr);
    }
    delete d;
}

void Emitter(int64_t id, const char *method, const char *payload) {
    napi_threadsafe_function tsfn = g_tsfn.load();
    if (tsfn == nullptr) {
        // 没有处理者：请求直接以错误回复，避免 Go 侧空等
        if (id > 0 && p_reply) {
            p_reply(id, const_cast<char *>("no handler registered"), 1);
        }
        return;
    }
    auto *d = new EmitData{id, method ? method : "", payload ? payload : ""};
    if (napi_call_threadsafe_function(tsfn, d, napi_tsfn_nonblocking) != napi_ok) {
        delete d;
        if (id > 0 && p_reply) {
            p_reply(id, const_cast<char *>("failed to queue to js thread"), 1);
        }
    }
}

// ---------------------------------------------------------------- 导出给 ArkTS 的函数

// loadCore(): string  —— 返回空串表示成功，否则为错误信息
napi_value LoadCore(napi_env env, napi_callback_info) {
    return MakeString(env, EnsureCore() ? "" : g_loadError);
}

// call(method, argsJSON): string（同步，只用于很快返回的方法）
napi_value Call(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    std::string method = argc > 0 ? GetString(env, argv[0]) : "";
    std::string args = argc > 1 ? GetString(env, argv[1]) : "{}";
    return MakeString(env, DoCall(method, args));
}

struct AsyncCall {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string method;
    std::string args;
    std::string result;
};

void AsyncExecute(napi_env, void *data) {
    auto *c = static_cast<AsyncCall *>(data);
    c->result = DoCall(c->method, c->args);
}

void AsyncComplete(napi_env env, napi_status, void *data) {
    auto *c = static_cast<AsyncCall *>(data);
    napi_resolve_deferred(env, c->deferred, MakeString(env, c->result));
    napi_delete_async_work(env, c->work);
    delete c;
}

// callAsync(method, argsJSON): Promise<string>（在工作线程执行，可阻塞）
napi_value CallAsync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    auto *c = new AsyncCall();
    c->method = argc > 0 ? GetString(env, argv[0]) : "";
    c->args = argc > 1 ? GetString(env, argv[1]) : "{}";
    napi_value promise;
    napi_create_promise(env, &c->deferred, &promise);
    napi_value name = MakeString(env, "nbCallAsync");
    napi_create_async_work(env, nullptr, name, AsyncExecute, AsyncComplete, c, &c->work);
    napi_queue_async_work_with_qos(env, c->work, napi_qos_user_initiated);
    return promise;
}

// setHandler(cb: (id: number, method: string, payload: string) => void): string
napi_value SetHandler(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (!EnsureCore()) {
        return MakeString(env, g_loadError);
    }
    napi_threadsafe_function old = g_tsfn.exchange(nullptr);
    if (old != nullptr) {
        napi_release_threadsafe_function(old, napi_tsfn_release);
    }
    napi_value name = MakeString(env, "nbEmitter");
    napi_threadsafe_function tsfn = nullptr;
    napi_status st = napi_create_threadsafe_function(env, argv[0], nullptr, name, 0, 1, nullptr, nullptr,
                                                     nullptr, CallJs, &tsfn);
    if (st != napi_ok) {
        return MakeString(env, "create threadsafe function failed");
    }
    // 不让这个回调阻止事件循环退出
    napi_unref_threadsafe_function(env, tsfn);
    g_tsfn.store(tsfn);
    p_setEmitter(Emitter);
    return MakeString(env, "");
}

// reply(id, resultJSON, isError)
napi_value Reply(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (!EnsureCore() || argc < 2) {
        return nullptr;
    }
    int64_t id = 0;
    napi_get_value_int64(env, argv[0], &id);
    std::string result = GetString(env, argv[1]);
    bool isErr = false;
    if (argc > 2) {
        napi_get_value_bool(env, argv[2], &isErr);
    }
    p_reply(id, const_cast<char *>(result.c_str()), isErr ? 1 : 0);
    return nullptr;
}

} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"loadCore", nullptr, LoadCore, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"call", nullptr, Call, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callAsync", nullptr, CallAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setHandler", nullptr, SetHandler, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"reply", nullptr, Reply, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "nbbridge",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterNbBridgeModule(void) {
    napi_module_register(&g_module);
}
