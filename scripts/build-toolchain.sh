#!/usr/bin/env bash
# 构建带 OpenHarmony 支持的 Go 1.27.3 工具链 (GOOS=openharmony)。
# 补丁来自 https://github.com/openharmony-command-package/go-patch ，
# 它让 c-shared 产物使用 TLSDESC 而非 initial-exec TLS，鸿蒙 musl 的 dlopen 才能加载。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TC="$ROOT/toolchain"
GO_VER=go1.27.3
SRC_SHA=6e7749035cf360f06b2575d162ea79df9fda8ef671889e5c375f8e50777f26bb

if [ -x "$TC/go/bin/go" ] && "$TC/go/bin/go" env GOOS >/dev/null 2>&1 \
   && GOOS=openharmony "$TC/go/bin/go" env GOOS 2>/dev/null | grep -q openharmony; then
  echo "toolchain already built: $TC/go"; exit 0
fi

mkdir -p "$TC"
cd "$TC"
if [ ! -f "$GO_VER.src.tar.gz" ]; then
  curl -fL -o "$GO_VER.src.tar.gz" "https://go.dev/dl/$GO_VER.src.tar.gz"
fi
echo "$SRC_SHA  $GO_VER.src.tar.gz" | shasum -a 256 -c -
rm -rf go && tar -xzf "$GO_VER.src.tar.gz"
cd go
patch -p1 --forward < "$ROOT/patches/go/go-ohos-1.27.3.patch"

# 引导编译器：任意 Go >= 1.24
BOOT="${GOROOT_BOOTSTRAP:-$(go env GOROOT 2>/dev/null || true)}"
[ -n "$BOOT" ] || { echo "需要一个已安装的 Go 作为引导编译器 (GOROOT_BOOTSTRAP)"; exit 1; }
cd src
env -u GOROOT -u GOOS -u GOARCH GOROOT_BOOTSTRAP="$BOOT" GOTOOLCHAIN=local ./make.bash
echo "done: $TC/go/bin/go"
