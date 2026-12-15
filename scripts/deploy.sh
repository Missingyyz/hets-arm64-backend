#!/bin/bash
# scripts/deploy.sh — 在手机 chroot (Ubuntu arm64) 内运行
# 用法: sudo bash deploy.sh /path/to/mcplab-arm64-<stamp>.tar.gz
# 做四件事: (1) 解包到 /  (2) 装运行时系统依赖 (3) 配置环境变量 (4) 启动 HETS
set -euo pipefail

TARBALL="${1:-}"
if [ -z "${TARBALL}" ] || [ ! -f "${TARBALL}" ]; then
  echo "用法: $0 <mcplab-arm64-*.tar.gz>"; exit 1
fi

echo "[deploy] 需要写入 /opt/mcplab，请用 sudo 运行（或以 root）"
if [ "$(id -u)" -ne 0 ]; then
  echo "[deploy] 当前非 root，尝试 sudo 重新执行自身…"
  exec sudo bash "$0" "$@"
fi

echo "[deploy] (1/4) 解包 ${TARBALL} 到 /"
tar -C / -xzf "${TARBALL}"

echo "[deploy] (2/4) 安装运行时系统依赖（apt，需网络）"
export DEBIAN_FRONTEND=noninteractive
apt-get update
# AtpMcp escript 需要 Erlang/OTP 27 + Elixir 1.20（与构建镜像一致）。
# Ubuntu 24.04 apt 默认仅 OTP 25，跑不了 escript，必须走 RabbitMQ PPA + hex.pm。
apt-get install -y --no-install-recommends ca-certificates curl gnupg unzip
mkdir -p /etc/apt/keyrings
curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xf77f1eda57ebb1cc" | \
  gpg --dearmor -o /etc/apt/keyrings/rabbitmq.gpg
echo "deb [signed-by=/etc/apt/keyrings/rabbitmq.gpg] https://ppa.launchpadcontent.net/rabbitmq/rabbitmq-erlang/ubuntu noble main" \
  > /etc/apt/sources.list.d/rabbitmq.list
apt-get update
apt-get install -y --no-install-recommends \
  erlang-base erlang-dev erlang-parsetools erlang-tools erlang-ssl erlang-crypto erlang-inets \
  libgmp10 z3 \
  python3 python3-venv python3-pip \
  build-essential gcc libc6-dev
# Elixir 1.20 官方预编译包（repo.hex.pm，跨架构 BEAM）
if [ ! -x /opt/elixir/bin/elixir ]; then
  curl -fSL --retry 3 "https://repo.hex.pm/builds/elixir/v1.20-otp-27.zip" -o /tmp/elixir.zip
  mkdir -p /opt/elixir
  unzip -q /tmp/elixir.zip -d /opt/elixir
  rm -f /tmp/elixir.zip
fi

echo "[deploy] (3/4) 写入环境变量到 /etc/profile.d/mcplab.sh"
cat > /etc/profile.d/mcplab.sh <<'EOF'
# mcplab 三个项目运行时环境
export MCPLAB=/opt/mcplab
# Elixir 1.20 (hex.pm 预编译) 提供 escript，atp_mcp shebang 依赖它
export PATH="/opt/elixir/bin:${MCPLAB}/bin:${PATH}"
# frama-c-mcp: 激活 opam switch（路径硬编码为 /opt/mcplab/opam）
export OPAMROOT=/opt/mcplab/opam
# ulk python
export ULK_PYTHON="${MCPLAB}/ulk/bin/python"
# AtpMcp: escript 已在 bin，E prover 指向 bin 下
export ATP_EPROVER="${MCPLAB}/bin/eprover"
# ulk 后端环境变量（见 unicode-logic-kit/unicode_logic_kit/atp/*_backend.py）
# E prover：ulk 的 eprover_backend 查找 PATH，bin 已在 PATH，无需再设
# MiniZinc CLI：若手机端另装 minizinc，设其路径；否则 minizinc 后端报不可用
export UFK_MINIZINC="${UFK_MINIZINC:-${MCPLAB}/bin/minizinc}"
# HETS：本机 hets-server HTTP REST 后端（部署时自动启动，端口 8000）
export UFK_HETS_URL="${UFK_HETS_URL:-http://127.0.0.1:8000}"
export HETS_LIB="${MCPLAB}/hets/lib-hets"
export LD_LIBRARY_PATH="${MCPLAB}/hets/lib-ghc:${LD_LIBRARY_PATH:-}"
EOF
chmod 644 /etc/profile.d/mcplab.sh

echo "[deploy] (4/5) 启动 HETS hets-server"
# HETS hets-server 以裸进程运行在 chroot 内，无需 Docker。
# ulk 的 hets 后端通过 UFK_HETS_URL 访问此 HTTP REST 服务。
if [ -x "${MCPLAB}/hets/bin/hets-server" ]; then
  mkdir -p /var/log/mcplab
  if ! curl -s "http://127.0.0.1:8000/version" >/dev/null 2>&1; then
    "${MCPLAB}/hets/bin/hets-server" -p 8000 -l /var/log/mcplab/hets-server.log &
    HETS_PID=$!
    echo "$HETS_PID" > "${MCPLAB}/hets/hets-server.pid"
    for i in $(seq 1 30); do
      if curl -s "http://127.0.0.1:8000/version" >/dev/null 2>&1; then
        echo "[deploy] HETS hets-server 已启动 (pid=$HETS_PID, http://127.0.0.1:8000)"
        break
      fi
      sleep 1
    done
    if ! curl -s "http://127.0.0.1:8000/version" >/dev/null 2>&1; then
      echo "[deploy][WARN] HETS hets-server 未在 30 秒内就绪，请检查 ${MCPLAB}/hets/hets-server.log"
    fi
  else
    echo "[deploy] HETS hets-server 已在运行，跳过启动"
  fi
else
  echo "[deploy][WARN] hets-server 不存在，HETS 后端不可用"
fi

echo "[deploy] (5/5) 写入 MCP 客户端配置样例"
# 手机端 MCP 客户端（AntiGem 的 MCP 配置）直接引用此文件；三个服务用 stdio。
cat > "${MCPLAB}/etc/mcp-servers.json" <<'EOF'
{
  "mcpServers": {
    "unicode-logic-kit": {
      "command": "/opt/mcplab/ulk/bin/python",
      "args": ["-m", "unicode_logic_kit.mcp"],
      "description": "Parse, prove and translate logic formulas (FOL, modal, DL, HOL)"
    },
    "atp": {
      "command": "/opt/mcplab/bin/atp_mcp",
      "args": [],
      "description": "Theorem prover backends: local E prover, SystemOnTPTP, Isabelle/HOL"
    },
    "frama-c": {
      "command": "/opt/mcplab/bin/frama-c-mcp",
      "args": ["--frama-c", "/opt/mcplab/bin/frama-c"],
      "description": "Frama-C formal verification of C code: EVA, WP, ACSL"
    }
  }
}
EOF
chmod 644 "${MCPLAB}/etc/mcp-servers.json"

echo "[deploy] 完成。新开 shell 或 'source /etc/profile.d/mcplab.sh' 后生效。"
echo "[deploy] MCP 配置样例: ${MCPLAB}/etc/mcp-servers.json"
echo "[deploy] 接着运行: bash /opt/mcplab/scripts/smoke.sh"
