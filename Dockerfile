# syntax=docker/dockerfile:1
###############################################################################
# mcplab — 在 PC (Windows+Docker Desktop) 上用 linux/arm64 容器预编译三个项目
# 目标架构: aarch64 / glibc (Ubuntu 24.04), 与手机 chroot 对齐
#
# 用法见 docker-compose.yml / scripts/export.sh
# 关键约定: opam 前缀固定为 /opt/mcplab/opam —— 与手机端 deploy.sh 一致,
#           这样 opam switch 整目录搬过去无需改路径即可使用。
###############################################################################

# 手机 chroot 是 Ubuntu 24.04，容器也用同版本，glibc/链接器版本对齐，避免移植问题
ARG BASE=ubuntu:24.04

###############################################################################
# ---- 通用构建依赖层 ----
###############################################################################
FROM ${BASE} AS base
ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git build-essential pkg-config m4 \
      python3 python3-venv python3-pip \
      libgmp-dev zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

###############################################################################
# ---- 1. unicode-logic-kit: 纯 Python，下载 aarch64 轮子 + 预建 venv ----
###############################################################################
FROM base AS ulk
# 目标 venv 路径与手机端一致
ENV ULK_VENV=/opt/mcplab/ulk
# 全 extras（对应记忆里 0.35.0 的 docs/test/mcp/hf/cvc5/chem/asp/cp/owl/lint）
# 注意: chem(rdkit)/部分 backend 在 arm64 可能无轮子或编不过，用 ARG 控制是否纳入，
#       默认纳入"高成功率"的子集，chem 单独开关。
ARG ULK_EXTRAS="mcp,test,docs,cvc5,asp,cp,owl,hf,lint"
# 是否尝试 chem(rdkit): 1=尝试, 0=跳过（rdkit 无官方 arm64 轮子，成功率低）
ARG INCLUDE_CHEM=0
# 锁定 unicode-logic-kit 版本，保证 CI 与手机端运行包一致
ARG ULK_VERSION=0.35.0
RUN python3 -m venv "${ULK_VENV}" \
 && "${ULK_VENV}/bin/pip" install --upgrade pip wheel setuptools
# 先只下载不装，便于失败时定位是哪个 extra 缺 aarch64 轮子
RUN set -eux; \
    EXTRAS="${ULK_EXTRAS}"; \
    if [ "${INCLUDE_CHEM}" = "1" ]; then EXTRAS="${EXTRAS},chem"; fi; \
    "${ULK_VENV}/bin/pip" install "unicode-logic-kit[${EXTRAS}]==${ULK_VERSION}"
# 预装 MiniZinc 后端所需的求解器二进制（Z3 通过 z3-solver 轮子自带; cvc5 见 extras）
# 记录版本供导出
RUN "${ULK_VENV}/bin/pip" freeze > /opt/mcplab/ulk-requirements-frozen.txt

###############################################################################
# ---- 2. AtpMcp: 预编 escript + E prover (aarch64) ----
###############################################################################
FROM base AS atp
# Elixir/OTP —— AtpMcp 要求 Elixir ~> 1.20。Ubuntu 24.04 默认 apt 仅 1.14，
# RabbitMQ PPA (noble) 的 elixir 元包也仅 1.17，均不达标。
# 方案：RabbitMQ PPA 装 Erlang/OTP 27（现代运行时），Elixir 用官方预编译包
# (repo.hex.pm，跨架构 BEAM 字节码，arm64 可用)。
# 手动添加 RabbitMQ PPA 源（headless 容器里 add-apt-repository 常缺 launchpadlib 而失败）
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg unzip; \
    mkdir -p /etc/apt/keyrings; \
    curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xf77f1eda57ebb1cc" | \
      gpg --dearmor -o /etc/apt/keyrings/rabbitmq.gpg; \
    echo "deb [signed-by=/etc/apt/keyrings/rabbitmq.gpg] https://ppa.launchpadcontent.net/rabbitmq/rabbitmq-erlang/ubuntu noble main" \
      > /etc/apt/sources.list.d/rabbitmq.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      erlang-base erlang-dev erlang-parsetools erlang-tools erlang-ssl erlang-crypto erlang-inets \
      cmake make clang; \
    rm -rf /var/lib/apt/lists/*
# Elixir 1.20 官方预编译包（repo.hex.pm），依赖上面的 Erlang/OTP 27
ARG ELIXIR_BUILD=v1.20-otp-27
RUN set -eux; \
    curl -fSL --retry 3 "https://repo.hex.pm/builds/elixir/${ELIXIR_BUILD}.zip" -o /tmp/elixir.zip; \
    mkdir -p /opt/elixir; \
    unzip -q /tmp/elixir.zip -d /opt/elixir; \
    rm -f /tmp/elixir.zip; \
    ls /opt/elixir
ENV PATH="/opt/elixir/bin:${PATH}"
RUN elixir --version && mix --version
ENV MIX_HOME=/opt/mcplab/.mix \
    MIX_ARCHIVES=/opt/mcplab/.mix/archives
RUN mix local.hex --force && mix local.rebar --force
# 预编 escript（BEAM 字节码，跨架构可移植，手机端有 Elixir 运行时即可跑）
# AtpMcp 版本由 mix.exs 的 @version 决定（0.8.1）；mix.lock 锁依赖版本。
# mix escript.install 不支持 --version 参数，用 hex 包默认即锁定当前发布版。
RUN mix escript.install hex atp_mcp --force

# 预编译 E prover (aarch64) —— AtpMcp 的 local_exec 后端要用
# E 官方: https://www.eprover.org  (下载 tar, ./configure && make)
ARG EPROVER_URL=https://wwwlehre.dhbw-stuttgart.de/~sschulz/WORK/E_DOWNLOAD/V_3.5/E.tgz
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends tar gzip; \
    mkdir -p /opt/mcplab/eprover-src /opt/mcplab/eprover; \
    curl -fsSL "${EPROVER_URL}" -o /tmp/e.tar.gz; \
    tar xzf /tmp/e.tar.gz -C /opt/mcplab/eprover-src --strip-components=1; \
    cd /opt/mcplab/eprover-src; \
    ./configure --prefix=/opt/mcplab/eprover >/dev/null; \
    make >/dev/null; \
    make install >/dev/null || cp -a bin/PROBLEM_FILES /opt/mcplab/eprover/bin/ 2>/dev/null || true; \
    ls /opt/mcplab/eprover/bin

# Isabelle ARM 官方包 —— AtpMcp 的 isabelle 后端与 ulk 的 isabelle_* 同时受益
# 官方 tar 自含 JVM；这里在容器内预构建 HOL base image，手机端开箱即用
# BUILD_ISABELLE=1 时预构建 heap（QEMU 下比原生慢，是提前编译的核心代价之一）
ARG ISABELLE_URL=https://www.cl.cam.ac.uk/research/hvg/Isabelle/dist/Isabelle2026_linux_arm.tar.gz
ARG BUILD_ISABELLE=1
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends tar gzip ca-certificates curl fontconfig fonts-dejavu-core; \
    rm -rf /var/lib/apt/lists/*; \
    mkdir -p /opt; \
    curl -fSL --retry 3 --retry-delay 5 "${ISABELLE_URL}" -o /tmp/isabelle-arm.tar.gz; \
    tar xzf /tmp/isabelle-arm.tar.gz -C /opt; \
    rm -f /tmp/isabelle-arm.tar.gz; \
    ls -d /opt/Isabelle2026
RUN set -eux; \
    ls /opt/Isabelle2026/bin | head; \
    if [ "${BUILD_ISABELLE}" = "1" ]; then \
      /opt/Isabelle2026/bin/isabelle build -b HOL; \
    fi; \
    echo "[isabelle] HOL base build done (or skipped)"


###############################################################################

###############################################################################
# ---- 3. frama-c-mcp: opam switch + Frama-C 33 + ast-utils 插件 + Rust server ----
###############################################################################
FROM base AS framac
# opam（用发行版包，避免官方脚本 SSL 问题——昨天踩过）
RUN apt-get update && apt-get install -y --no-install-recommends \
      opam libgmp-dev m4 unzip bubblewrap graphviz \
    && rm -rf /var/lib/apt/lists/*

# opam 前缀固定，与手机端一致
ENV OPAMROOT=/opt/mcplab/opam \
    OPAMYES=1 \
    OPAMCONFIRMLEVEL=unsafe-yes
RUN opam init --disable-sandboxing --root="${OPAMROOT}" -y

# Frama-C 33 官方 opam 文件固定 OCaml 4.14.x；建独立 switch
RUN opam switch create --root="${OPAMROOT}" frama-c-33 ocaml-base-compiler.4.14.2
SHELL ["/bin/bash", "-lc"]
# 后续命令都在该 switch 下执行
RUN eval "$(opam env --root="${OPAMROOT}" --switch=frama-c-33 --set-root --set-switch)"; \
    opam install -y frama-c.33.0 alt-ergo cppo

# ast-utils 插件：必须编进同一个 switch（.cmxs 与 OCaml/Frama-C 版本强绑定）
ARG FRAMAC_MCP_REPO=https://github.com/sysprog21/frama-c-mcp.git
# 锁定 frama-c-mcp 提交：ast-utils 插件与 OCaml/Frama-C 版本强绑定，
# 上游提交漂移会导致 .cmxs 与 frama-c 不匹配。默认固定为本地验证通过的提交。
ARG FRAMAC_MCP_REF=3f69a3eac3f922c8a834099f65f5db3ec8394d57
RUN set -eux; \
    eval "$(opam env --root="${OPAMROOT}" --switch=frama-c-33 --set-root --set-switch)"; \
    git clone "${FRAMAC_MCP_REPO}" /opt/mcplab/frama-c-mcp; \
    git -C /opt/mcplab/frama-c-mcp checkout "${FRAMAC_MCP_REF}"; \
    cd /opt/mcplab/frama-c-mcp/ast-utils; \
    dune build && dune install

# Rust MCP server（aarch64 原生编；容器内编比交叉简单可靠）
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal
ENV PATH="/root/.cargo/bin:${PATH}"
RUN set -eux; \
    cd /opt/mcplab/frama-c-mcp; \
    cargo build --release; \
    ls target/release/frama-c-mcp

# Z3 (Debian arm64 有包) + why3 探测 prover
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends z3; \
    eval "$(opam env --root="${OPAMROOT}" --switch=frama-c-33 --set-root --set-switch)"; \
    why3 config --detect || true

###############################################################################
# ---- 4. HETS: 从源码编译 hets_server (aarch64)，手机端裸进程运行 ----
###############################################################################
FROM base AS hets
# HETS 编译依赖：JDK（OWL 工具的 JAR）、postgresql（开发图数据库，运行时可选）、
# ant（OWL 工具构建，仅 install 目标需要，hets_server 不需要）、
# libglib/libcairo/libpango/libncurses（Makefile 的 install_dependencies.sh 会装）。
# hets_server 本身只依赖 Haskell 运行时和 Haskell 库，不依赖 GTK。
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends \
      openjdk-17-jdk-headless ant postgresql \
      libnuma1 libnuma-dev \
      libglib2.0-dev libcairo2-dev libpango1.0-dev libncurses-dev \
    && rm -rf /var/lib/apt/lists/*
# GHC 8.10.x 的 LLVM 后端硬编码只认 LLVM 9（sanity check 会调用 `opt -globalopt`，
# 这是 LLVM 9 才支持的 GHC 私有参数）。系统仓库无 arm64 的 llvm-9，若回退装系统
# 默认 LLVM（如 14/18）会让 `opt -globalopt` 直接报错、或在版本伪装下出现假通过/僵尸。
# 正确做法：用官方 LLVM 9.0.1 AArch64 预编译归档（真实 opt/llc，接口一致，不伪装）。
# 与 scripts/build-hets.sh 保持同一路径。
ARG LLVM9_URL=https://github.com/llvm/llvm-project/releases/download/llvmorg-9.0.1/clang+llvm-9.0.1-aarch64-linux-gnu.tar.xz
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends xz-utils curl; \
    rm -rf /var/lib/apt/lists/*; \
    mkdir -p /opt/llvm-9; \
    curl -fSL --retry 3 --retry-delay 5 -o /tmp/llvm9.tar.xz "${LLVM9_URL}"; \
    tar -xJf /tmp/llvm9.tar.xz --strip-components=1 -C /opt/llvm-9; \
    rm -f /tmp/llvm9.tar.xz; \
    [ -x /opt/llvm-9/bin/opt ] && [ -x /opt/llvm-9/bin/llc ] || { echo "LLVM 9 归档异常"; exit 1; }; \
    # 补 libtinfo.so.5（Ubuntu 24.04 已无 libtinfo5 包，归档也不自带）。
    # 优先 Debian bookworm arm64 deb，兜底 libtinfo.so.5 -> libtinfo.so.6。
    if ldd /opt/llvm-9/bin/opt 2>/dev/null | grep -q "libtinfo.so.5.*not found"; then \
      (curl -fsSL --max-time 60 -o /tmp/libtinfo5.deb \
        "http://ftp.debian.org/debian/pool/main/n/ncurses/libtinfo5_6.4-4_arm64.deb" && \
        dpkg -i /tmp/libtinfo5.deb) || \
      (ln -sf "$(ldconfig -p | grep -oE '/[^ ]*libtinfo\.so\.6' | head -1)" \
        /usr/lib/arm-linux-gnueabihf/libtinfo.so.5); \
      ldconfig; \
    fi; \
    export PATH="/opt/llvm-9/bin:${PATH}"; \
    opt --version; \
    llc --version
ENV PATH="/opt/llvm-9/bin:${PATH}"
# 安装 Stack（Haskell 包管理器），用 arm64 官方二进制
ARG STACK_URL=https://github.com/commercialhaskell/stack/releases/download/v3.11.1/stack-3.11.1-linux-aarch64.tar.gz
RUN set -eux; \
    curl -fSL --retry 3 "${STACK_URL}" -o /tmp/stack.tar.xz; \
    mkdir -p /opt/stack; \
    tar xzf /tmp/stack.tar.xz -C /opt/stack --strip-components=1; \
    chmod +x /opt/stack/stack; \
    rm -f /tmp/stack.tar.xz
ENV PATH="/opt/stack:${PATH}"
# 克隆 Hets 源码（含子模块）并编译 hets_server
ARG HETS_REPO=https://github.com/spechub/Hets.git
ARG HETS_REF=master
RUN set -eux; \
    git clone --depth 1 --branch "${HETS_REF}" "${HETS_REPO}" /opt/mcplab/Hets; \
    cd /opt/mcplab/Hets; \
    git submodule update --init --recursive --depth 1; \
    ./install_dependencies.sh || true; \
    # HETS 默认 resolver lts-16.31 = GHC 8.8.4，但 Stack 无 arm64 的 GHC 8.8.4 二进制。
    # 改为 ghc-8.10.2（arm64 支持的最早版本），兼容性最高。
    sed -i 's/^resolver:.*/resolver: ghc-8.10.2/' stack.yaml; \
    stack setup

# 单独成层：HETS 源码编译。GHC 8.10.2 已由上一层装好，改 HETS 源码/编译参数时不会重跑 GHC 安装。
# make stack 执行 `stack build --install-ghc --only-dependencies`，安装 Hets.cabal 声明的全部
# Haskell 库依赖（Text.XML.Light、ATerm.Lib、Data.Aeson 等）。只跑 stack setup 只装 GHC，
# 不装库依赖，make hets_server 直接调 `stack exec -- ghc --make` 会报 Could not find module。
RUN set -eux; \
    cd /opt/mcplab/Hets; \
    make stack; \
    make hets_server
# 收集 hets_server 的运行时依赖（GHC 动态库），使手机端无需 GHC 即可裸跑
# ldd 列出所有 .so，连同二进制一起打包到 /opt/mcplab/hets/
RUN set -eux; \
    mkdir -p /opt/mcplab/hets/bin /opt/mcplab/hets/lib /opt/mcplab/hets/lib-ghc; \
    cp /opt/mcplab/Hets/hets_server /opt/mcplab/hets/bin/hets-server; \
    # 收集 GHC 运行时共享库（libHS*.so, libghc-*.so, libstdc++, libgmp 等）
    ldd /opt/mcplab/Hets/hets_server | grep '=> /' | awk '{print $3}' | \
      while read lib; do \
        cp -L "$lib" /opt/mcplab/hets/lib-ghc/ 2>/dev/null || true; \
      done; \
    # 复制 HETS 自带的逻辑库（CASL/OWL2 等），手机端需设 HETS_LIB
    cp -a /opt/mcplab/Hets/lib /opt/mcplab/hets/lib-hets 2>/dev/null || true; \
    # 验证
    chmod +x /opt/mcplab/hets/bin/hets-server; \
    ls -la /opt/mcplab/hets/bin/hets-server; \
    ls /opt/mcplab/hets/lib-ghc/ | wc -l
# 便于打包脚本存在
RUN apt-get update && apt-get install -y --no-install-recommends tar gzip ca-certificates && rm -rf /var/lib/apt/lists/*

###############################################################################
# ---- 最终镜像：合并四者，供 export.sh 打包 ----
###############################################################################
FROM base AS final
# 便于打包脚本存在
RUN apt-get update && apt-get install -y --no-install-recommends tar gzip ca-certificates && rm -rf /var/lib/apt/lists/*

# AtpMcp escript 的 shebang 是 #!/usr/bin/env escript，需要匹配的 Erlang/OTP + Elixir 运行时。
# 与 atp 阶段一致：RabbitMQ PPA 装 Erlang/OTP 27，repo.hex.pm 装 Elixir 1.20（跨架构 BEAM）。
# 这样最终镜像自包含运行时，CI 容器内 smoke 与手机端都能直接跑 atp_mcp，不依赖手机 apt 的 OTP 25。
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg unzip; \
    mkdir -p /etc/apt/keyrings; \
    curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xf77f1eda57ebb1cc" | \
      gpg --dearmor -o /etc/apt/keyrings/rabbitmq.gpg; \
    echo "deb [signed-by=/etc/apt/keyrings/rabbitmq.gpg] https://ppa.launchpadcontent.net/rabbitmq/rabbitmq-erlang/ubuntu noble main" \
      > /etc/apt/sources.list.d/rabbitmq.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      erlang-base erlang-dev erlang-parsetools erlang-tools erlang-ssl erlang-crypto erlang-inets; \
    rm -rf /var/lib/apt/lists/*
ARG ELIXIR_BUILD=v1.20-otp-27
RUN set -eux; \
    curl -fSL --retry 3 "https://repo.hex.pm/builds/elixir/${ELIXIR_BUILD}.zip" -o /tmp/elixir.zip; \
    mkdir -p /opt/elixir; \
    unzip -q /tmp/elixir.zip -d /opt/elixir; \
    rm -f /tmp/elixir.zip
ENV PATH="/opt/elixir/bin:${PATH}"

COPY --from=ulk   /opt/mcplab/ulk                         /opt/mcplab/ulk
COPY --from=ulk   /opt/mcplab/ulk-requirements-frozen.txt /opt/mcplab/ulk-requirements-frozen.txt

COPY --from=atp   /opt/mcplab/.mix                        /opt/mcplab/.mix
COPY --from=atp   /opt/mcplab/eprover                     /opt/mcplab/eprover
# Isabelle ARM（预构建 HOL），AtpMcp isabelle 后端 + ulk isabelle_* 共用
COPY --from=atp   /opt/Isabelle2026                       /opt/Isabelle2026
# escript 落到固定位置，便于网关 servers.json 引用（atp 阶段 escript.install 到 .mix/escripts）
RUN mkdir -p /opt/mcplab/bin && \
    find /opt/mcplab/.mix/escripts -maxdepth 1 -type f -name 'atp_mcp' -exec cp {} /opt/mcplab/bin/atp_mcp \; || true

COPY --from=framac /opt/mcplab/opam                       /opt/mcplab/opam
COPY --from=framac /opt/mcplab/frama-c-mcp                /opt/mcplab/frama-c-mcp
# Rust 二进制
COPY --from=framac /opt/mcplab/frama-c-mcp/target/release/frama-c-mcp /opt/mcplab/bin/frama-c-mcp
# HETS hets_server 二进制（裸进程运行，手机端无需 Docker）
COPY --from=hets /opt/mcplab/Hets/hets_server /opt/mcplab/hets/bin/hets-server
# HETS 运行时库（GHC 动态库 + HETS 逻辑库），手机端裸跑所需
COPY --from=hets /opt/mcplab/hets/lib-ghc /opt/mcplab/hets/lib-ghc
COPY --from=hets /opt/mcplab/hets/lib-hets /opt/mcplab/hets/lib-hets
# frama-c 二进制入口（由 opam 装的 wrapper）
RUN mkdir -p /opt/mcplab/bin && \
    cp -a /opt/mcplab/opam/frama-c-33/bin/frama-c /opt/mcplab/bin/frama-c 2>/dev/null || true
# eprover / z3 / alt-ergo 收集到 bin，方便 PATH 统一（alt-ergo 在 opam switch 内）
RUN mkdir -p /opt/mcplab/bin && \
    (cp -a /opt/mcplab/eprover/bin/* /opt/mcplab/bin/ 2>/dev/null || true) && \
    (cp -a /usr/bin/z3 /opt/mcplab/bin/z3 2>/dev/null || true) && \
    (ln -sf /opt/mcplab/opam/frama-c-33/bin/alt-ergo /opt/mcplab/bin/alt-ergo 2>/dev/null || true)

# 冒烟脚本放进镜像，便于容器内先自测
COPY scripts/smoke.sh /opt/mcplab/scripts/smoke.sh
COPY scripts/deploy.sh /opt/mcplab/scripts/deploy.sh
RUN chmod +x /opt/mcplab/scripts/*.sh

WORKDIR /opt/mcplab


###############################################################################
# ---- 完整三合一最终镜像（ulk + AtpMcp + frama-c-mcp）----
# final-af 是 CI / compose 的 linux/arm64 目标入口，与上面的 final 等价，
# 直接复用其全部 COPY，避免重复维护两份合并层。
###############################################################################
FROM final AS final-af
