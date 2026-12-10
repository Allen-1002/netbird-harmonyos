#!/usr/bin/env bash
# 编译 Go 核心 libnetbird.so（arm64）并放进鸿蒙工程 harmony/entry/libs/arm64-v8a/
#
# 依赖：
#   - toolchain/go：打了 OHOS 补丁的 Go 1.27.3（scripts/build-toolchain.sh 生成）
#   - DevEco Studio 自带的 OpenHarmony native SDK（OHOS_NDK_HOME，默认自动探测）
#   - third_party/netbird：scripts/prepare-source.sh 生成
#
# 环境变量：
#   ALLOW_STOCK_GO=1  用系统自带 Go（GOOS=linux）编译，仅用于验证代码能否编译。
#                     这样的 .so 含 initial-exec TLS，鸿蒙 dlopen 会拒绝加载，不能装机使用！
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/third_party/netbird"
OUT_DIR="$ROOT/harmony/entry/libs/arm64-v8a"
OUT="$OUT_DIR/libnetbird.so"

if [ -z "${OHOS_NDK_HOME:-}" ]; then
  for cand in \
    "/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native" \
    "$HOME/Library/OpenHarmony/Sdk/26/native" \
    "$HOME/Library/Huawei/Sdk/openharmony/native"; do
    if [ -x "$cand/llvm/bin/clang" ]; then OHOS_NDK_HOME="$cand"; break; fi
  done
fi
[ -n "${OHOS_NDK_HOME:-}" ] || { echo "找不到 OpenHarmony native SDK，请设置 OHOS_NDK_HOME"; exit 1; }
LLVM="$OHOS_NDK_HOME/llvm/bin"

[ -d "$SRC/client/ohos" ] || { echo "请先运行 scripts/prepare-source.sh"; exit 1; }
# 每次都同步最新的 core/ 源码
cp "$ROOT"/core/*.go "$ROOT"/core/*.c "$ROOT"/core/*.h "$SRC/client/ohos/"
# 覆盖文件也同步一次（改了 overrides/ 不必重跑 prepare-source.sh）
if [ -d "$ROOT/overrides/netbird" ]; then
  rsync -a --exclude '*.delete' "$ROOT/overrides/netbird/" "$SRC/"
fi

if [ "${ALLOW_STOCK_GO:-0}" = "1" ]; then
  echo "!!! 使用系统 Go 编译（仅验证用，产物不能在鸿蒙上加载）"
  GO=go
  export GOOS=linux
else
  GO="$ROOT/toolchain/go/bin/go"
  [ -x "$GO" ] || { echo "缺少 OHOS Go 工具链，请先运行 scripts/build-toolchain.sh"; exit 1; }
  export GOROOT="$ROOT/toolchain/go"
  export PATH="$GOROOT/bin:$PATH"
  export GOOS=openharmony
fi
export GOARCH=arm64 CGO_ENABLED=1 GOTOOLCHAIN=local
export CC="$LLVM/aarch64-unknown-linux-ohos-clang"
export CXX="$LLVM/aarch64-unknown-linux-ohos-clang++"
export AR="$LLVM/llvm-ar"
export CGO_LDFLAGS="${CGO_LDFLAGS:-} -fuse-ld=lld -Wl,-z,max-page-size=16384"

NB_VERSION="$(cat "$ROOT/.work/netbird-version" 2>/dev/null || echo dev)"
# 应用沙箱内的固定路径（所有鸿蒙应用看到的沙箱路径相同）
WG_SOCK_DIR="/data/storage/el2/base/cache/wireguard"
LDFLAGS="-s -w -checklinkname=0 \
 -X github.com/netbirdio/netbird/version.version=${NB_VERSION} \
 -X github.com/netbirdio/wireguard-go/ipc.socketDirectory=${WG_SOCK_DIR}"

mkdir -p "$OUT_DIR"
cd "$SRC"
echo "building libnetbird.so ($("$GO" version), GOOS=$GOOS, netbird $NB_VERSION)"
"$GO" build -tags nbohos -trimpath -buildmode=c-shared -ldflags "$LDFLAGS" -o "$OUT" ./client/ohos
rm -f "$OUT_DIR/libnetbird.h"

# 校验：不允许 initial-exec TLS（R_AARCH64_TLS_TPREL64），否则鸿蒙 dlopen 失败
tprel="$("$LLVM/llvm-readelf" -r "$OUT" | grep -c TPREL || true)"
if [ "$tprel" != "0" ]; then
  if [ "${ALLOW_STOCK_GO:-0}" = "1" ]; then
    echo "警告：产物含 $tprel 个 TPREL 重定位（预期内：系统 Go）。已删除，避免误装机。"
    mv "$OUT" "$ROOT/.work/libnetbird.stock-go.so"
    exit 0
  fi
  echo "错误：产物含 $tprel 个 initial-exec TLS 重定位，鸿蒙无法加载。请确认使用的是 OHOS 补丁工具链。"
  exit 1
fi
ls -lh "$OUT"
echo "OK -> $OUT"
