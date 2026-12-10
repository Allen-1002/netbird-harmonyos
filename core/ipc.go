package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"

	log "github.com/sirupsen/logrus"
)

// 鸿蒙的 UIAbility 与 VpnExtensionAbility 运行在两个进程中，各有一份 Go 运行时。
// 引擎只存在于 VPN 进程，UI 通过应用沙箱内的 Unix 域套接字查询状态、节点、网络路由，
// 以及选择/取消路由。协议：每个连接一行 JSON 请求，一行 JSON 回复。

const ipcSocketName = "nbipc.sock"

// 允许经 IPC 调用的方法（只读查询 + 路由选择 + 停止）
var ipcAllowed = map[string]bool{
	"status":        true,
	"peers":         true,
	"networks":      true,
	"selectRoute":   true,
	"deselectRoute": true,
	"setExitNode":   true,
	"stop":          true,
}

type ipcRequest struct {
	Method string          `json:"method"`
	Args   json.RawMessage `json:"args"`
}

type ipcServer struct {
	ln   net.Listener
	path string
}

func ipcPath(filesDir string) string {
	return filepath.Join(filesDir, ipcSocketName)
}

func startIPCServer(filesDir string) (*ipcServer, error) {
	path := ipcPath(filesDir)
	_ = os.Remove(path)
	ln, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	_ = os.Chmod(path, 0o600)
	s := &ipcServer{ln: ln, path: path}
	go s.serve()
	log.Infof("ipc server listening on %s", path)
	return s, nil
}

func (s *ipcServer) serve() {
	for {
		c, err := s.ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			log.Warnf("ipc accept: %v", err)
			time.Sleep(200 * time.Millisecond)
			continue
		}
		go s.handle(c)
	}
}

func (s *ipcServer) handle(c net.Conn) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(30 * time.Second))
	line, err := bufio.NewReader(c).ReadBytes('\n')
	if err != nil {
		return
	}
	var req ipcRequest
	var out string
	if err := json.Unmarshal(line, &req); err != nil {
		out = toJSON(callResult{Error: "bad request"})
	} else if !ipcAllowed[req.Method] {
		out = toJSON(callResult{Error: "method not allowed over ipc: " + req.Method})
	} else {
		out = callJSON(req.Method, string(req.Args))
	}
	_, _ = c.Write(append([]byte(out), '\n'))
}

func (s *ipcServer) close() {
	_ = s.ln.Close()
	_ = os.Remove(s.path)
}

// ipcCall 由 UI 进程调用：把方法转发到 VPN 进程。VPN 未运行时返回 errVPNNotRunning。
var errVPNNotRunning = errors.New("vpn extension is not running")

func ipcCall(filesDir, method string, args json.RawMessage, timeout time.Duration) (json.RawMessage, error) {
	c, err := net.DialTimeout("unix", ipcPath(filesDir), 2*time.Second)
	if err != nil {
		return nil, errVPNNotRunning
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(timeout))
	if len(args) == 0 {
		args = json.RawMessage("{}")
	}
	b, _ := json.Marshal(ipcRequest{Method: method, Args: args})
	if _, err := c.Write(append(b, '\n')); err != nil {
		return nil, errVPNNotRunning
	}
	line, err := bufio.NewReader(c).ReadBytes('\n')
	if err != nil {
		return nil, fmt.Errorf("ipc %s: %w", method, err)
	}
	var res struct {
		OK     bool            `json:"ok"`
		Result json.RawMessage `json:"result"`
		Error  string          `json:"error"`
	}
	if err := json.Unmarshal(line, &res); err != nil {
		return nil, fmt.Errorf("ipc %s: bad reply", method)
	}
	if !res.OK {
		return nil, errors.New(res.Error)
	}
	return res.Result, nil
}
