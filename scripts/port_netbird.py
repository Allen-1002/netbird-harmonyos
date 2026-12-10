#!/usr/bin/env python3
"""
把 netbird 的 Android 代码路径移植成可在 OpenHarmony (GOOS=openharmony) 下编译的源码树。

背景
----
打了 OHOS 补丁的 Go 工具链里 GOOS=openharmony 只满足 `linux` 构建标签，不满足 `android`。
netbird 的移动端实现（用户态 WireGuard + 外部 TUN fd + 外部 DNS 等）全部挂在 `android`
标签和 `runtime.GOOS == "android"` 判断上。本脚本对源码做纯机械的改写，使其在
`-tags nbohos` 下走与 Android 完全相同的代码路径：

  1. `//go:build` 表达式里的 `android`  ->  `(android || nbohos)`
  2. 文件名约束 `xxx_android.go` / `xxx_android_<arch>.go`
        -> 改名为 `xxx_ohdroid[_<arch>].go` 并补上 `//go:build android || nbohos`
  3. `runtime.GOOS`  ->  常量 `"android"`（仅在被移植的模块内；
     必要时把 `import "runtime"` 改成 `_ "runtime"` 防止未使用导入）
  4. 删除 `_test.go`（移植树只用于构建）
  5. 用 overrides/ 目录中的文件覆盖同路径文件（鸿蒙特有实现，例如系统信息）

用法
----
  port_netbird.py --src <模块源码目录> --dst <输出目录> [--overrides <目录>]
"""
import argparse
import os
import re
import shutil
import sys

TAG = "nbohos"

KNOWN_OS = {
    "aix", "android", "darwin", "dragonfly", "freebsd", "hurd", "illumos", "ios", "js",
    "linux", "nacl", "netbsd", "openbsd", "plan9", "solaris", "wasip1", "windows", "zos",
    "openharmony",
}
KNOWN_ARCH = {
    "386", "amd64", "amd64p32", "arm", "armbe", "arm64", "arm64be", "loong64", "mips",
    "mipsle", "mips64", "mips64le", "mips64p32", "mips64p32le", "ppc", "ppc64", "ppc64le",
    "riscv", "riscv64", "s390", "s390x", "sparc", "sparc64", "wasm",
}

RE_GOBUILD = re.compile(r"^//go:build\s+(.*)$")
RE_PLUSBUILD = re.compile(r"^// \+build\b.*$")
RE_ANDROID_WORD = re.compile(r"\bandroid\b")
RE_RUNTIME_GOOS = re.compile(r"\bruntime\.GOOS\b")
RE_RUNTIME_USE = re.compile(r"\bruntime\.")
RE_IMPORT_RUNTIME_LINE = re.compile(r'^(\s*)"runtime"(\s*(//.*)?)$', re.M)
RE_IMPORT_RUNTIME_SINGLE = re.compile(r'^import\s+"runtime"\s*$', re.M)


def android_filename(name):
    """返回 (新文件名, 是否带 android 文件名约束)，规则同 go/build.goodOSArchFile。"""
    if not name.endswith(".go"):
        return name, False
    stem = name[:-3]
    i = stem.find("_")
    if i < 0:
        return name, False
    head, rest = stem[:i], stem[i:]
    parts = rest.split("_")  # parts[0] == ''
    n = len(parts)
    if n >= 3 and parts[n - 2] == "android" and parts[n - 1] in KNOWN_ARCH:
        parts[n - 2] = "ohdroid"
        return head + "_".join(parts) + ".go", True
    if n >= 2 and parts[n - 1] == "android":
        parts[n - 1] = "ohdroid"
        return head + "_".join(parts) + ".go", True
    return name, False


def rewrite_build_constraints(text, add_android):
    lines = text.split("\n")
    out = []
    found = False
    for line in lines:
        if RE_PLUSBUILD.match(line):
            # //go:build 存在时 +build 被忽略；统一删掉避免 gofmt/vet 抱怨不同步
            continue
        m = RE_GOBUILD.match(line)
        if m and not found:
            found = True
            expr = RE_ANDROID_WORD.sub("(android || %s)" % TAG, m.group(1).strip())
            if add_android:
                expr = "(android || %s) && (%s)" % (TAG, expr)
            out.append("//go:build " + expr)
            continue
        out.append(line)
    text = "\n".join(out)
    if add_android and not found:
        text = "//go:build android || %s\n\n" % TAG + text
    return text


def rewrite_goos(text):
    if not RE_RUNTIME_GOOS.search(text):
        return text
    text = RE_RUNTIME_GOOS.sub('"android"', text)
    if not RE_RUNTIME_USE.search(text):
        text = RE_IMPORT_RUNTIME_LINE.sub(r'\1_ "runtime"\2', text)
        text = RE_IMPORT_RUNTIME_SINGLE.sub('import _ "runtime"', text)
    return text


def has_plusbuild_only(text):
    has_plus = any(RE_PLUSBUILD.match(l) for l in text.split("\n")[:40])
    has_go = any(RE_GOBUILD.match(l) for l in text.split("\n")[:40])
    return has_plus and not has_go


def port_tree(src, dst, overrides=None):
    if os.path.exists(dst):
        shutil.rmtree(dst)
    stats = {"renamed": 0, "constraints": 0, "goos": 0, "removed_tests": 0}
    warnings = []
    for root, dirs, files in os.walk(src):
        dirs[:] = [d for d in dirs if d not in (".git", "node_modules")]
        rel = os.path.relpath(root, src)
        out_dir = os.path.join(dst, rel) if rel != "." else dst
        os.makedirs(out_dir, exist_ok=True)
        for f in files:
            sp = os.path.join(root, f)
            if f.endswith("_test.go"):
                stats["removed_tests"] += 1
                continue
            if not f.endswith(".go"):
                shutil.copyfile(sp, os.path.join(out_dir, f))
                continue
            with open(sp, "r", encoding="utf-8") as fh:
                text = fh.read()
            new_name, is_android = android_filename(f)
            if has_plusbuild_only(text) and "android" in text.split("package", 1)[0]:
                warnings.append("only +build constraint mentioning android: " + sp)
            new_text = rewrite_build_constraints(text, is_android)
            if new_text != text:
                stats["constraints"] += 1
            t2 = rewrite_goos(new_text)
            if t2 != new_text:
                stats["goos"] += 1
            if is_android:
                stats["renamed"] += 1
            with open(os.path.join(out_dir, new_name), "w", encoding="utf-8") as fh:
                fh.write(t2)
    if overrides and os.path.isdir(overrides):
        for root, _, files in os.walk(overrides):
            rel = os.path.relpath(root, overrides)
            for f in files:
                target_dir = os.path.join(dst, rel) if rel != "." else dst
                os.makedirs(target_dir, exist_ok=True)
                tp = os.path.join(target_dir, f)
                if f.endswith(".delete"):
                    victim = tp[: -len(".delete")]
                    if os.path.exists(victim):
                        os.remove(victim)
                    continue
                shutil.copyfile(os.path.join(root, f), tp)
                stats.setdefault("overrides", 0)
                stats["overrides"] += 1
    return stats, warnings


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True)
    ap.add_argument("--dst", required=True)
    ap.add_argument("--overrides")
    a = ap.parse_args()
    stats, warnings = port_tree(a.src, a.dst, a.overrides)
    print("ported %s -> %s: %s" % (a.src, a.dst, stats))
    for w in warnings:
        print("WARNING:", w, file=sys.stderr)


if __name__ == "__main__":
    main()
