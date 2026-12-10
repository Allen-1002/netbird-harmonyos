//go:build android || nbohos

// 鸿蒙版系统信息：替换 Android 版 info_android.go。
// Android 版通过 exec getprop/settings 读取设备属性，鸿蒙应用沙箱里没有这些命令，
// 改为由 ArkTS 侧（@ohos.deviceInfo）在初始化时通过 SetOHOSDeviceInfo 注入。

package system

import (
	"context"
	"runtime"
	"strings"
	"sync"

	"golang.org/x/sys/unix"

	"github.com/netbirdio/netbird/version"
)

// OHOSDeviceInfo 由 ArkTS 侧注入的设备信息
type OHOSDeviceInfo struct {
	OSName       string // 例如 "HarmonyOS"
	OSVersion    string // 例如 "6.0.0"
	Model        string
	Manufacturer string
	Serial       string
	// GoOS 上报给管理端的 GoOS 字段。默认 "android"，以便管理端把本客户端当作移动端处理
	// （姿态检查、SSH 默认关闭等与官方安卓客户端一致）。
	GoOS string
}

var (
	ohosInfoMu sync.RWMutex
	ohosInfo   = OHOSDeviceInfo{OSName: "HarmonyOS", GoOS: "android"}
)

// SetOHOSDeviceInfo 设置设备信息，空字段保持默认值
func SetOHOSDeviceInfo(info OHOSDeviceInfo) {
	ohosInfoMu.Lock()
	defer ohosInfoMu.Unlock()
	if info.OSName == "" {
		info.OSName = ohosInfo.OSName
	}
	if info.GoOS == "" {
		info.GoOS = ohosInfo.GoOS
	}
	ohosInfo = info
}

func getOHOSDeviceInfo() OHOSDeviceInfo {
	ohosInfoMu.RLock()
	defer ohosInfoMu.RUnlock()
	return ohosInfo
}

// UpdateStaticInfoAsync 移动端无静态信息
func UpdateStaticInfoAsync() {}

// GetInfo retrieves and parses the system information
func GetInfo(ctx context.Context) *Info {
	di := getOHOSDeviceInfo()

	kernel := "linux"
	var kernelVersion string
	var uts unix.Utsname
	if err := unix.Uname(&uts); err == nil {
		kernel = cstr(uts.Sysname[:])
		kernelVersion = cstr(uts.Release[:])
	}

	addrs, _ := networkAddresses()

	return &Info{
		GoOS:               di.GoOS,
		Kernel:             kernel,
		Platform:           "unknown",
		OS:                 di.OSName,
		OSVersion:          di.OSVersion,
		Hostname:           extractDeviceName(ctx, "harmonyos"),
		CPUs:               runtime.NumCPU(),
		NetbirdVersion:     version.NetbirdVersion(),
		UIVersion:          extractUIVersion(ctx),
		KernelVersion:      kernelVersion,
		NetworkAddresses:   addrs,
		SystemSerialNumber: di.Serial,
		SystemProductName:  di.Model,
		SystemManufacturer: di.Manufacturer,
	}
}

func checkFileAndProcess(_ context.Context, _ []string) ([]File, error) {
	return []File{}, nil
}

func extractUIVersion(ctx context.Context) string {
	v, ok := ctx.Value(UiVersionCtxKey).(string)
	if !ok {
		return ""
	}
	return v
}

func cstr(b []byte) string {
	if i := strings.IndexByte(string(b), 0); i >= 0 {
		return string(b[:i])
	}
	return string(b)
}
