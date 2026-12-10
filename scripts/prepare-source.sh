#!/usr/bin/env bash
# 准备可在鸿蒙上编译的 netbird 源码树：
#   1. 拉取固定版本的 netbird（默认与 netbirdio/android-client 子模块一致的提交）
#   2. 对 netbird 以及含 Android 专用代码的依赖做源码移植（scripts/port_netbird.py）
#   3. 把 core/（鸿蒙 C 导出层）注入到 netbird/client/ohos
# 产物：third_party/netbird（构建入口 ./client/ohos）
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=versions.env
. "$ROOT/scripts/versions.env"

WORK="$ROOT/.work"
TP="$ROOT/third_party"
SRC="$WORK/netbird-src"
mkdir -p "$WORK" "$TP"

# 1. netbird 源码
if [ ! -d "$SRC/.git" ]; then
  git clone --filter=blob:none https://github.com/netbirdio/netbird.git "$SRC"
fi
git -C "$SRC" fetch --quiet origin "$NETBIRD_COMMIT" 2>/dev/null || git -C "$SRC" fetch --quiet origin
git -C "$SRC" checkout --quiet --force "$NETBIRD_COMMIT"
echo "netbird @ $(git -C "$SRC" rev-parse --short HEAD)"

# 版本号：最近的发布 tag（失败就用提交号）
NB_VERSION="$(git -C "$SRC" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null | sed 's/^v//')" || true
[ -n "$NB_VERSION" ] || NB_VERSION="dev-$(git -C "$SRC" rev-parse --short HEAD)"
echo "$NB_VERSION" > "$WORK/netbird-version"

# 2. 移植 netbird 本体
python3 "$ROOT/scripts/port_netbird.py" --src "$SRC" --dst "$TP/netbird" --overrides "$ROOT/overrides/netbird"

# 依赖模块：从 netbird 的 go.mod 读出版本，下载后移植
cd "$TP/netbird"
# 注意：wlynxg/anet 不移植——它只是绕过 Android 11 的 netlink 限制且依赖 NDK 头文件，
# 鸿蒙上 OHOS Go 运行时的 net.Interfaces 走 libc getifaddrs，用通用 Linux 实现即可。
PORT_DEPS=(github.com/netbirdio/wireguard-go github.com/pkg/sftp)
for mod in "${PORT_DEPS[@]}"; do
  ver="$(go list -m -f '{{.Version}}' "$mod")"
  dir="$(go mod download -json "$mod@$ver" | python3 -c 'import json,sys;print(json.load(sys.stdin)["Dir"])')"
  name="$(echo "$mod" | tr '/' '_')"
  python3 "$ROOT/scripts/port_netbird.py" --src "$dir" --dst "$TP/deps/$name"
  go mod edit -replace "$mod=../deps/$name"
done

# 3. 注入鸿蒙核心
mkdir -p "$TP/netbird/client/ohos"
cp "$ROOT"/core/*.go "$ROOT"/core/*.c "$ROOT"/core/*.h "$TP/netbird/client/ohos/" 2>/dev/null || true
# x509 根证书兜底（系统证书目录不可读时使用 Mozilla 根证书）
go get golang.org/x/crypto/x509roots/fallback@"$X509ROOTS_VERSION" >/dev/null 2>&1 || \
  go get golang.org/x/crypto/x509roots/fallback
go mod tidy -e >/dev/null 2>&1 || true
echo "source ready: $TP/netbird (version $NB_VERSION)"
