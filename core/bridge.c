#include "bridge.h"
#include <stdatomic.h>
#include <stddef.h>

static _Atomic(nb_emit_fn) g_emitter; // 静态存储，零初始化

void nb_store_emitter(nb_emit_fn fn) {
    atomic_store(&g_emitter, fn);
}

int nb_invoke_emitter(int64_t id, const char* method, const char* payload) {
    nb_emit_fn fn = atomic_load(&g_emitter);
    if (fn == NULL) {
        return -1;
    }
    fn(id, method, payload);
    return 0;
}
