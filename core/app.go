package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"

	log "github.com/sirupsen/logrus"

	"github.com/netbirdio/netbird/client/android"
	"github.com/netbirdio/netbird/client/internal/auth"
	"github.com/netbirdio/netbird/client/internal/profilemanager"
	nbnet "github.com/netbirdio/netbird/client/net"
	"github.com/netbirdio/netbird/client/system"
	"github.com/netbirdio/netbird/version"

	// 系统证书目录不可读时，使用内置的 Mozilla 根证书
	_ "golang.org/x/crypto/x509roots/fallback"
)

const (
	roleUI  = "ui"
	roleVPN = "vpn"
)

// app 保存进程级状态。UIAbility 与 VpnExtensionAbility 运行在不同进程，
// 各自加载一份 libnetbird.so，因此各有一个 app 实例。
type app struct {
	mu sync.Mutex

	inited     bool
	role       string
	filesDir   string
	cacheDir   string
	deviceName string
	uiVersion  string
	pm         *android.ProfileManager

	loginMu     sync.Mutex
	loginCancel context.CancelFunc

	engine *engine // 仅 VPN 进程
}

var theApp = &app{}

type initArgs struct {
	Role         string `json:"role"`
	FilesDir     string `json:"filesDir"`
	CacheDir     string `json:"cacheDir"`
	DeviceName   string `json:"deviceName"`
	UIVersion    string `json:"uiVersion"`
	OSName       string `json:"osName"`
	OSVersion    string `json:"osVersion"`
	Model        string `json:"model"`
	Manufacturer string `json:"manufacturer"`
	Serial       string `json:"serial"`
	LogLevel     string `json:"logLevel"`
}

func (a *app) init(args initArgs) (any, error) {
	a.mu.Lock()
	defer a.mu.Unlock()

	if args.FilesDir == "" || args.CacheDir == "" {
		return nil, errors.New("filesDir and cacheDir are required")
	}
	if args.Role != roleUI && args.Role != roleVPN {
		return nil, fmt.Errorf("unknown role %q", args.Role)
	}

	if !a.inited {
		_ = os.MkdirAll(args.FilesDir, 0o700)
		_ = os.MkdirAll(args.CacheDir, 0o700)
		tmp := filepath.Join(args.CacheDir, "tmp")
		_ = os.MkdirAll(tmp, 0o700)
		_ = os.Setenv("HOME", args.FilesDir)
		_ = os.Setenv("TMPDIR", tmp)
		_ = os.Setenv("XDG_CONFIG_HOME", filepath.Join(args.FilesDir, ".config"))
		_ = os.Setenv("XDG_CACHE_HOME", args.CacheDir)
		// 账户开启“懒连接”时，节点要等有流量或对端唤醒才建连：点连接后要十几秒才陆续上线，
		// 唤醒过程中 WireGuard 握手还会反复超时（选中出口节点后全部流量都卡在这里）。
		// 手机上节点少，直接全部常连，与 netbird 的 NB_LAZY_CONN 本地覆盖一致。
		if os.Getenv("NB_LAZY_CONN") == "" {
			_ = os.Setenv("NB_LAZY_CONN", "off")
		}

		setupLogging(args.FilesDir, args.Role)
		a.pm = android.NewProfileManager(args.FilesDir)
		a.inited = true
	}

	a.role = args.Role
	if args.Role == roleUI {
		// 移动端构建里 netbird 的每个 socket 都要经过 protect 回调，未设置时直接拨号失败。
		// UI 进程只做登录/查询，本应用已通过 VpnConfig.blockedApplications 排除出隧道，放行即可。
		// VPN 进程由 android.NewClient 设置真正的回调。
		nbnet.SetAndroidProtectSocketFn(func(int32) bool { return true })
	}
	a.filesDir = args.FilesDir
	a.cacheDir = args.CacheDir
	a.deviceName = args.DeviceName
	a.uiVersion = args.UIVersion
	setLogLevel(args.LogLevel)

	system.SetOHOSDeviceInfo(system.OHOSDeviceInfo{
		OSName:       args.OSName,
		OSVersion:    args.OSVersion,
		Model:        args.Model,
		Manufacturer: args.Manufacturer,
		Serial:       args.Serial,
	})

	log.Infof("netbird core %s initialised, role=%s files=%s", version.NetbirdVersion(), args.Role, args.FilesDir)
	return map[string]any{"version": version.NetbirdVersion()}, nil
}

func (a *app) requireInit() error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.inited {
		return errors.New("core not initialised: call init first")
	}
	return nil
}

func (a *app) activeConfigPath() (string, error) {
	if err := a.requireInit(); err != nil {
		return "", err
	}
	return a.pm.GetActiveConfigPath()
}

func (a *app) activeStatePath() (string, error) {
	if err := a.requireInit(); err != nil {
		return "", err
	}
	return a.pm.GetActiveStateFilePath()
}

// ---------------------------------------------------------------- 日志

type cappedFile struct {
	mu   sync.Mutex
	path string
	f    *os.File
	size int64
	max  int64
}

func (c *cappedFile) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.f == nil {
		return len(p), nil
	}
	if c.size+int64(len(p)) > c.max {
		_ = c.f.Close()
		_ = os.Rename(c.path, c.path+".1")
		f, err := os.OpenFile(c.path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
		if err != nil {
			c.f = nil
			return len(p), nil
		}
		c.f = f
		c.size = 0
	}
	n, err := c.f.Write(p)
	c.size += int64(n)
	return n, err
}

func logFilePath(filesDir, role string) string {
	return filepath.Join(filesDir, "logs", "netbird-"+role+".log")
}

func setupLogging(filesDir, role string) {
	dir := filepath.Join(filesDir, "logs")
	_ = os.MkdirAll(dir, 0o700)
	path := logFilePath(filesDir, role)
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		log.Warnf("open log file: %v", err)
		return
	}
	var size int64
	if st, err := f.Stat(); err == nil {
		size = st.Size()
	}
	cf := &cappedFile{path: path, f: f, size: size, max: 4 << 20}
	// 标准错误会被 OHOS Go 运行时镜像到 HiLog（tag "Go"）
	log.SetOutput(io.MultiWriter(os.Stderr, cf))
	// 诊断：wireguard-go 的日志写 os.Stdout，接到日志文件里
	if os.Getenv("NB_WG_DEBUG") == "true" {
		if r, w, err := os.Pipe(); err == nil {
			os.Stdout = w
			go func() { _, _ = io.Copy(cf, r) }()
		}
	}
}

func setLogLevel(level string) {
	switch strings.ToLower(level) {
	case "trace":
		log.SetLevel(log.TraceLevel)
	case "debug":
		log.SetLevel(log.DebugLevel)
	case "warn":
		log.SetLevel(log.WarnLevel)
	case "", "info":
		log.SetLevel(log.InfoLevel)
	}
}

func (a *app) readLogs(maxBytes int64) (any, error) {
	if err := a.requireInit(); err != nil {
		return nil, err
	}
	if maxBytes <= 0 {
		maxBytes = 256 << 10
	}
	out := map[string]string{}
	for _, role := range []string{roleUI, roleVPN} {
		out[role] = tailFile(logFilePath(a.filesDir, role), maxBytes)
	}
	return out, nil
}

func tailFile(path string, maxBytes int64) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return ""
	}
	off := st.Size() - maxBytes
	if off < 0 {
		off = 0
	}
	buf := make([]byte, st.Size()-off)
	_, _ = f.ReadAt(buf, off)
	return string(buf)
}

// ---------------------------------------------------------------- 服务器 / 偏好设置

type configView struct {
	ManagementURL string          `json:"managementUrl"`
	AdminURL      string          `json:"adminUrl"`
	HasPSK        bool            `json:"hasPreSharedKey"`
	Prefs         preferencesView `json:"preferences"`
	ConfigPath    string          `json:"configPath"`
	Registered    bool            `json:"registered"`
}

type preferencesView struct {
	RosenpassEnabled     bool `json:"rosenpassEnabled"`
	RosenpassPermissive  bool `json:"rosenpassPermissive"`
	DisableClientRoutes  bool `json:"disableClientRoutes"`
	DisableServerRoutes  bool `json:"disableServerRoutes"`
	DisableDNS           bool `json:"disableDns"`
	DisableFirewall      bool `json:"disableFirewall"`
	BlockInbound         bool `json:"blockInbound"`
	DisableIPv6          bool `json:"disableIpv6"`
	ServerSSHAllowed     bool `json:"serverSshAllowed"`
	ForceRelay           bool `json:"forceRelay"`
	LazyConnectionNotice bool `json:"-"`
}

func (a *app) getConfig() (any, error) {
	cfgPath, err := a.activeConfigPath()
	if err != nil {
		return nil, err
	}
	p := android.NewPreferences(cfgPath)
	v := configView{ConfigPath: cfgPath}
	v.ManagementURL, _ = p.GetManagementURL()
	v.AdminURL, _ = p.GetAdminURL()
	v.HasPSK, _ = p.HasPreSharedKey()
	v.Prefs.RosenpassEnabled, _ = p.GetRosenpassEnabled()
	v.Prefs.RosenpassPermissive, _ = p.GetRosenpassPermissive()
	v.Prefs.DisableClientRoutes, _ = p.GetDisableClientRoutes()
	v.Prefs.DisableServerRoutes, _ = p.GetDisableServerRoutes()
	v.Prefs.DisableDNS, _ = p.GetDisableDNS()
	v.Prefs.DisableFirewall, _ = p.GetDisableFirewall()
	v.Prefs.BlockInbound, _ = p.GetBlockInbound()
	v.Prefs.DisableIPv6, _ = p.GetDisableIPv6()
	v.Prefs.ServerSSHAllowed, _ = p.GetServerSSHAllowed()
	v.Prefs.ForceRelay, _ = p.GetForceRelay()

	if cfg, err := profilemanager.GetExistingConfig(cfgPath); err == nil {
		v.Registered = cfg.PrivateKey != ""
	}
	return v, nil
}

type setPrefsArgs struct {
	RosenpassEnabled    *bool   `json:"rosenpassEnabled"`
	RosenpassPermissive *bool   `json:"rosenpassPermissive"`
	DisableClientRoutes *bool   `json:"disableClientRoutes"`
	DisableServerRoutes *bool   `json:"disableServerRoutes"`
	DisableDNS          *bool   `json:"disableDns"`
	DisableFirewall     *bool   `json:"disableFirewall"`
	BlockInbound        *bool   `json:"blockInbound"`
	DisableIPv6         *bool   `json:"disableIpv6"`
	ServerSSHAllowed    *bool   `json:"serverSshAllowed"`
	PreSharedKey        *string `json:"preSharedKey"`
}

func (a *app) setPreferences(args setPrefsArgs) (any, error) {
	cfgPath, err := a.activeConfigPath()
	if err != nil {
		return nil, err
	}
	p := android.NewPreferences(cfgPath)
	if args.RosenpassEnabled != nil {
		p.SetRosenpassEnabled(*args.RosenpassEnabled)
	}
	if args.RosenpassPermissive != nil {
		p.SetRosenpassPermissive(*args.RosenpassPermissive)
	}
	if args.DisableClientRoutes != nil {
		p.SetDisableClientRoutes(*args.DisableClientRoutes)
	}
	if args.DisableServerRoutes != nil {
		p.SetDisableServerRoutes(*args.DisableServerRoutes)
	}
	if args.DisableDNS != nil {
		p.SetDisableDNS(*args.DisableDNS)
	}
	if args.DisableFirewall != nil {
		p.SetDisableFirewall(*args.DisableFirewall)
	}
	if args.BlockInbound != nil {
		p.SetBlockInbound(*args.BlockInbound)
	}
	if args.DisableIPv6 != nil {
		p.SetDisableIPv6(*args.DisableIPv6)
	}
	if args.ServerSSHAllowed != nil {
		p.SetServerSSHAllowed(*args.ServerSSHAllowed)
	}
	if args.PreSharedKey != nil {
		p.SetPreSharedKey(*args.PreSharedKey)
	}
	if err := p.Commit(); err != nil {
		return nil, err
	}
	return a.getConfig()
}

// setServer 保存管理服务器地址并检测是否支持 SSO（自托管服务器通常为 https://netbird.example.com）
func (a *app) setServer(mgmURL string) (any, error) {
	cfgPath, err := a.activeConfigPath()
	if err != nil {
		return nil, err
	}
	mgmURL = strings.TrimSpace(mgmURL)
	if mgmURL == "" {
		return nil, errors.New("management URL is empty")
	}
	au, err := android.NewAuth(cfgPath, mgmURL, nil)
	if err != nil {
		return nil, err
	}
	res := make(chan error, 1)
	var sso bool
	au.SaveConfigIfSSOSupported(&ssoListener{
		onSuccess: func(s bool) { sso = s; res <- nil },
		onError:   func(e error) { res <- e },
	})
	if err := <-res; err != nil {
		return nil, err
	}
	return map[string]any{"ssoSupported": sso}, nil
}

// isLoginRequired 联系管理服务器判断当前配置是否需要交互式登录
func (a *app) isLoginRequired() (any, error) {
	cfgPath, err := a.activeConfigPath()
	if err != nil {
		return nil, err
	}
	cfg, err := profilemanager.UpdateOrCreateConfig(profilemanager.ConfigInput{ConfigPath: cfgPath})
	if err != nil {
		return nil, err
	}
	ctx := context.Background()
	ac, err := auth.NewAuth(ctx, cfg.PrivateKey, cfg.ManagementURL, cfg)
	if err != nil {
		return nil, err
	}
	defer ac.Close()
	need, err := ac.IsLoginRequired(ctx)
	if err != nil {
		return nil, err
	}
	return map[string]any{"required": need}, nil
}

func (a *app) loginSetupKey(setupKey, deviceName string) (any, error) {
	cfgPath, err := a.activeConfigPath()
	if err != nil {
		return nil, err
	}
	if deviceName == "" {
		deviceName = a.deviceName
	}
	au, err := android.NewAuth(cfgPath, "", nil)
	if err != nil {
		return nil, err
	}
	res := make(chan error, 1)
	au.LoginWithSetupKeyAndSaveConfig(&errListener{res: res}, strings.TrimSpace(setupKey), deviceName)
	if err := <-res; err != nil {
		return nil, err
	}
	return map[string]any{"loggedIn": true}, nil
}

// loginSSO 运行交互式 SSO 登录：通过 openUrl 事件让 UI 打开浏览器，阻塞直到登录完成或取消
func (a *app) loginSSO() (any, error) {
	cfgPath, err := a.activeConfigPath()
	if err != nil {
		return nil, err
	}
	cfg, err := profilemanager.UpdateOrCreateConfig(profilemanager.ConfigInput{ConfigPath: cfgPath})
	if err != nil {
		return nil, err
	}

	ctx, cancel := context.WithCancel(context.WithValue(context.Background(), system.DeviceNameCtxKey, a.deviceName))
	a.loginMu.Lock()
	if a.loginCancel != nil {
		a.loginCancel()
	}
	a.loginCancel = cancel
	a.loginMu.Unlock()
	defer func() {
		a.loginMu.Lock()
		a.loginCancel = nil
		a.loginMu.Unlock()
		cancel()
	}()

	au := android.NewAuthWithConfig(ctx, cfg, cfgPath)
	res := make(chan error, 1)
	au.Login(&errListener{res: res}, &urlOpener{}, false)
	select {
	case err := <-res:
		if err != nil {
			return nil, err
		}
	case <-ctx.Done():
		return nil, errors.New("login cancelled")
	}
	return map[string]any{"loggedIn": true}, nil
}

func (a *app) cancelLogin() {
	a.loginMu.Lock()
	defer a.loginMu.Unlock()
	if a.loginCancel != nil {
		a.loginCancel()
	}
}

func (a *app) logout() (any, error) {
	if err := a.requireInit(); err != nil {
		return nil, err
	}
	p, err := a.pm.GetActiveProfile()
	if err != nil {
		return nil, err
	}
	return nil, a.pm.LogoutProfile(p.ID)
}

// ---------------------------------------------------------------- 配置文件（多账号）

type profileView struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Email    string `json:"email"`
	IsActive bool   `json:"isActive"`
}

func (a *app) listProfiles() (any, error) {
	if err := a.requireInit(); err != nil {
		return nil, err
	}
	arr, err := a.pm.ListProfiles()
	if err != nil {
		return nil, err
	}
	out := make([]profileView, 0, arr.Length())
	for i := 0; i < arr.Length(); i++ {
		p := arr.Get(i)
		out = append(out, profileView{ID: p.ID, Name: p.Name, Email: p.Email, IsActive: p.IsActive})
	}
	return out, nil
}

type profileArgs struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

func (a *app) profileOp(op string, args profileArgs) (any, error) {
	if err := a.requireInit(); err != nil {
		return nil, err
	}
	var err error
	switch op {
	case "add":
		err = a.pm.AddProfile(args.Name)
	case "switch":
		err = a.pm.SwitchProfile(args.ID)
	case "rename":
		err = a.pm.RenameProfile(args.ID, args.Name)
	case "remove":
		err = a.pm.RemoveProfile(args.ID)
	default:
		err = fmt.Errorf("unknown profile op %q", op)
	}
	if err != nil {
		return nil, err
	}
	return a.listProfiles()
}

// ---------------------------------------------------------------- 监听器适配

type ssoListener struct {
	onSuccess func(bool)
	onError   func(error)
}

func (l *ssoListener) OnSuccess(b bool)  { l.onSuccess(b) }
func (l *ssoListener) OnError(err error) { l.onError(err) }

type errListener struct{ res chan error }

func (l *errListener) OnSuccess()        { l.res <- nil }
func (l *errListener) OnError(err error) { l.res <- err }

// urlOpener 把 SSO 登录地址交给 UI（事件 openUrl），由 UI 用系统浏览器打开
type urlOpener struct{}

func (urlOpener) Open(url string, userCode string) {
	log.Infof("SSO login url ready (user code %q)", userCode)
	emitEvent("openUrl", map[string]string{"url": url, "userCode": userCode})
}

func (urlOpener) OnLoginSuccess() {
	emitEvent("loginSuccess", nil)
}

func decode[T any](raw json.RawMessage) (T, error) {
	var v T
	if len(raw) == 0 {
		return v, nil
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		return v, fmt.Errorf("invalid arguments: %w", err)
	}
	return v, nil
}
