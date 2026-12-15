#!/bin/bash
# scripts/export.sh — 在 linux/arm64 容器内运行，把预编译产物打成可搬运的 tar
# 产物输出到 /out（compose 已把 Windows 的 ./out 挂载到这里）
#
# 三项目完整性：ulk / atp / frama-c 必须全部在位。SKIP_ULK 仅用于诊断性的
# 部分包（明确标注不含 ulk），正式发布必须走三合一完整包。
set -euo pipefail

OUT_DIR="${OUT_DIR:-/out}"
STAMP="$(date +%Y%m%d-%H%M%S)"
STAGE="$(mktemp -d)"
mkdir -p "${OUT_DIR}"

SKIP_ULK="${SKIP_ULK:-0}"

echo "[export] 收集产物到 ${STAGE}/opt/mcplab"
mkdir -p "${STAGE}/opt/mcplab"

# 1) ulk venv（纯 Python + aarch64 轮子）
if [ "${SKIP_ULK}" != "1" ]; then
  cp -a /opt/mcplab/ulk "${STAGE}/opt/mcplab/ulk"
  cp -a /opt/mcplab/ulk-requirements-frozen.txt "${STAGE}/opt/mcplab/" 2>/dev/null || true
else
  echo "[export][WARN] SKIP_ULK=1：本包不含 unicode-logic-kit，仅诊断用，不可作为发布包"
fi

# 2) AtpMcp escript + E prover
cp -a /opt/mcplab/bin "${STAGE}/opt/mcplab/bin"
cp -a /opt/mcplab/.mix "${STAGE}/opt/mcplab/.mix"
cp -a /opt/mcplab/eprover "${STAGE}/opt/mcplab/eprover" 2>/dev/null || true

# Isabelle ARM（预构建 HOL），AtpMcp isabelle 后端 + ulk isabelle_* 共用
# 注意：Isabelle 位于 /opt/Isabelle2026（镜像根），必须单独纳入 tar，
#       否则手机端 isabelle 后端直接缺失。
if [ -d /opt/Isabelle2026 ]; then
  cp -a /opt/Isabelle2026 "${STAGE}/opt/Isabelle2026"
  echo "[export] Isabelle ARM 已纳入"
else
  echo "[export][WARN] /opt/Isabelle2026 不存在，Isabelle 后端将不可用"
fi

# 3) opam switch（Frama-C/OCaml/Why3/Alt-Ergo/ast-utils 插件，路径硬编码 /opt/mcplab/opam）
cp -a /opt/mcplab/opam "${STAGE}/opt/mcplab/opam"

# 4) frama-c-mcp 源码（含 ast-utils，便于手机端重编/查配置）
cp -a /opt/mcplab/frama-c-mcp "${STAGE}/opt/mcplab/frama-c-mcp"

# 5) HETS hets_server（裸进程运行，手机端无需 Docker）
cp -a /opt/mcplab/hets "${STAGE}/opt/mcplab/hets" 2>/dev/null || true

# 6) 自带的配置样例与脚本
mkdir -p "${STAGE}/opt/mcplab/etc"
cp -a /opt/mcplab/scripts "${STAGE}/opt/mcplab/scripts"

echo "[export] 三项目完整性检查（缺项即中止，避免产出静默残缺的包）"
MISSING=0
chk(){ if [ -e "$1" ]; then echo "  [OK] $2"; else echo "  [FAIL] $2（缺 $1）"; MISSING=1; fi; }
if [ "${SKIP_ULK}" != "1" ]; then
  chk "${STAGE}/opt/mcplab/ulk/bin/python" "unicode-logic-kit venv"
fi
chk "${STAGE}/opt/mcplab/bin/atp_mcp" "AtpMcp escript"
chk "${STAGE}/opt/mcplab/eprover" "E prover"
chk "${STAGE}/opt/mcplab/opam" "opam switch (frama-c)"
chk "${STAGE}/opt/mcplab/bin/frama-c-mcp" "frama-c-mcp 二进制"
chk "${STAGE}/opt/Isabelle2026" "Isabelle ARM"
chk "${STAGE}/opt/mcplab/hets/bin/hets-server" "HETS hets_server"
[ "${MISSING}" -eq 0 ] || { echo "[export] 完整性检查失败，中止打包"; rm -rf "${STAGE}"; exit 1; }

echo "[export] 打包（保持绝对路径 /opt/mcplab、/opt/Isabelle2026，行尾 LF）"
# tar 内含 opt/mcplab 与 opt/Isabelle2026 两个根，手机端解到 / 即复原
tar -C "${STAGE}" -czf "${OUT_DIR}/mcplab-arm64-${STAMP}.tar.gz" opt/mcplab opt/Isabelle2026

# 组件清单 + SHA-256
MANIFEST="${OUT_DIR}/mcplab-arm64-${STAMP}.MANIFEST.txt"
{
  echo "# mcplab arm64 运行包组件清单"
  echo "# 生成时间: ${STAMP}"
  echo "# SKIP_ULK=${SKIP_ULK}"
  echo
  echo "## 归档 SHA-256"
  sha256sum "${OUT_DIR}/mcplab-arm64-${STAMP}.tar.gz"
  echo
  echo "## 三项目"
  if [ "${SKIP_ULK}" != "1" ]; then
    echo "unicode-logic-kit: venv=/opt/mcplab/ulk  ($( "${STAGE}/opt/mcplab/ulk/bin/pip" freeze 2>/dev/null | wc -l ) 包)"
  else
    echo "unicode-logic-kit: 未包含（SKIP_ULK=1，诊断包）"
  fi
  echo "AtpMcp: escript=/opt/mcplab/bin/atp_mcp, eprover=/opt/mcplab/eprover, Isabelle=/opt/Isabelle2026"
  echo "frama-c-mcp: 二进制=/opt/mcplab/bin/frama-c-mcp, opam switch=/opt/mcplab/opam"
  echo "HETS: hets_server=/opt/mcplab/hets/bin/hets-server, lib=/opt/mcplab/hets/lib-ghc"
} > "${MANIFEST}"

echo "[export] 压缩大小:"; du -h "${OUT_DIR}/mcplab-arm64-${STAMP}.tar.gz"
echo "[export] 解包大小:"; du -sh "${STAGE}/opt"
rm -rf "${STAGE}"

echo "[export] 完成:"
ls -lh "${OUT_DIR}"/mcplab-arm64-${STAMP}.tar.gz "${MANIFEST}"
echo "[export] 把这个 tar 拷到手机，然后在手机 chroot 里运行 scripts/deploy.sh"
