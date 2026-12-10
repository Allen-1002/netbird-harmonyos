package main

/*
#include <stdlib.h>
#include "bridge.h"
*/
import "C"

import (
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	log "github.com/sirupsen/logrus"
)

// errNoHost 表示宿主（ArkTS）尚未注册回调
var errNoHost = errors.New("host emitter not registered")

type hostReply struct {
	data  string
	isErr bool
}

var (
	reqSeq  atomic.Int64
	pending sync.Map // int64 -> chan hostReply
)

func emitRaw(id int64, method string, payload string) error {
	cm := C.CString(method)
	cp := C.CString(payload)
	defer C.free(unsafe.Pointer(cm))
	defer C.free(unsafe.Pointer(cp))
	if C.nb_invoke_emitter(C.int64_t(id), cm, cp) != 0 {
		return errNoHost
	}
	return nil
}

func toJSON(v any) string {
	if v == nil {
		return "{}"
	}
	if s, ok := v.(string); ok {
		return s
	}
	b, err := json.Marshal(v)
	if err != nil {
		return "{}"
	}
	return string(b)
}

// emitEvent 向宿主发送一个不需要回复的事件
func emitEvent(method string, payload any) {
	if err := emitRaw(0, method, toJSON(payload)); err != nil {
		log.Debugf("emit %s: %v", method, err)
	}
}

// hostRequest 向宿主发送请求并阻塞等待回复（宿主调用 NbReply）。
// 不能在宿主 JS 线程同步调用进来的调用栈中使用，否则只能等到超时。
func hostRequest(method string, payload any, timeout time.Duration) (string, error) {
	id := reqSeq.Add(1)
	ch := make(chan hostReply, 1)
	pending.Store(id, ch)
	defer pending.Delete(id)

	if err := emitRaw(id, method, toJSON(payload)); err != nil {
		return "", err
	}

	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case r := <-ch:
		if r.isErr {
			return "", fmt.Errorf("%s: %s", method, r.data)
		}
		return r.data, nil
	case <-timer.C:
		return "", fmt.Errorf("%s: host did not reply within %s", method, timeout)
	}
}

func deliverReply(id int64, data string, isErr bool) {
	v, ok := pending.Load(id)
	if !ok {
		log.Debugf("reply for unknown request %d", id)
		return
	}
	select {
	case v.(chan hostReply) <- hostReply{data: data, isErr: isErr}:
	default:
	}
}
