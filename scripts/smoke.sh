#!/bin/bash
# scripts/smoke.sh — 手机 chroot 内逐项验证三个项目
# 前置: 已运行 deploy.sh（解包 + 装依赖 + 环境变量）
set -uo pipefail
source /etc/profile.d/mcplab.sh 2>/dev/null || true

PASS=0; FAIL=0
ok(){ echo "  [OK] $1"; PASS=$((PASS+1)); }
bad(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

echo "=== 1) unicode-logic-kit ==="
ULK_PY="${ULK_PYTHON:-/opt/mcplab/ulk/bin/python}"
if [ -x "${ULK_PY}" ]; then
  if "${ULK_PY}" -c "import unicode_logic_kit as u; print('version', getattr(u,'__version__','?'))" 2>&1; then
    ok "ulk 导入"
  else bad "ulk 导入"; fi
  if "${ULK_PY}" -c "import z3; print('z3', z3.get_version_string())" 2>&1; then
    ok "z3 可用"
  else bad "z3 可用"; fi
else
  echo "  [SKIP] ulk venv 不存在（本包仅含 atp+framac）"
fi

echo "=== 2) AtpMcp ==="
ATP="${MCPLAB}/bin/atp_mcp"
if [ -x "${ATP}" ]; then
  # doctor 因 starexec/isabelle 未配置会返回非零退出码，但只要 local_exec
  # 后端检查为 OK 即认为 AtpMcp 可运行；不能按退出码判定。
  DOCTOR="$("${ATP}" doctor 2>&1 || true)"
  echo "${DOCTOR}"
  if echo "${DOCTOR}" | awk '/^local_exec/{f=1} f&&/check:/{print; exit}' | grep -q "OK"; then ok "atp_mcp local_exec 后端 OK"; else bad "atp_mcp local_exec 后端不可用"; fi
  if command -v eprover >/dev/null 2>&1 || [ -x /opt/mcplab/bin/eprover ]; then ok "E prover 存在"; else bad "E prover 缺失(local_exec 不可用)"; fi
fi


echo "=== 3) frama-c-mcp ==="
eval "$(opam env --root=/opt/mcplab/opam --switch=frama-c-33 --set-root --set-switch)" 2>/dev/null || true
if command -v frama-c >/dev/null 2>&1; then
  if frama-c -version 2>&1; then ok "frama-c 可用"; else bad "frama-c -version"; fi
else bad "frama-c 不在 PATH"; fi
if frama-c -ast-utils-h >/dev/null 2>&1; then ok "ast-utils 插件可加载"; else bad "ast-utils 插件"; fi
if [ -x "${MCPLAB}/bin/frama-c-mcp" ]; then ok "frama-c-mcp 二进制存在"; else bad "frama-c-mcp 二进制缺失"; fi
if command -v alt-ergo >/dev/null 2>&1; then ok "alt-ergo"; else bad "alt-ergo 缺失"; fi

echo "=== 4) HETS ==="
if [ -x "${MCPLAB}/hets/bin/hets-server" ]; then
  export HETS_LIB="${MCPLAB}/hets/lib-hets"
  export LD_LIBRARY_PATH="${MCPLAB}/hets/lib-ghc:${LD_LIBRARY_PATH:-}"
  # 启动 hets-server 并验证
  if ! curl -s "http://127.0.0.1:8000/version" >/dev/null 2>&1; then
    "${MCPLAB}/hets/bin/hets-server" -p 8000 -l /tmp/hets-smoke.log &
    HETS_PID=$!
    for i in $(seq 1 30); do
      if curl -s "http://127.0.0.1:8000/version" >/dev/null 2>&1; then break; fi
      sleep 1
    done
    kill "$HETS_PID" 2>/dev/null || true
  fi
  if curl -s "http://127.0.0.1:8000/version" 2>/dev/null | grep -q '[0-9]'; then
    ok "HETS hets-server /version 可用"
  else
    bad "HETS hets-server /version 无响应"
  fi
else
  bad "hets-server 不存在"
fi

echo "=== 汇总: OK=${PASS} FAIL=${FAIL} ==="
[ "${FAIL}" -eq 0 ] && echo "四个组件全部就绪 ✅" || echo "有 ${FAIL} 项未通过，见上方 [FAIL]"
