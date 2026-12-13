# ---------- 第一阶段：裁剪llvm ----------
# 裁剪llvm:
# 1. clang, clang++ (instead of gcc, g++)
# 2. lld, llvm-ar (instead of ld, ar)
# 3. libc++ (instead of libstdc++)
# 4. libc++abi, libunwind, compiler-rt (instead of libgcc_s, libgcc)
# 5. extra tools: clangd, clang-format, llvm-cov, lldb

FROM debian:12 AS llvm

# Dockerfile(BuildKit)内置参数
ARG TARGETPLATFORM

# install package: wget, tar(xz)
RUN apt-get update > /dev/null && \
    apt-get install -y --no-install-recommends wget ca-certificates xz-utils > /dev/null

# install LLVM
ARG LLVM_VERSION=22.1.8
ARG CLANG=clang-22

RUN case "$TARGETPLATFORM" in \
      "linux/amd64") LLVM_URL="https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VERSION}/LLVM-${LLVM_VERSION}-Linux-X64.tar.xz" ;; \
      "linux/arm64") LLVM_URL="https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VERSION}/LLVM-${LLVM_VERSION}-Linux-ARM64.tar.xz" ;; \
      *) echo "Unsupported platform: $TARGETPLATFORM" && exit 1 ;; \
    esac && \
    wget -q "$LLVM_URL" -O llvm.tar.xz
RUN mkdir -p /llvm && tar -xvf llvm.tar.xz -C /llvm --strip-components=1 >/dev/null

# stage dir
ARG LLVM_STAGE_DIR=/stage
RUN mkdir -p $LLVM_STAGE_DIR/bin $LLVM_STAGE_DIR/lib $LLVM_STAGE_DIR/include

# ---- 裁剪llvm ----
# clang
RUN cp /llvm/bin/$CLANG $LLVM_STAGE_DIR/bin
RUN find /llvm -type l -exec sh -c '[ "$(readlink -f "$1")" = "/llvm/bin/$CLANG" ]  && echo "$1"' _ {} \; |xargs -I {} cp -P {} $LLVM_STAGE_DIR/bin

# lld, llvm-ar
RUN cp /llvm/bin/lld /llvm/bin/llvm-ar $LLVM_STAGE_DIR/bin
RUN find /llvm -type l -exec sh -c '[ "$(readlink -f "$1")" = "/llvm/bin/lld" ]     && echo "$1"' _ {} \; |xargs -I {} cp -P {} $LLVM_STAGE_DIR/bin

RUN find /llvm -type l -exec sh -c '[ "$(readlink -f "$1")" = "/llvm/bin/llvm-ar" ] && echo "$1"' _ {} \; |xargs -I {} cp -P {} $LLVM_STAGE_DIR/bin

# libc++
RUN find /llvm -name "libc++.a"      |xargs -I {} cp {} $LLVM_STAGE_DIR/lib
RUN cp -R /llvm/include/c++ $LLVM_STAGE_DIR/include
RUN find /llvm -name "__config_site" |xargs -I {} cp {} $LLVM_STAGE_DIR/include

# libunwind, libc++abi
RUN find /llvm -name "libc++abi.a"   |xargs -I {} cp {} $LLVM_STAGE_DIR/lib
RUN find /llvm -name "libunwind.a"   |xargs -I {} cp {} $LLVM_STAGE_DIR/lib

# compiler-rt && clang lib depence
RUN cp -R /llvm/lib/clang $LLVM_STAGE_DIR/lib

# tools: llvm-objcopy, llvm-strip, llvm-objdump: generate debug symbol
RUN cp \
    /llvm/bin/llvm-objcopy \
    /llvm/bin/llvm-strip \
    /llvm/bin/llvm-objdump \
    $LLVM_STAGE_DIR/bin

# tools: llvm-addr2line, llvm-readelf: debug symbol analysis
RUN cp \
    /llvm/bin/llvm-addr2line \
    /llvm/bin/llvm-readelf \
    $LLVM_STAGE_DIR/bin

# extra tools: clangd, clang-format
RUN cp \
    /llvm/bin/clangd \
    /llvm/bin/clang-format \
    $LLVM_STAGE_DIR/bin

# extra tools: llvm-cov (coverage report)
RUN cp /llvm/bin/llvm-cov $LLVM_STAGE_DIR/bin
RUN cp /llvm/bin/llvm-profdata $LLVM_STAGE_DIR/bin

# extra tools: lldb
RUN cp /llvm/bin/lldb $LLVM_STAGE_DIR/bin
RUN cp /llvm/bin/lldb-server $LLVM_STAGE_DIR/bin
RUN find /llvm -name "liblldb.so*" -exec cp -P {} $LLVM_STAGE_DIR/lib \;

# clang++.cfg
RUN cat > $LLVM_STAGE_DIR/bin/clang++.cfg <<'EOF'
# C++ standard library
-std=c++23
-stdlib=libc++

# Linker
-fuse-ld=lld

# Compiler runtime
-rtlib=compiler-rt

# Additional runtime libraries
$-lc++abi
$-lunwind
EOF

# clang.cfg
RUN cat > $LLVM_STAGE_DIR/bin/clang.cfg <<'EOF'
# Linker
-fuse-ld=lld

# Compiler runtime
-rtlib=compiler-rt
EOF

# ---------- 第二阶段：构建最小C++编译环境 ----------
FROM debian:12 AS builder-basic

# clang
COPY --from=llvm /stage/bin /usr/bin
COPY --from=llvm /stage/lib /usr/lib
COPY --from=llvm /stage/include /usr/include

RUN apt-get update > /dev/null && \
    # fix lld
    apt-get install -y --no-install-recommends libxml2 > /dev/null && \
    # fix lldb
    apt-get install -y --no-install-recommends libncurses6 libpython3.11 libedit2 > /dev/null && \
    # install libc
    apt-get install -y --no-install-recommends libc6-dev > /dev/null && \
    # install uuid (qykernel, qyserver 需要)
    apt-get install -y --no-install-recommends uuid-dev > /dev/null && \
    # extra tools: git
    apt-get install -y --no-install-recommends git >/dev/null && \
    # 减少git提示信息
    git config --global advice.detachedHead false && \
    # install libpq-dev
    apt-get install -y --no-install-recommends libpq-dev > /dev/null


# ---------- 第三阶段：构建编译环境 ----------
# 编译结果放在/usr/local中

FROM builder-basic AS compiler

# Dockerfile(BuildKit)内置参数
ARG TARGETPLATFORM

# 编译阶段临时需要的工具
RUN apt-get install -y --no-install-recommends wget ca-certificates unzip > /dev/null

# ---- CMake ----
ARG CMAKE_VERSION=3.31.8

RUN case "$TARGETPLATFORM" in \
      "linux/amd64") CMAKE_URL="https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/cmake-${CMAKE_VERSION}-linux-x86_64.sh" ;; \
      "linux/arm64") CMAKE_URL="https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/cmake-${CMAKE_VERSION}-linux-aarch64.sh" ;; \
      *) echo "Unsupported platform: $TARGETPLATFORM" && exit 1 ;; \
    esac && \
    wget -q "$CMAKE_URL" -O cmake.sh
RUN chmod +x cmake.sh
RUN ./cmake.sh --skip-license --prefix=/usr/local >/dev/null

# ---- ninja ----
ARG NINJA_VERSION=v1.13.1

RUN case "$TARGETPLATFORM" in \
      "linux/amd64") NINJA_URL="https://github.com/ninja-build/ninja/releases/download/${NINJA_VERSION}/ninja-linux.zip" ;; \
      "linux/arm64") NINJA_URL="https://github.com/ninja-build/ninja/releases/download/${NINJA_VERSION}/ninja-linux-aarch64.zip" ;; \
      *) echo "Unsupported platform: $TARGETPLATFORM" && exit 1 ;; \
    esac && \
    wget -q "$NINJA_URL" -O ninja.zip
RUN unzip ninja.zip >/dev/null
RUN chmod +x ninja && mv ninja /usr/local/bin


# ---------- 第四阶段：编译第三方库 ----------

# CMAKE Command
ARG BUILD="cmake -S . -B build -G Ninja -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_CXX_STANDARD=20 -DCMAKE_INSTALL_MESSAGE=NEVER"

# ---- Protobuf (动态库) ----
RUN git clone --branch v31.1 --depth 1 https://github.com/protocolbuffers/protobuf.git /protobuf > /dev/null
RUN cd /protobuf && git submodule update --init --recursive
RUN cd /protobuf && $BUILD -Dprotobuf_BUILD_SHARED_LIBS=ON -Dprotobuf_BUILD_TESTS=OFF > /dev/null
RUN cd /protobuf && cmake --build build -j$(nproc) > /dev/null
RUN cd /protobuf && cmake --install build > /dev/null

# ---- PostgreSQL C++ Client ----
RUN git clone --branch 7.10.1 --depth 1 https://github.com/jtv/libpqxx.git /libpqxx > /dev/null
RUN cd /libpqxx && $BUILD -DBUILD_SHARED_LIBS=off -DSKIP_BUILD_TEST=on -DBUILD_DOC=off > /dev/null
RUN cd /libpqxx && cmake --build build -j$(nproc) > /dev/null
RUN cd /libpqxx && cmake --install build > /dev/null

# ---- spdlog ----
RUN git clone --branch v1.15.3 --depth 1 https://github.com/gabime/spdlog.git /spdlog > /dev/null
RUN cd /spdlog && $BUILD -DSPDLOG_BUILD_SHARED=OFF -DSPDLOG_BUILD_EXAMPLE=OFF > /dev/null
RUN cd /spdlog && cmake --build build -j$(nproc) > /dev/null
RUN cd /spdlog && cmake --install build > /dev/null

# ---- hiredis ----
RUN git clone --branch v1.3.0 --depth 1 https://github.com/redis/hiredis.git /hiredis > /dev/null
RUN cd /hiredis && $BUILD -DBUILD_SHARED_LIBS=OFF -DDISABLE_TESTS=ON > /dev/null
RUN cd /hiredis && cmake --build build -j$(nproc) > /dev/null
RUN cd /hiredis && cmake --install build > /dev/null

# ---- redis-plus-plus ----
RUN git clone --branch 1.3.14 --depth 1 https://github.com/sewenew/redis-plus-plus.git /rpp > /dev/null
RUN cd /rpp && $BUILD -DREDIS_PLUS_PLUS_BUILD_SHARED=OFF -DREDIS_PLUS_PLUS_BUILD_TEST=OFF > /dev/null
RUN cd /rpp && cmake --build build -j$(nproc) > /dev/null
RUN cd /rpp && cmake --install build > /dev/null

# ---- boost (header only) ----
RUN wget https://archives.boost.io/release/1.92.0/source/boost_1_92_0.tar.gz -O /tmp/boost.tar.gz >/dev/null
RUN tar -zxf /tmp/boost.tar.gz -C /tmp >/dev/null
RUN cp -r /tmp/boost_*/boost /usr/local/include/

# ---- tomlplusplus ----
RUN git clone --branch v3.4.0 --depth 1 https://github.com/marzer/tomlplusplus.git /tomlplusplus > /dev/null
RUN cd /tomlplusplus && $BUILD -DBUILD_SHARED_LIBS=OFF > /dev/null
RUN cd /tomlplusplus && cmake --build build -j$(nproc) > /dev/null
RUN cd /tomlplusplus && cmake --install build > /dev/null

# ---- GoogleTest ----
RUN git clone --branch v1.16.0 --depth 1 https://github.com/google/googletest.git /googletest > /dev/null
RUN cd /googletest && $BUILD -DBUILD_SHARED_LIBS=OFF -DINSTALL_GTEST=ON > /dev/null
RUN cd /googletest && cmake --build build -j$(nproc) > /dev/null
RUN cd /googletest && cmake --install build > /dev/null

# ---------- 第五阶段：发布 ----------
FROM builder-basic

# 获取compiler的结果
COPY --from=compiler /usr/local/bin /usr/local/bin
COPY --from=compiler /usr/local/lib /usr/local/lib
COPY --from=compiler /usr/local/include /usr/local/include
COPY --from=compiler /usr/local/share /usr/local/share

RUN apt-get update > /dev/null && \
    apt-get install -y --no-install-recommends ca-certificates wget > /dev/null && \
    install -m 0755 -d /etc/apt/keyrings && \
    wget -qO /etc/apt/keyrings/docker.asc https://download.docker.com/linux/debian/gpg && \
    chmod a+r /etc/apt/keyrings/docker.asc && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo ${VERSION_CODENAME}) stable" > /etc/apt/sources.list.d/docker.list && \
    apt-get update > /dev/null && \
    apt-get install -y --no-install-recommends docker-ce-cli docker-buildx-plugin > /dev/null && \
    rm -rf /var/lib/apt/lists/*
