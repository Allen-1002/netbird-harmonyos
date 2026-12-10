// netbird 鸿蒙核心的 C ABI（由 NAPI 桥 libnbbridge.so 通过 dlopen 使用）
#ifndef NETBIRD_OHOS_BRIDGE_H
#define NETBIRD_OHOS_BRIDGE_H
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Go -> 宿主 的回调。
//   id == 0 : 事件，不需要回复
//   id  > 0 : 请求，宿主处理完后必须调用 NbReply(id, result, isError)
// 回调可能在任意线程上被调用；字符串仅在回调期间有效，需要自行复制。
typedef void (*nb_emit_fn)(int64_t id, const char* method, const char* payload);

void nb_store_emitter(nb_emit_fn fn);
int nb_invoke_emitter(int64_t id, const char* method, const char* payload);

#ifdef __cplusplus
}
#endif
#endif
