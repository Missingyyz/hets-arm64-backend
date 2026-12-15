#!/bin/bash
# scripts/build-hets.sh — 在原生 arm64 环境（GitHub Actions ubuntu-24.04-arm 或本机 arm64）
# 一键编译 HETS hets_server，收集运行时库，打包为可部署 tar。
#
# 设计要点（针对 arm64 上 GHC 8.10.2 的 LLVM 9 依赖）：
#   1. 使用官方 LLVM 9.0.1 AArch64 预编译归档（真实 opt/llc，不做版本伪装，接口一致）。
#   2. 补齐运行依赖 libtinfo.so.5（Ubuntu 24.04 已无 libtinfo5 包，走 deb 或符号链接兜底）。
#   3. Stack 装 GHC 8.10.2（arm64 可装的最早版本），HETS 源码 resolver 钉到 ghc-8.10.2。
#   4. make stack 安装 Hets.cabal 的全部 Haskell 库依赖，再 make hets_server 编译，
#      最后用 ldd 收集 GHC 运行时共享库，打包裸进程所需产物。
#
# 用法: bash scripts/build-hets.sh [输出目录]
#   输出: <输出目录>/het-server-arm64-<stamp>.tar.gz 及 MANIFEST
set -euo pipefail

# ---- 可配置参数 ----
LLVM9_URL="${LLVM9_URL:-https://github.com/llvm/llvm-project/releases/download/llvmorg-9.0.1/clang+llvm-9.0.1-aarch64-linux-gnu.tar.xz}"
LLVM9_DIR="${LLVM9_DIR:-/opt/llvm-9}"
STACK_VERSION="${STACK_VERSION:-3.11.1}"
HETS_REPO="${HETS_REPO:-https://github.com/spechub/Hets.git}"
HETS_REF="${HETS_REF:-master}"
GHC_VERSION="${GHC_VERSION:-ghc-8.10.2}"   # arm64 可装的最早 GHC，HETS 编译依赖 LLVM 9
# resolver 必须用带完整包集的 LTS snapshot，不能用裸编译器名（如 ghc-8.10.2）。
# 裸编译器 resolver 只固定编译器、不含任何 snapshot 包，make stack 解析 Hets.cabal 依赖时
# 会报 "no version is in the Stack configuration"。lts-17.1 对应 GHC 8.10.2，包集完整。
RESOLVER="${RESOLVER:-lts-17.1}"

BUILD_DIR="${1:-$(pwd)/out-het}"
WORK_ROOT="${WORK_ROOT:-/opt/het-build}"

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [het-build] $*"; }
die() { echo "[het-build] ERROR: $*" >&2; exit 1; }

# 本脚本需要 root：apt-get 装依赖、写 /opt/llvm-9、/opt/stack、/opt/het-build 等。
# GitHub Actions 原生 runner 默认以非 root 用户执行 run 步骤，此处自动用 sudo 重新执行；
# 在 Docker 容器或本机 root 下运行时本守卫直接跳过，逻辑不变。
if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    log "非 root 用户，用 sudo -E bash 重新执行本脚本（保留 CI 传入的环境变量）"
    SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    # 用 bash 显式解释，避免脚本缺可执行位时 sudo 的 execvp 报 command not found。
    exec sudo -E bash "$SCRIPT" "$@"
  fi
  die "需要 root 权限（或可用的 sudo）来安装系统依赖、写 /opt 目录"
fi

# sudo -E 重执行后以 root 运行，但 HOME 仍指向原用户家目录（如 /home/runner，属主为 runner），
# Stack 会因 .stack 父目录属主与当前用户不符而拒绝创建。root 运行时把 HOME 改到 /root。
if [ "$(id -u)" -eq 0 ] && [ "${HOME:-}" != "/root" ]; then
  export HOME=/root
fi

# 确认在 arm64 上运行（避免误在 amd64 上产出不兼容二进制）
case "$(uname -m)" in
  aarch64|arm64) ;;
  *) die "本脚本需在 arm64/aarch64 上运行，当前架构 $(uname -m)" ;;
esac
log "架构确认: $(uname -m)"

# ---- 0) 系统依赖 ----
log "(0/6) 安装系统依赖"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends \
  ca-certificates curl xz-utils git build-essential make \
  openjdk-17-jdk-headless libgmp-dev libncurses-dev libnuma-dev
rm -rf /var/lib/apt/lists/*

# ---- 1) 安装 LLVM 9（官方 AArch64 预编译归档）----
log "(1/6) 安装 LLVM 9 到 ${LLVM9_DIR}"
if [ ! -x "${LLVM9_DIR}/bin/opt" ]; then
  mkdir -p "${LLVM9_DIR}"
  tmp_dir="$(mktemp -d)"
  log "  下载 ${LLVM9_URL}"
  curl -fSL --retry 3 --retry-delay 5 -o "${tmp_dir}/llvm9.tar.xz" "${LLVM9_URL}"
  tar -xJf "${tmp_dir}/llvm9.tar.xz" --strip-components=1 -C "${LLVM9_DIR}"
  rm -rf "${tmp_dir}"
fi
[ -x "${LLVM9_DIR}/bin/opt" ] || die "LLVM 9 安装失败：opt 不存在"
[ -x "${LLVM9_DIR}/bin/llc" ] || die "LLVM 9 安装失败：llc 不存在"

# ---- 2) 补齐 libtinfo.so.5 ----
log "(2/6) 处理 libtinfo.so.5 运行依赖"
if ldd "${LLVM9_DIR}/bin/opt" 2>/dev/null | grep -q "libtinfo.so.5.*not found"; then
  if [ -e /usr/lib/arm-linux-gnueabihf/libtinfo.so.5 ] || [ -e /lib/arm-linux-gnueabihf/libtinfo.so.5 ]; then
    log "  libtinfo.so.5 已存在"
  else
    # 优先级：包管理器 > Debian 归档 deb > 符号链接兜底
    # Ubuntu 24.04 已移除 libtinfo5 包，apt 大概率失败，但其他 arm64 发行版可能可用。
    ok=0

    # 方式一：包管理器（首选）
    log "  尝试 apt 安装 libtinfo5"
    if apt-get install -y --no-install-recommends libtinfo5 >/dev/null 2>&1; then
      ok=1
      log "  apt 安装 libtinfo5 成功"
    fi

    # 方式二：从 Debian 归档下载 arm64 deb（已验证可达）
    if [ "${ok}" -eq 0 ]; then
      log "  尝试从 Debian 归档获取 libtinfo5 arm64 deb"
      tmp_dir="$(mktemp -d)"
      for url in \
        "http://ftp.debian.org/debian/pool/main/n/ncurses/libtinfo5_6.4-4_arm64.deb" \
        "http://ftp.debian.org/debian/pool/main/n/ncurses/libtinfo5_6.2+20201114-2+deb11u2_arm64.deb" ; do
        if curl -fsSL --max-time 60 -o "${tmp_dir}/libtinfo5.deb" "${url}" 2>/dev/null && dpkg-deb -I "${tmp_dir}/libtinfo5.deb" >/dev/null 2>&1; then
          dpkg -i "${tmp_dir}/libtinfo5.deb" >/dev/null 2>&1 || true
          ok=1
          log "  从 ${url} 取得 libtinfo5"
          break
        fi
      done
      rm -rf "${tmp_dir}"
    fi

    # 方式三：符号链接兜底（libtinfo.so.5 -> libtinfo.so.6，ncurses 6.x ABI 兼容）
    if [ "${ok}" -eq 0 ]; then
      log "  未取到 libtinfo5，改用符号链接 libtinfo.so.5 -> libtinfo.so.6"
      apt-get install -y --no-install-recommends libtinfo6 >/dev/null 2>&1 || true
      TINFO6="$(ldconfig -p | grep -oE '/[^ ]*libtinfo\.so\.6' | head -1)"
      [ -n "${TINFO6}" ] || die "找不到 libtinfo.so.6，无法建立兜底链接"
      mkdir -p /usr/lib/arm-linux-gnueabihf /usr/lib/aarch64-linux-gnu
      ln -sf "${TINFO6}" /usr/lib/arm-linux-gnueabihf/libtinfo.so.5
      ln -sf "${TINFO6}" /usr/lib/aarch64-linux-gnu/libtinfo.so.5
    fi
    ldconfig
  fi
fi
# 让 GHC/Stack 找到 LLVM 9 工具
export PATH="${LLVM9_DIR}/bin:${PATH}"
export LD_LIBRARY_PATH="${LLVM9_DIR}/lib:${LLVM9_DIR}/lib/aarch64-linux-gnu:${LD_LIBRARY_PATH:-}"
log "  opt: $(opt --version 2>&1 | head -1)"
log "  llc: $(llc --version 2>&1 | head -1)"

# ---- 3) 安装 Stack ----
log "(3/6) 安装 Stack ${STACK_VERSION}"
if ! command -v stack >/dev/null 2>&1; then
  tmp_dir="$(mktemp -d)"
  curl -fSL --retry 3 "https://github.com/commercialhaskell/stack/releases/download/v${STACK_VERSION}/stack-${STACK_VERSION}-linux-aarch64.tar.gz" -o "${tmp_dir}/stack.tar.gz"
  mkdir -p /opt/stack
  tar -xzf "${tmp_dir}/stack.tar.gz" -C /opt/stack --strip-components=1
  chmod +x /opt/stack/stack
  rm -rf "${tmp_dir}"
fi
export PATH="/opt/stack:${PATH}"
stack --version

# ---- 4) 克隆 HETS 并配置 resolver ----
log "(4/6) 克隆 HETS @ ${HETS_REF}"
mkdir -p "${WORK_ROOT}"
if [ ! -d "${WORK_ROOT}/Hets/.git" ]; then
  git clone --depth 1 --branch "${HETS_REF}" "${HETS_REPO}" "${WORK_ROOT}/Hets"
fi
cd "${WORK_ROOT}/Hets"
# HETS 默认 resolver 为 lts-16.31 (GHC 8.8.4)，Stack 无 arm64 的该版本。
# 改用 lts-17.1（对应 GHC 8.10.2，arm64 可装，且含完整包集用于依赖解析）。
sed -i "s/^resolver:.*/resolver: ${RESOLVER}/" stack.yaml
grep -q "^resolver:" stack.yaml || die "stack.yaml 缺少 resolver 行"
log "  resolver -> ${RESOLVER} (GHC 8.10.2)"

# ---- 5) 安装 GHC 并编译 hets_server ----
log "(5/6) stack setup（安装 GHC ${GHC_VERSION}，首次较慢）"
stack setup
# make stack 执行 `stack build --install-ghc --only-dependencies`，安装 Hets.cabal 声明的
# 全部 Haskell 库依赖。stack setup 只装 GHC 不装库，直接 make hets_server 会因缺依赖模块失败。
log "  make stack（安装 HETS 的 Haskell 库依赖）"
make stack
log "  make hets_server"
make hets_server
[ -x "${WORK_ROOT}/Hets/hets_server" ] || die "hets_server 编译产物缺失"
log "  hets_server 编译成功"

# ---- 6) 收集运行时库并打包 ----
log "(6/6) 收集运行时库并打包"
STAMP="$(date +%Y%m%d-%H%M%S)"
STAGE="$(mktemp -d)"
mkdir -p "${STAGE}/opt/mcplab/hets/bin" "${STAGE}/opt/mcplab/hets/lib-ghc"
cp "${WORK_ROOT}/Hets/hets_server" "${STAGE}/opt/mcplab/hets/bin/hets-server"
chmod +x "${STAGE}/opt/mcplab/hets/bin/hets-server"
# 收集 GHC 运行时共享库（libHS*.so / libghc-*.so 等）
ldd "${WORK_ROOT}/Hets/hets_server" | grep '=> /' | awk '{print $3}' | \
  while read lib; do cp -L "$lib" "${STAGE}/opt/mcplab/hets/lib-ghc/" 2>/dev/null || true; done
# HETS 逻辑库（CASL/OWL2 等），手机端需设 HETS_LIB
[ -d "${WORK_ROOT}/Hets/lib" ] && cp -a "${WORK_ROOT}/Hets/lib" "${STAGE}/opt/mcplab/hets/lib-hets" 2>/dev/null || true
log "  收集到运行时库: $(ls "${STAGE}/opt/mcplab/hets/lib-ghc" | wc -l) 个"

mkdir -p "${BUILD_DIR}"
TARBALL="${BUILD_DIR}/het-server-arm64-${STAMP}.tar.gz"
tar -C "${STAGE}" -czf "${TARBALL}" opt/mcplab/hets
MANIFEST="${BUILD_DIR}/het-server-arm64-${STAMP}.MANIFEST.txt"
{
  echo "# HETS hets_server arm64 运行包清单"
  echo "# 生成时间: ${STAMP}"
  echo "# 架构: aarch64 / glibc"
  echo
  echo "## 归档 SHA-256"
  sha256sum "${TARBALL}"
  echo
  echo "## 内容"
  echo "hets_server: /opt/mcplab/hets/bin/hets-server"
  echo "运行时库: /opt/mcplab/hets/lib-ghc ($(ls "${STAGE}/opt/mcplab/hets/lib-ghc" | wc -l) 个)"
  echo "逻辑库: /opt/mcplab/hets/lib-hets"
  echo
  echo "## 手机端运行前置"
  echo "export HETS_LIB=/opt/mcplab/hets/lib-hets"
  echo "export LD_LIBRARY_PATH=/opt/mcplab/hets/lib-ghc:\${LD_LIBRARY_PATH:-}"
  echo "het-server -p 8000  # ulk 经 UFK_HETS_URL=http://127.0.0.1:8000 访问"
} > "${MANIFEST}"
rm -rf "${STAGE}"

log "完成:"
ls -lh "${TARBALL}" "${MANIFEST}"
echo
log "提示：本包为原生 arm64 构建，可直接部署到手机 chroot（Ubuntu 24.04 arm64）。"
