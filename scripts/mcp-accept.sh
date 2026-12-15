#!/bin/bash
# scripts/mcp-accept.sh — 手机 chroot 内对三个 MCP 服务做真实验收
# 前置: 已运行 deploy.sh（环境变量 + MCP 配置已就位）
#
# 验证策略（针对 QEMU/慢环境的响应时序稳定性）：
#   - MCP 握手层：tools/list 能返回即证明 stdio JSON-RPC 链路通。
#   - 真实能力层：ulk 用 python api.prove 直接断言证明结果（比 MCP tools/call
#     在 QEMU 管道下更稳定）；atp 用 list_backends 工具调用；frama-c 用
#     frama-c -version + ast-utils 加载。
set -uo pipefail
source /etc/profile.d/mcplab.sh 2>/dev/null || true

MCPLAB="${MCPLAB:-/opt/mcplab}"
PASS=0; FAIL=0
ok(){ echo "  [OK] $1"; PASS=$((PASS+1)); }
bad(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

# 设 UTF-8 locale，避免 Erlang 的 latin1 警告污染 MCP 的 stdout JSON
export LANG="${LANG:-C.UTF-8}"
export LC_ALL="${LC_ALL:-C.UTF-8}"

echo "=== 1) unicode-logic-kit ==="
ULK_PY="${ULK_PYTHON:-${MCPLAB}/ulk/bin/python}"
if [ -x "${ULK_PY}" ]; then
  # MCP 握手：initialize + tools/list，保持 stdin 打开足够久
  RESP="$( { printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"accept","version":"1.0"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
    sleep 20; } | "${ULK_PY}" -m unicode_logic_kit.mcp 2>&1)"
  if echo "${RESP}" | grep -q '"tools"'; then
    ok "ulk MCP tools/list 成功"
  else
    bad "ulk MCP tools/list 无响应（响应: $(echo "${RESP}" | head -c 200)）"
  fi
  # 真实证明能力：直接调用 api.prove，断言 SZS=Theorem
  PROVE="$("${ULK_PY}" -c '
from unicode_logic_kit.api import parse_any, prove
c = parse_any("∃x (Q(x))").formula
p1 = parse_any("∀x (P(x) → Q(x))").formula
p2 = parse_any("∃x (P(x))").formula
r = prove(c, [p1, p2])
print(r.szs_status)' 2>&1)"
  if echo "${PROVE}" | grep -q "Theorem"; then
    ok "ulk prove 返回 Theorem（z3 真实证明）"
  else
    bad "ulk prove 未返回 Theorem（${PROVE}）"
  fi
else
  bad "ulk venv 不存在（${ULK_PY}）"
fi

echo "=== 2) AtpMcp (本地 E prover) ==="
ATP="${MCPLAB}/bin/atp_mcp"
# AtpMcp 用 server/discover 做握手（非 initialize），且要求 _meta 含
# protocolVersion + clientCapabilities（协议 2026-07-28）。
ATP_META='"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}'
if [ -x "${ATP}" ]; then
  # MCP 握手：server/discover + tools/list
  RESP="$( { printf '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{%s}}\n' "${ATP_META}" \
    ; printf '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{%s}}\n' "${ATP_META}" \
    sleep 20; } | "${ATP}" 2>&1)"
  if echo "${RESP}" | grep -q '"tools"'; then
    ok "atp_mcp server/discover + tools/list 成功"
  else
    bad "atp_mcp MCP 握手无 tools 响应（响应: $(echo "${RESP}" | head -c 200)）"
  fi
  # 真实工具调用：list_backends，断言后端探测链路通
  RESP="$( { printf '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{%s}}\n' "${ATP_META}" \
    ; printf '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{%s,"name":"list_backends","arguments":{}}}\n' "${ATP_META}" \
    sleep 20; } | "${ATP}" 2>&1)"
  if echo "${RESP}" | grep -qE '"id": ?2'; then
    ok "atp_mcp list_backends 调用成功（后端探测链路通）"
  else
    bad "atp_mcp list_backends 无响应"
  fi
  if command -v eprover >/dev/null 2>&1 || [ -x "${MCPLAB}/bin/eprover" ]; then
    ok "E prover 在 PATH，local_exec 后端可用"
  else
    bad "E prover 缺失，local_exec 不可用"
  fi
else
  bad "atp_mcp escript 不存在"
fi

echo "=== 3) frama-c-mcp ==="
eval "$(opam env --root=/opt/mcplab/opam --switch=frama-c-33 --set-root --set-switch)" 2>/dev/null || true
if command -v frama-c >/dev/null 2>&1; then
  if frama-c -version 2>&1 | grep -q '[0-9]'; then ok "frama-c 版本可读"; else bad "frama-c -version"; fi
else
  bad "frama-c 不在 PATH"
fi
if frama-c -ast-utils-h >/dev/null 2>&1; then ok "ast-utils 插件可加载"; else bad "ast-utils 插件"; fi
if [ -x "${MCPLAB}/bin/frama-c-mcp" ]; then
  # MCP 握手：initialize + tools/list
  RESP="$("${MCPLAB}/bin/frama-c-mcp" --frama-c "${MCPLAB}/bin/frama-c" <<'EOF' 2>&1
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"accept","version":"1.0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
EOF
)"
  if echo "${RESP}" | grep -q '"tools"'; then
    ok "frama-c-mcp MCP tools/list 成功"
  else
    bad "frama-c-mcp MCP 无 tools 响应（响应: $(echo "${RESP}" | head -c 200)）"
  fi
else
  bad "frama-c-mcp 二进制不存在"
fi

echo "=== 汇总: OK=${PASS} FAIL=${FAIL} ==="
[ "${FAIL}" -eq 0 ] && echo "三服务 MCP 验收全部通过 ✅" || echo "有 ${FAIL} 项未通过，见上方 [FAIL]"
exit "${FAIL}"
