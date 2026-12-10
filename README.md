# NetBird 鸿蒙客户端（非官方移植）

面向 HarmonyOS NEXT（API 20+，arm64）的 NetBird 客户端，连接**自托管**管理服务器。
不是 NetBird 官方应用；官方云相关功能（如 netbird.io 托管默认值）未移植。

## 已实现

- 设置自托管 Management URL，并检测服务器是否支持 SSO
- 登录：SSO（PKCE，默认在应用内 ArkWeb 打开，也可转系统浏览器）或 Setup Key
- 连接 / 断开（基于 `VpnExtensionAbility` 的系统 VPN）
- 首页状态、节点（Peers）列表与详情、网络路由（Networks）开关、出口节点
- 偏好设置、多配置文件（Profile）、退出登录
- 查看 UI 与 VPN 两个进程的日志，可开 trace 级别
- 网络切换（Wi‑Fi/蜂窝）时通知引擎，路由变化时重建 TUN
- 信任的 Wi‑Fi：连上列表中的 Wi‑Fi 时自动暂停隧道，离开后自动恢复（应用需保持连接、未被划掉）
- 出口节点下的 DNS 经隧道内注入的 UDP 包转发（引擎进程被排除在 VPN 之外）

## 架构

```
ArkTS UI (EntryAbility)  ──NAPI──► libnbbridge.so ──dlopen──► libnetbird.so (Go, UI 进程)
        │ startVpnExtensionAbility                         登录、配置、Profile
        ▼
NetbirdVpnAbility (独立进程) ──NAPI──► libnbbridge.so ──► libnetbird.so (Go, VPN 进程)
        创建 TUN、protect socket                            NetBird 引擎 (RunWithoutLogin)
UI 进程通过 <filesDir>/nbipc.sock (Unix socket) 查询 VPN 进程的状态/节点/路由
```

- Go 核心直接复用上游 `client/android` 绑定包（`core/` 是 C ABI + JSON RPC 外壳）。
- `scripts/port_netbird.py` 把上游源码中 `android` 构建标签改为 `android || nbohos`，
  并把 `runtime.GOOS` 视为 `"android"`，用 `-tags nbohos` 编译。
- `overrides/` 放替换上游的文件（例如系统信息不再调用 Android 的 `getprop`）。

## 为什么需要打过补丁的 Go

标准 Go 的 `-buildmode=c-shared` 产物含 initial-exec TLS 重定位（`R_AARCH64_TLS_TPREL64`），
鸿蒙 musl 的 `dlopen` 会拒绝加载。这里使用
[go-patch](https://github.com/openharmony-command-package/go-patch) 的 Go 1.27.3 补丁
（`GOOS=openharmony`，改用 TLSDESC 等）。`build-core.sh` 会检查产物，含 TPREL 即报错。

## 构建

前置：macOS/Linux，系统已装 Go（用于自举）、Python 3、git，DevEco Studio（含 SDK 与 OHOS NDK）。

```bash
scripts/build-toolchain.sh   # 下载 go1.27.3 源码、打补丁、编译到 toolchain/go（一次性）
```

```bash
scripts/prepare-source.sh    # 拉取 netbird（版本见 scripts/versions.env）并移植到 third_party/
```

```bash
scripts/build-core.sh        # 生成 harmony/entry/libs/arm64-v8a/libnetbird.so
```

找不到 NDK 时设置 `OHOS_NDK_HOME`（指向 `.../sdk/default/openharmony/native`）。
`ALLOW_STOCK_GO=1` 只用于在没有补丁工具链时检查能否编译，产物不能装机，会被自动移走。

然后用 DevEco Studio 打开 `harmony/`：

1. **项目路径必须全是 ASCII**。hvigor 拒绝含中文的路径（如本目录 `/Volumes/硬盘/...`），
   请把 `harmony/` 复制或软链到纯英文路径再打开。
2. File → Project Structure → Signing Configs → 勾选自动签名（需华为账号）。
   签名配置会写入 `build-profile.json5`，**含明文密码，不要提交到公开仓库**。
3. 连接设备，运行 `entry`。

## 使用（自托管）

1. 设置页填写管理服务器地址，如 `https://netbird.example.com`（自定义端口照写，如 `:33073`），保存。
2. 服务器支持 SSO 就点“SSO 登录”；否则填 Setup Key（可选设备名）注册。
3. 回首页点连接，首次会弹出系统 VPN 授权。

## 已知限制 / 未在真机验证

以下内容只完成了编译，**尚未在真机上跑过**，问题请看设置页的日志：

- 补丁工具链产物在设备上的加载
- 路由变化时原地重建 VPN（失败会销毁后重建，连接会短暂中断）
- VPN 扩展进程的存活：UI 申请了 dataTransfer 长时任务并有看门狗，系统仍可能回收
- `blockedApplications` 把本应用排除出隧道，靠它避免控制面流量回环
- 只有 IPv6 未启用时不会给 `::/0` 加黑洞路由，全局出口模式下 IPv6 可能绕过隧道
- Rosenpass、允许 SSH 等偏好可以开关，但与 Android 版一样走上游逻辑，未单独验证
- 没有快速设置磁贴、开机自启、Always-on VPN
- 仅 arm64-v8a

## 目录

| 路径 | 内容 |
| --- | --- |
| `core/` | Go 导出层：C ABI、JSON RPC、VPN 引擎封装、进程间 IPC |
| `overrides/` | 覆盖上游的源文件 |
| `patches/go/` | Go 工具链补丁（来自 go-patch） |
| `scripts/` | 工具链、源码移植、核心编译脚本 |
| `harmony/` | DevEco 工程：ArkTS UI、VPN 扩展、NAPI 桥（`entry/src/main/cpp`） |
| `third_party/`, `.work/`, `toolchain/` | 生成物，可删除重建 |

## 许可

NetBird 客户端代码为 BSD-3-Clause，wireguard-go 为 MIT。本移植沿用上游许可证。
“NetBird” 为其所有者的商标。
