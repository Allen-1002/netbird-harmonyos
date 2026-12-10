// Package main 是 netbird 鸿蒙客户端的 Go 核心，以 c-shared 形式编译为 libnetbird.so。
//
// 对外只暴露 4 个 C 函数，其余全部是 JSON-RPC 风格的方法调用：
//
//	NbSetEmitter(fn)              注册 Go -> 宿主 的回调（事件与请求）
//	NbCall(method, argsJSON)      宿主 -> Go 的调用，返回 {"ok":bool,"result":...,"error":"..."}
//	NbReply(id, resultJSON, err)  宿主回复 Go 发出的请求
//	NbFree(ptr)                   释放 NbCall 返回的字符串
package main

/*
#include <stdlib.h>
#include "bridge.h"
*/
import "C"

import (
	"encoding/json"
	"fmt"
	"runtime/debug"
	"unsafe"

	log "github.com/sirupsen/logrus"
)

func main() {}

//export NbSetEmitter
func NbSetEmitter(fn C.nb_emit_fn) {
	C.nb_store_emitter(fn)
}

//export NbCall
func NbCall(method *C.char, args *C.char) *C.char {
	m := C.GoString(method)
	a := ""
	if args != nil {
		a = C.GoString(args)
	}
	return C.CString(callJSON(m, a))
}

//export NbReply
func NbReply(id C.int64_t, result *C.char, isError C.int) {
	data := ""
	if result != nil {
		data = C.GoString(result)
	}
	deliverReply(int64(id), data, isError != 0)
}

//export NbFree
func NbFree(p *C.char) {
	C.free(unsafe.Pointer(p))
}

type callResult struct {
	OK     bool   `json:"ok"`
	Result any    `json:"result,omitempty"`
	Error  string `json:"error,omitempty"`
}

func callJSON(method, args string) (out string) {
	defer func() {
		if r := recover(); r != nil {
			log.Errorf("panic in %s: %v\n%s", method, r, debug.Stack())
			out = toJSON(callResult{Error: fmt.Sprintf("panic: %v", r)})
		}
	}()
	if args == "" {
		args = "{}"
	}
	res, err := dispatch(method, json.RawMessage(args))
	if err != nil {
		return toJSON(callResult{Error: err.Error()})
	}
	return toJSON(callResult{OK: true, Result: res})
}
