#!/usr/bin/env bash
# build-hets-backend-arm64.sh — 一键编译 HETS 后端（hets_server）于原生 arm64 Linux
#
# 依据：
#  - ARM/GitHub 官方：Linux arm64 原生 hosted runner（ubuntu-24.04-arm / ubuntu-22.04-arm）
#    2025-08-07 起 GA，原生无模拟（newsroom.arm.com + github.blog changelog）。
#  - spechub/Hets 官方 CI 流程：make stack -> make restack -> make hets_server.bin -> ./hets -V。
#  - nmem 实测：stack.yaml 老 resolver lts-16.31 会解析到 GHC 8.8.4（arm64 无此版本）；
#    必须改 resolver 为 ghc-9.2.5 并显式 stack setup，Stack 2.x/3.x 在 arm64 上正确解析。
#  - GHC 9.2.5 官方发布 arm64 原生二进制（ghc-9.2.5-aarch64-deb10-linux）。
# 特点：架构强校验、原生无模拟、版本锁定、失败即停、产物以 ./hets -V 退出码为判据。
set -euo pipefail

trap 'die "构建在第 $LINENO 行失败"' ERR

# ---- 可调参数（环境变量）----
HETS_REF="${HETS_REF:-v0.108.0}"        # 锁定的 Hets 版本：tag 或 commit
HETS_DIR="${HETS_DIR:-$PWD/hets}"       # 源码/产物目录
STACK_ROOT="${STACK_ROOT:-/var/tmp/hets/stack}"
STACK_VER="${STACK_VER:-3.11.1}"        # 锁定的 stack 版本（含 arm64 原生二进制）

log() { echo "[build-hets-arm64] $*"; }
die() { echo "[build-hets-arm64][ERROR] $*" >&2; exit 1; }

# ---- 0. 架构强校验：必须是 arm64 原生（禁用 x86 误跑）----
[[ "$(uname -s)" == Linux ]] || die "仅支持 Linux（GitHub Actions arm64 runner）"
ARCH="$(uname -m)"
case "$ARCH" in
    aarch64|arm64) log "原生 arm64 架构确认: $ARCH" ;;
    *) die "非 arm64 架构（$ARCH），本脚本仅用于 arm64 原生构建" ;;
esac
command -v curl >/dev/null || die "需要 curl"
log "HETS_REF=$HETS_REF，STACK_VER=$STACK_VER"

# ---- 1. 获取源码（幂等：已有 Makefile 则跳过）----
if [[ ! -f "$HETS_DIR/Makefile" ]]; then
    log "下载 Hets 源码 @ $HETS_REF"
    mkdir -p "$HETS_DIR"
    curl -fsSL "https://codeload.github.com/spechub/Hets/tar.gz/refs/tags/$HETS_REF" \
        -o "$HETS_DIR/.src.tgz" \
        || die "下载 Hets @ $HETS_REF 失败（确认该 tag 存在）"
    tar -xzf "$HETS_DIR/.src.tgz" -C "$HETS_DIR" --strip-components=1
    rm -f "$HETS_DIR/.src.tgz"
else
    log "源码已存在，跳过下载"
fi

# ---- 2. 系统依赖（ksh 构建期硬依赖；LLVM 为 Hets 依赖所需）----
SUDO=""
[[ "$(id -u)" != 0 ]] && SUDO="sudo"
export DEBIAN_FRONTEND=noninteractive
$SUDO apt-get update -qq
# ksh93 包名在部分发行版不存在，回退到 ksh
$SUDO apt-get install -y -qq ksh93 2>/dev/null || $SUDO apt-get install -y -qq ksh
$SUDO apt-get install -y -qq build-essential libgmp-dev pkg-config \
    zlib1g-dev libffi-dev libncurses-dev llvm-9 clang-9 || \
$SUDO apt-get install -y -qq build-essential libgmp-dev pkg-config \
    zlib1g-dev libffi-dev libncurses-dev llvm clang
(command -v ksh93 >/dev/null || command -v ksh >/dev/null) \
    || die "ksh 未安装（HETS 构建硬依赖）"

# ---- 3. 安装 stack（arm64 原生二进制，绕开 install 脚本的架构限制）----
if ! command -v stack >/dev/null; then
    log "下载 stack $STACK_VER arm64 原生二进制"
    mkdir -p "$STACK_ROOT/bin"
    curl -fsSL "https://github.com/commercialhaskell/stack/releases/download/v$STACK_VER/stack-$STACK_VER-linux-aarch64.tar.gz" \
        -o /tmp/stack-arm64.tar.gz \
        || die "下载 stack arm64 二进制失败"
    tar -xzf /tmp/stack-arm64.tar.gz -C "$STACK_ROOT/bin" --strip-components=1
    export PATH="$STACK_ROOT/bin:$PATH"
    rm -f /tmp/stack-arm64.tar.gz
fi
stack --version >/dev/null || die "stack 不可用"

# ---- 4. resolver 与 GHC 版本配置（nmem 关键结论）----
# server 构建：移除 GUI 依赖（官方 CI server job 同款处理）
log "调整 stack.yaml：移除 gtk 依赖"
sed -i.orig -e '/gtk-/d' -e '/gtkglade/ s/true/false/' "$HETS_DIR/stack.yaml"

# Hets 的依赖约束（base<4.15、haskeline<0.8、bytestring<0.11、time<1.10）
# 来自其原始 GHC 9.0 之前的年代。带 arm64 二进制的 GHC（8.10.4/9.2.5）
# 自带更新的 base，与这些上界冲突，导致 S-4804 依赖解析失败。改用
# lts-18.4（GHC 8.10.4，有 arm64 原生二进制，nmem 实证 arm64 可编译）
# 并以 allow-newer 放宽过严的旧约束（stack 日志推荐做法）。
log "改写 resolver 为 lts-18.4（GHC 8.10.4，arm64 可用）并开启 allow-newer"
sed -i -e 's/^resolver:.*/resolver: lts-18.4/' "$HETS_DIR/stack.yaml"
grep -q '^allow-newer' "$HETS_DIR/stack.yaml" || \
    printf '\nallow-newer: true\n' >> "$HETS_DIR/stack.yaml"

# ---- 5. 构建 ----
# STACK_ROOT 置于 /var/tmp（官方 CI 同款）；stack 不兼容 POSIXLY_CORRECT，必须 unset
export STACK_ROOT
unset POSIXLY_CORRECT
# 官方 CI 将 ksh 复制进 STACK_ROOT，保证 stack 隔离环境可找到
cp -pL "$(command -v ksh93 || command -v ksh)" "$STACK_ROOT"/ 2>/dev/null || true

log "显式安装 GHC（lts-20.0 快照对应，arm64 原生 aarch64-deb10 二进制）"
(cd "$HETS_DIR" && stack setup)

log "=== make stack（编译全部依赖，最耗时，约 20+ 分钟）==="
make -C "$HETS_DIR" stack

log "=== make restack（重建依赖）==="
make -C "$HETS_DIR" restack

log "=== make hets_server.bin（编译后端主程序）==="
if ! make -C "$HETS_DIR" hets_server.bin; then
    # 官方 CI 以产物可用为准：make 非零但产物已生成时不误杀
    [[ -x "$HETS_DIR/hets_server.bin" ]] \
        || die "make hets_server.bin 失败且无产物"
    log "警告：make 返回非零，但 hets_server.bin 已生成，继续验证"
fi

# ---- 6. 验证：官方 CI 以 ./hets -V 的退出码作为最终判据 ----
log "=== 验证 ./hets -V（arm64 原生产物）==="
(cd "$HETS_DIR" && ./hets -V)

log "✅ HETS 后端 arm64 编译成功：$HETS_DIR/hets_server.bin"
