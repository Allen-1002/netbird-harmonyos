package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"time"

	log "github.com/sirupsen/logrus"

	"github.com/netbirdio/netbird/client/iface/wgbackend"

	"github.com/netbirdio/netbird/version"
)

// dispatch 把宿主的方法调用分发到具体实现。
//
// 通用（两个进程都可用）：
//
//	init, version, getConfig, setPreferences, setServer, isLoginRequired,
//	loginSetupKey, loginSSO, cancelLogin, logout,
//	listProfiles, addProfile, switchProfile, renameProfile, removeProfile, readLogs
//
// 引擎（VPN 进程本地执行；UI 进程经 IPC 转发到 VPN 进程）：
//
//	status, peers, networks, selectRoute, deselectRoute, stop
//
// 仅 VPN 进程：
//
//	start, renewTun, tunSettings, setProcessProtected,
//	setNetworkAvailable, notifyNetworkChange, updateHostDNS
func dispatch(method string, raw json.RawMessage) (any, error) {
	a := theApp
	switch method {
	case "init":
		args, err := decode[initArgs](raw)
		if err != nil {
			return nil, err
		}
		return a.init(args)
	case "version":
		return version.NetbirdVersion(), nil
	case "hostLog":
		args, err := decode[hostLogArgs](raw)
		if err != nil {
			return nil, err
		}
		args.write()
		return nil, nil

	case "getConfig":
		return a.getConfig()
	case "setPreferences":
		args, err := decode[setPrefsArgs](raw)
		if err != nil {
			return nil, err
		}
		return a.setPreferences(args)
	case "setServer":
		args, err := decode[struct {
			URL string `json:"url"`
		}](raw)
		if err != nil {
			return nil, err
		}
		return a.setServer(args.URL)
	case "isLoginRequired":
		return a.isLoginRequired()
	case "loginSetupKey":
		args, err := decode[struct {
			SetupKey   string `json:"setupKey"`
			DeviceName string `json:"deviceName"`
		}](raw)
		if err != nil {
			return nil, err
		}
		return a.loginSetupKey(args.SetupKey, args.DeviceName)
	case "loginSSO":
		return a.loginSSO()
	case "cancelLogin":
		a.cancelLogin()
		return nil, nil
	case "logout":
		return a.logout()

	case "listProfiles":
		return a.listProfiles()
	case "addProfile", "switchProfile", "renameProfile", "removeProfile":
		args, err := decode[profileArgs](raw)
		if err != nil {
			return nil, err
		}
		op := map[string]string{"addProfile": "add", "switchProfile": "switch", "renameProfile": "rename", "removeProfile": "remove"}[method]
		return a.profileOp(op, args)

	case "readLogs":
		args, err := decode[struct {
			MaxBytes int64 `json:"maxBytes"`
		}](raw)
		if err != nil {
			return nil, err
		}
		return a.readLogs(args.MaxBytes)
	}

	// 引擎相关方法
	if a.isUIRole() && ipcAllowed[method] {
		return a.forwardToVPN(method, raw)
	}

	switch method {
	case "start":
		args, err := decode[startArgs](raw)
		if err != nil {
			return nil, err
		}
		return a.start(args)
	case "stop":
		return a.stop()
	case "status":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		return e.status(), nil
	case "peers":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		return e.peers(), nil
	case "networks":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		return e.networks(), nil
	case "selectRoute", "deselectRoute":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		args, err := decode[struct {
			ID string `json:"id"`
		}](raw)
		if err != nil {
			return nil, err
		}
		if method == "selectRoute" {
			return nil, e.client.SelectRoute(args.ID)
		}
		return nil, e.client.DeselectRoute(args.ID)
	case "setExitNode":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		args, err := decode[struct {
			ID string `json:"id"`
		}](raw)
		if err != nil {
			return nil, err
		}
		return nil, e.setExitNode(args.ID)
	case "renewTun":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		args, err := decode[struct {
			FD int `json:"fd"`
		}](raw)
		if err != nil {
			return nil, err
		}
		log.Infof("renew tun with host fd %d", args.FD)
		fd, err := dupHostFD(args.FD)
		if err != nil {
			return nil, err
		}
		return nil, e.client.RenewTun(fd)
	case "releaseTun":
		wgbackend.ReleaseOHOSTuns()
		log.Infof("released tun fds before recreating the VPN")
		return nil, nil
	case "tunSettings":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		ts, err := e.client.GetTunSettings()
		if err != nil {
			return nil, err
		}
		log.Infof("tun settings: routes=%s searchDomains=%s", ts.Routes, ts.SearchDomains)
		return map[string]string{"routes": ts.Routes, "searchDomains": ts.SearchDomains}, nil
	case "setProcessProtected":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		args, err := decode[struct {
			Protected bool `json:"protected"`
		}](raw)
		if err != nil {
			return nil, err
		}
		e.processProtected.Store(args.Protected)
		return nil, nil
	case "setNetworkAvailable":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		args, err := decode[struct {
			Available bool `json:"available"`
		}](raw)
		if err != nil {
			return nil, err
		}
		e.client.SetNetworkAvailable(args.Available)
		return nil, nil
	case "notifyNetworkChange":
		e, err := a.vpnEngine()
		if err != nil {
			return nil, err
		}
		e.client.NotifyNetworkChange()
		return nil, nil
	case "updateHostDNS":
		return nil, a.updateHostDNS(raw)
	}
	return nil, fmt.Errorf("unknown method %q", method)
}

func (a *app) isUIRole() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.role == roleUI
}

// forwardToVPN 在 UI 进程中把引擎相关调用转发给 VPN 进程
func (a *app) forwardToVPN(method string, raw json.RawMessage) (any, error) {
	a.mu.Lock()
	filesDir := a.filesDir
	a.mu.Unlock()
	res, err := ipcCall(filesDir, method, raw, 20*time.Second)
	if errors.Is(err, errVPNNotRunning) {
		switch method {
		case "status":
			return statusView{Running: false, Status: "Idle", ConnState: "disconnected"}, nil
		case "peers", "networks":
			return []any{}, nil
		case "stop":
			return nil, nil
		}
	}
	if err != nil {
		return nil, err
	}
	return res, nil
}

func (a *app) updateHostDNS(raw json.RawMessage) error {
	e, err := a.vpnEngine()
	if err != nil {
		return err
	}
	args, err := decode[struct {
		DNS []string `json:"dns"`
	}](raw)
	if err != nil {
		return err
	}
	list := newDNSList(args.DNS)
	if err := e.client.OnUpdatedHostDNS(list); err != nil {
		log.Debugf("update host dns: %v", err)
		return err
	}
	return nil
}

type hostLogArgs struct {
	Level string `json:"level"`
	Msg   string `json:"msg"`
}

// write mirrors an ArkTS log line into the core log file, which (unlike hilog)
// can be pulled from the device and shows both sides of a VPN event in order.
func (h hostLogArgs) write() {
	switch h.Level {
	case "error":
		log.Errorf("[arkts] %s", h.Msg)
	case "warn":
		log.Warnf("[arkts] %s", h.Msg)
	default:
		log.Infof("[arkts] %s", h.Msg)
	}
}
