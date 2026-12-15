#!/bin/bash
# scripts/verify-tar.sh — 校验导出的 tar 包（PC 或 CI 上运行，无需解包到文件系统）
# 用法: bash scripts/verify-tar.sh out/mcplab-arm64-<stamp>.tar.gz
#
# 基于 tar 元数据（权限、存在性）与 tar 流读取（文件头），不依赖解包后的
# 文件系统权限位。Windows 上解包会丢失 -x 权限位，tar -tvzf / tar -xzOf
# 则不受此影响，在 PC 与 CI（Linux ARM64）上行为一致。
set -uo pipefail

TARBALL="${1:-}"
if [ -z "${TARBALL}" ] || [ ! -f "${TARBALL}" ]; then
  echo "用法: $0 <mcplab-arm64-*.tar.gz>"; exit 1
fi

FAIL=0

# tar 列表第 1 列是权限位(-rwxr-xr-x / drwxr-xr-x)，最后列是路径。
# 检查路径存在且权限字符(x 或 r)在该列中。
tar_has(){ # $1=path-in-tar  $2=needed-perm-char(x|r)
  # 目录在列表带尾斜杠；symlink 行是 "perm ... path -> target"，
  # 路径是 " -> " 前的字段，不是最后一个字段。
  tar -tvzf "${TARBALL}" 2>/dev/null | awk -v p="$1" -v c="$2" '
    {
      if ($0 ~ / -> /) {
        for (i=1; i<=NF; i++) if ($i == "->") { path=$(i-1); break }
      } else { path=$NF }
      sub(/\/$/, "", path)
      if (path == p) { perm=$1; if (perm ~ c) found=1 }
    }
    END { exit found ? 0 : 1 }'
}

echo "=== 1) 三项目关键路径存在（tar 元数据）==="
chk_path(){ # $1=tar路径  $2=说明  $3=必需权限字符
  if tar_has "$1" "$3"; then echo "  [OK] $2"; else echo "  [FAIL] $2（缺 ${1}）"; FAIL=1; fi
}
chk_path "opt/mcplab/ulk/bin/python" "ulk venv python" x
chk_path "opt/mcplab/ulk/lib" "ulk venv lib" d
chk_path "opt/mcplab/ulk-requirements-frozen.txt" "ulk requirements-frozen" r
chk_path "opt/mcplab/bin/atp_mcp" "atp_mcp escript" x
chk_path "opt/mcplab/eprover" "eprover 目录" d
chk_path "opt/mcplab/.mix" ".mix 目录" d
chk_path "opt/mcplab/bin/frama-c-mcp" "frama-c-mcp 二进制" x
chk_path "opt/mcplab/bin/frama-c" "frama-c wrapper" x
chk_path "opt/mcplab/opam" "opam switch 目录" d
chk_path "opt/Isabelle2026/bin/isabelle" "Isabelle ARM isabelle" x

echo "=== 2) 二进制类型（从 tar 流读文件头）==="
# frama-c-mcp / frama-c 是 ELF aarch64；atp_mcp 是 escript（BEAM 字节码，文本 shebang）
# 不依赖解包后的权限，tar -xzOf 直接读内容头部
check_elf_aarch64(){ # $1=tar路径 $2=说明
  hdr="$(tar -xzOf "${TARBALL}" "$1" 2>/dev/null | head -c 20 | od -An -tx1 | tr -d ' \n')"
  case "${hdr}" in
    7f454c46*) echo "  [OK] $2: ELF";;
    *) echo "  [FAIL] $2: 非 ELF (hdr=${hdr:0:8})"; FAIL=1;;
  esac
  # e_machine 在 ELF 头偏移 18-19，20 字节 = 40 个十六进制字符，即第 36-39 位（aarch64 = b700）
  mach="${hdr:36:4}"
  if [ "${mach}" = "b700" ]; then echo "  [OK] $2: aarch64"; else echo "  [FAIL] $2: 非 aarch64 (mach=${mach})"; FAIL=1; fi
}
check_escript(){ # $1=tar路径 $2=说明
  first="$(tar -xzOf "${TARBALL}" "$1" 2>/dev/null | head -c 24)"
  if echo "${first}" | grep -q "^#!"; then
    echo "  [OK] $2: escript (BEAM 字节码，跨架构)"
  else
    echo "  [FAIL] $2: 非 escript（头部: ${first:0:16}）"; FAIL=1
  fi
}
check_elf_aarch64 "opt/mcplab/bin/frama-c-mcp" "frama-c-mcp"
check_elf_aarch64 "opt/mcplab/bin/frama-c" "frama-c wrapper"
check_escript "opt/mcplab/bin/atp_mcp" "atp_mcp"

echo "=== 3) 行尾 LF（无 CRLF 污染 shebang）==="
# 检查 tar 内脚本类文件不含 CR（用 tar 流逐个读，避免解包权限问题）
crfiles=0
while IFS= read -r f; do
  if tar -xzOf "${TARBALL}" "${f}" 2>/dev/null | grep -q $'\r'; then
    echo "  [WARN] 含 CR: ${f}"; crfiles=$((crfiles+1))
  fi
done < <(tar -tzf "${TARBALL}" 2>/dev/null | grep '^opt/mcplab/scripts/' | grep -E '\.sh$' || true)
if [ "${crfiles}" -eq 0 ]; then echo "  [OK] 脚本无 CRLF"; else echo "  [FAIL] ${crfiles} 个脚本含 CR"; FAIL=1; fi

echo "=== 4) opam switch 内 OCaml 编译产物 (.cmxs) ==="
cmxs="$(tar -tzf "${TARBALL}" 2>/dev/null | grep '\.cmxs$' | head -n 1 || true)"
if [ -n "${cmxs}" ]; then echo "  [OK] 找到 .cmxs: ${cmxs}"; else echo "  [FAIL] opam switch 无 .cmxs（ast-utils 可能未编入）"; FAIL=1; fi

echo "=== 5) Isabelle HOL heap 预构建 ==="
if tar -tzf "${TARBALL}" 2>/dev/null | grep -q '^opt/Isabelle2026/.*HOL.*/'; then
  echo "  [OK] HOL heap 存在"
else
  echo "  [WARN] 未找到 HOL heap 目录（手机端首次 isabelle build 会补）"
fi

echo "=== 汇总: $([ ${FAIL} -eq 0 ] && echo '全部通过 ✅' || echo '有失败项 ❌') ==="
exit ${FAIL}
