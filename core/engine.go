package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	log "github.com/sirupsen/logrus"

	"github.com/netbirdio/netbird/client/android"
	"github.com/netbirdio/netbird/client/iface/wgbackend"
	"golang.org/x/sys/unix"
)

// engine 运行在 VpnExtensionAbility 进程中，持有 netbird 引擎（android.Client）。
type engine struct {
	mu        sync.Mutex
	client    *android.Client
	running   bool
	lastError string
	startedAt time.Time

	connState atomic.Int32
	address   atomic.Value // string
	ipc       *ipcServer

	processProtected atomic.Bool
}

type startArgs struct {
	// 底层网络的 DNS 服务器（由 ArkTS 从 @ohos.net.connection 读取），用作 netbird DNS 的上游
	DNS      []string          `json:"dns"`
	Env      map[string]string `json:"env"`
	LogLevel string            `json:"logLevel"`
}

func (a *app) vpnEngine() (*engine, error) {
	if err := a.requireInit(); err != nil {
		return nil, err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.role != roleVPN {
		return nil, errors.New("engine is only available in the VPN extension process")
	}
	if a.engine == nil {
		e := &engine{}
		e.address.Store("")
		e.client = android.NewClient(99, a.deviceName, a.uiVersion, &tunAdapter{e: e}, ifaceDiscover{}, &netChangeListener{})
		e.client.SetConnectionListener(&connListener{e: e})
		a.engine = e
		srv, err := startIPCServer(a.filesDir)
		if err != nil {
			log.Errorf("ipc server: %v", err)
		} else {
			e.ipc = srv
		}
	}
	return a.engine, nil
}

func (a *app) start(args startArgs) (any, error) {
	e, err := a.vpnEngine()
	if err != nil {
		return nil, err
	}
	cfgPath, err := a.activeConfigPath()
	if err != nil {
		return nil, err
	}
	statePath, err := a.activeStatePath()
	if err != nil {
		return nil, err
	}
	setLogLevel(args.LogLevel)

	e.mu.Lock()
	if e.running {
		e.mu.Unlock()
		return map[string]any{"alreadyRunning": true}, nil
	}
	e.running = true
	e.lastError = ""
	e.startedAt = time.Now()
	e.mu.Unlock()

	dns := newDNSList(args.DNS)
	env := android.NewEnvList()
	for k, v := range args.Env {
		env.Put(k, v)
	}
	files := platformFiles{cfg: cfgPath, state: statePath, cache: a.cacheDir}

	go func() {
		log.Infof("starting netbird engine, config=%s", cfgPath)
		err := e.client.RunWithoutLogin(files, dns, dnsReadyListener{}, env)
		e.mu.Lock()
		e.running = false
		if err != nil {
			e.lastError = err.Error()
		}
		e.mu.Unlock()
		e.connState.Store(int32(android.ClientStateDisconnected))
		msg := ""
		if err != nil {
			msg = err.Error()
			log.Errorf("engine stopped with error: %v", err)
		} else {
			log.Infof("engine stopped")
		}
		emitEvent("engineStopped", map[string]string{"error": msg})
	}()
	return map[string]any{"started": true}, nil
}

func (a *app) stop() (any, error) {
	a.mu.Lock()
	e := a.engine
	a.mu.Unlock()
	if e == nil {
		return nil, nil
	}
	e.client.Stop()
	return nil, nil
}

// ---------------------------------------------------------------- 状态查询（本进程或经 IPC）

type statusView struct {
	VPNProcess    bool   `json:"vpnProcess"` // 结果来自 VPN 扩展进程（false 表示扩展进程不存在）
	Running       bool   `json:"running"`
	Status        string `json:"status"`    // netbird 运行状态：Idle / Connecting / Connected / NeedsLogin / LoginFailed / SessionExpired
	ConnState     string `json:"connState"` // disconnected / connecting / connected / disconnecting / no_network
	Address       string `json:"address"`   // 本机 netbird IP
	LastError     string `json:"lastError"` // 引擎退出原因
	ConnectedPeer int    `json:"peersConnected"`
	TotalPeers    int    `json:"peersTotal"`
	UptimeSec     int64  `json:"uptimeSec"`
	SessionExpiry int64  `json:"sessionExpiresAt"`
}

var connStateNames = map[int32]string{
	int32(android.ClientStateDisconnected):  "disconnected",
	int32(android.ClientStateConnected):     "connected",
	int32(android.ClientStateConnecting):    "connecting",
	int32(android.ClientStateDisconnecting): "disconnecting",
	int32(android.ClientStateNoNetwork):     "no_network",
}

func (e *engine) status() statusView {
	e.mu.Lock()
	v := statusView{VPNProcess: true, Running: e.running, LastError: e.lastError}
	if e.running {
		v.UptimeSec = int64(time.Since(e.startedAt).Seconds())
	}
	e.mu.Unlock()
	v.Status = e.client.Status()
	v.ConnState = connStateNames[e.connState.Load()]
	if s, _ := e.address.Load().(string); s != "" {
		v.Address = s
	}
	v.SessionExpiry = e.client.SessionExpiresAtUnix()
	peers := e.client.PeersList()
	v.TotalPeers = peers.Size()
	for i := 0; i < peers.Size(); i++ {
		if peers.Get(i).ConnStatus == android.ConnStatusConnected {
			v.ConnectedPeer++
		}
	}
	return v
}

type peerView struct {
	IP                     string   `json:"ip"`
	IPv6                   string   `json:"ipv6"`
	FQDN                   string   `json:"fqdn"`
	Status                 string   `json:"status"`
	PubKey                 string   `json:"pubKey"`
	Latency                string   `json:"latency"`
	LatencyMs              int64    `json:"latencyMs"`
	BytesRx                int64    `json:"bytesRx"`
	BytesTx                int64    `json:"bytesTx"`
	ConnStatusUpdate       string   `json:"connStatusUpdate"`
	Relayed                bool     `json:"relayed"`
	RosenpassEnabled       bool     `json:"rosenpassEnabled"`
	LastHandshake          string   `json:"lastHandshake"`
	LocalCandidateType     string   `json:"localCandidateType"`
	RemoteCandidateType    string   `json:"remoteCandidateType"`
	LocalCandidateEndpoint string   `json:"localCandidateEndpoint"`
	RemoteCandidateEndpt   string   `json:"remoteCandidateEndpoint"`
	Routes                 []string `json:"routes"`
}

func connStatusName(s int) string {
	switch s {
	case android.ConnStatusConnected:
		return "connected"
	case android.ConnStatusConnecting:
		return "connecting"
	default:
		return "idle"
	}
}

func (e *engine) peers() []peerView {
	arr := e.client.PeersList()
	out := make([]peerView, 0, arr.Size())
	for i := 0; i < arr.Size(); i++ {
		p := arr.Get(i)
		pv := peerView{
			IP: p.IP, IPv6: p.IPv6, FQDN: p.FQDN, Status: connStatusName(p.ConnStatus),
			PubKey: p.PubKey, Latency: p.Latency, LatencyMs: p.LatencyMs,
			BytesRx: p.BytesRx, BytesTx: p.BytesTx, ConnStatusUpdate: p.ConnStatusUpdate,
			Relayed: p.Relayed, RosenpassEnabled: p.RosenpassEnabled,
			LastHandshake:          p.LastWireguardHandshake,
			LocalCandidateType:     p.LocalIceCandidateType,
			RemoteCandidateType:    p.RemoteIceCandidateType,
			LocalCandidateEndpoint: p.LocalIceCandidateEndpoint,
			RemoteCandidateEndpt:   p.RemoteIceCandidateEndpoint,
			Routes:                 []string{},
		}
		r := p.GetPeerRoutes()
		for j := 0; j < r.Size(); j++ {
			if s, err := r.Get(j); err == nil {
				pv.Routes = append(pv.Routes, s)
			}
		}
		out = append(out, pv)
	}
	return out
}

type domainView struct {
	Address     string   `json:"address"`
	ResolvedIPs []string `json:"resolvedIps"`
}

type networkView struct {
	Name       string       `json:"name"`
	Network    string       `json:"network"`
	Peer       string       `json:"peer"`
	Status     string       `json:"status"`
	IsSelected bool         `json:"selected"`
	IsExitNode bool         `json:"exitNode"`
	Domains    []domainView `json:"domains"`
}

func (e *engine) networks() []networkView {
	arr := e.client.Networks()
	out := []networkView{}
	if arr == nil {
		return out
	}
	for i := 0; i < arr.Size(); i++ {
		n := arr.Get(i)
		nv := networkView{
			Name: n.Name, Network: n.Network, Peer: n.Peer, Status: n.Status,
			IsSelected: n.IsSelected,
			IsExitNode: strings.HasPrefix(n.Network, "0.0.0.0/0") || n.Network == "::/0",
			Domains:    []domainView{},
		}
		ds := n.GetNetworkDomains()
		for j := 0; j < ds.Size(); j++ {
			d, err := ds.Get(j)
			if err != nil {
				continue
			}
			dv := domainView{Address: d.Address, ResolvedIPs: []string{}}
			ips := d.GetResolvedIPs()
			for k := 0; k < ips.Size(); k++ {
				if ip, err := ips.Get(k); err == nil {
					dv.ResolvedIPs = append(dv.ResolvedIPs, ip)
				}
			}
			nv.Domains = append(nv.Domains, dv)
		}
		out = append(out, nv)
	}
	return out
}

// setExitNode makes id the only selected exit node; an empty id clears it. The
// other exit nodes are deselected before the new one is selected so 0.0.0.0/0
// never stays pinned to the previous peer.
func (e *engine) setExitNode(id string) error {
	for _, n := range e.networks() {
		if !n.IsExitNode || !n.IsSelected || n.Name == id {
			continue
		}
		if err := e.client.DeselectRoute(n.Name); err != nil {
			return fmt.Errorf("deselect exit node %s: %w", n.Name, err)
		}
	}
	if id == "" {
		log.Infof("exit node cleared")
		return nil
	}
	log.Infof("exit node set to %s", id)
	return e.client.SelectRoute(id)
}

func newDNSList(servers []string) *android.DNSList {
	dns := &android.DNSList{}
	for _, d := range servers {
		d = strings.TrimSpace(d)
		if d == "" {
			continue
		}
		if err := dns.Add(d); err != nil {
			log.Warnf("skip host dns %q: %v", d, err)
		}
	}
	return dns
}

// ---------------------------------------------------------------- 平台适配

type platformFiles struct{ cfg, state, cache string }

func (p platformFiles) ConfigurationFilePath() string { return p.cfg }
func (p platformFiles) StateFilePath() string         { return p.state }
func (p platformFiles) CacheDir() string              { return p.cache }

// tunAdapter：引擎需要创建/重建 TUN 时，请求 ArkTS 侧用 VpnConnection.create() 建立虚拟网卡并返回 fd
type tunAdapter struct{ e *engine }

type tunConfig struct {
	Address       string `json:"address"`   // 例如 100.64.0.5/16
	AddressV6     string `json:"addressV6"` // 可能为空
	MTU           int    `json:"mtu"`
	DNS           string `json:"dns"`           // netbird 内置 DNS 的虚拟 IP，可能为空
	SearchDomains string `json:"searchDomains"` // 以 ; 分隔
	Routes        string `json:"routes"`        // 以 ; 分隔的 CIDR
}

func (t *tunAdapter) ConfigureInterface(address string, addressV6 string, mtu int, dns string, searchDomains string, routes string) (int, error) {
	cfg := tunConfig{address, addressV6, mtu, dns, searchDomains, routes}
	log.Infof("configure tun: addr=%s addr6=%s mtu=%d dns=%s routes=%s", address, addressV6, mtu, dns, routes)
	if host, _, ok := strings.Cut(address, "/"); ok {
		t.e.address.Store(host)
	} else {
		t.e.address.Store(address)
	}
	reply, err := hostRequest("configureInterface", cfg, 60*time.Second)
	if err != nil {
		return -1, err
	}
	var r struct {
		FD int `json:"fd"`
	}
	if err := json.Unmarshal([]byte(reply), &r); err != nil {
		return -1, fmt.Errorf("bad configureInterface reply %q: %w", reply, err)
	}
	if r.FD < 0 {
		return -1, errors.New("host failed to create tun")
	}
	wgbackend.SetOHOSTunMTU(mtu)
	return dupHostFD(r.FD)
}

// dupHostFD gives Go its own copy of a fd the ArkTS side keeps owning (it closes the
// original in VpnConnection.destroy). Without it both sides close the same number,
// and the second close can hit an unrelated socket that reused it.
func dupHostFD(fd int) (int, error) {
	nfd, err := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		return -1, fmt.Errorf("dup tun fd %d: %w", fd, err)
	}
	return nfd, nil
}

func (t *tunAdapter) UpdateAddr(address string) error {
	log.Infof("tun address update requested: %s", address)
	return nil
}

// ProtectSocket 让 netbird 自己的 socket 绕过 VPN。
// 鸿蒙上首选的做法是 VpnConfig.blockedApplications 排除本应用 + protectProcessNet()；
// 这两者生效后无需逐个 socket 保护。逐 socket 保护作为兜底，失败也放行（与安卓客户端一致）。
func (t *tunAdapter) ProtectSocket(fd int32) bool {
	if t.e.processProtected.Load() {
		return true
	}
	if _, err := hostRequest("protectSocket", map[string]int32{"fd": fd}, 3*time.Second); err != nil {
		log.Debugf("protect socket %d: %v", fd, err)
	}
	return true
}

// ifaceDiscover 枚举本机网卡供 ICE 收集候选地址，格式与安卓客户端一致
type ifaceDiscover struct{}

// isOverlayIface reports the HarmonyOS VPN interface (vpn-tun), which must not
// yield ICE candidates: traffic to them would loop back into the overlay.
func isOverlayIface(name string) bool {
	return strings.HasPrefix(name, "vpn-") || strings.HasPrefix(name, "tun")
}

func (ifaceDiscover) IFaces() (string, error) {
	ifs, err := net.Interfaces()
	if err != nil {
		return "", err
	}
	var sb strings.Builder
	for _, nif := range ifs {
		if isOverlayIface(nif.Name) {
			continue
		}
		up := nif.Flags&net.FlagUp != 0
		mc := nif.Flags&net.FlagMulticast != 0
		lo := nif.Flags&net.FlagLoopback != 0
		p2p := nif.Flags&net.FlagPointToPoint != 0
		addrs, err := nif.Addrs()
		if err != nil {
			continue
		}
		var cidrs []string
		for _, a := range addrs {
			if ipn, ok := a.(*net.IPNet); ok {
				ones, _ := ipn.Mask.Size()
				cidrs = append(cidrs, fmt.Sprintf("%s/%d", ipn.IP.String(), ones))
			}
		}
		if len(cidrs) == 0 {
			continue
		}
		fmt.Fprintf(&sb, "%s %d %d %t %t %t %t %t |%s\n", nif.Name, nif.Index, nif.MTU, up, mc, lo, p2p, mc, strings.Join(cidrs, " "))
	}
	return sb.String(), nil
}

// netChangeListener：路由变化时通知 ArkTS 以新路由重建 TUN（随后调用 renewTun）
type netChangeListener struct{}

func (netChangeListener) OnNetworkChanged(routes string) {
	log.Infof("routes changed: %s", routes)
	emitEvent("routesChanged", map[string]string{"routes": routes})
}
func (netChangeListener) SetInterfaceIP(string)   {}
func (netChangeListener) SetInterfaceIPv6(string) {}

type dnsReadyListener struct{}

func (dnsReadyListener) OnReady() { emitEvent("dnsReady", nil) }

type connListener struct{ e *engine }

func (l *connListener) OnStateChanged(state int) {
	l.e.connState.Store(int32(state))
	emitEvent("connState", map[string]string{"state": connStateNames[int32(state)]})
}
func (l *connListener) OnConnected()     {}
func (l *connListener) OnDisconnected()  {}
func (l *connListener) OnConnecting()    {}
func (l *connListener) OnDisconnecting() {}
func (l *connListener) OnAddressChanged(fqdn, addr string) {
	if addr != "" {
		l.e.address.Store(addr)
	}
}
func (l *connListener) OnPeersListChanged(n int) {
	emitEvent("peersChanged", map[string]int{"count": n})
}
