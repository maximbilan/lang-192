#!/usr/bin/env bash
# Pinned toolchains on Ubuntu 24.04 aarch64 (run as root). Same versions and
# command names on the agents' dev box and on the 192-core benchmark box.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
T=/opt/lang192
mkdir -p $T/bin

apt-get update
apt-get install -y build-essential curl git unzip xz-utils lbzip2 numactl time jq rsync \
  lsb-release wget software-properties-common gnupg \
  binutils libc6-dev libcurl4-openssl-dev libedit2 libgcc-13-dev libpython3-dev \
  libsqlite3-0 libstdc++-13-dev libxml2-dev libncurses-dev libz3-dev pkg-config tzdata zlib1g-dev

# C: clang 21 from apt.llvm.org
curl -fsSL https://apt.llvm.org/llvm.sh -o /tmp/llvm.sh
bash /tmp/llvm.sh 21
ln -sf /usr/bin/clang-21 $T/bin/cc
ln -sf /usr/bin/clang-21 $T/bin/clang

# Rust 1.100.1
export RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo
curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.100.1 --no-modify-path
chmod -R a+rX /opt/rustup /opt/cargo
for b in cargo rustc; do
  printf '#!/bin/sh\nexport RUSTUP_HOME=/opt/rustup\nexec /opt/cargo/bin/%s "$@"\n' $b > $T/bin/$b; chmod +x $T/bin/$b
done

# Go 1.27.4
curl -fsSL https://go.dev/dl/go1.27.4.linux-arm64.tar.gz | tar -C $T -xz
ln -sf $T/go/bin/go $T/bin/go

# Zig 0.17.1
curl -fsSL https://ziglang.org/download/0.17.1/zig-aarch64-linux-0.17.1.tar.xz | tar -C $T -xJ
ln -sf $T/zig-aarch64-linux-0.17.1/zig $T/bin/zig

# Swift 6.4.2
curl -fsSL https://download.swift.org/swift-6.4.2-release/ubuntu2404-aarch64/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE-ubuntu24.04-aarch64.tar.gz | tar -C $T -xz
for b in swift swiftc; do ln -sf $T/swift-6.4.2-RELEASE-ubuntu24.04-aarch64/usr/bin/$b $T/bin/$b; done

# Java: Temurin JDK 25.0.5.1+2
mkdir -p $T/jdk
curl -fsSL "https://api.adoptium.net/v3/binary/version/jdk-25.0.5.1%2B2/linux/aarch64/jdk/hotspot/normal/eclipse" | tar -C $T/jdk --strip-components=1 -xz
for b in java javac jar; do ln -sf $T/jdk/bin/$b $T/bin/$b; done

# Node.js 26.14.0
curl -fsSL https://nodejs.org/dist/v26.14.0/node-v26.14.0-linux-arm64.tar.xz | tar -C $T -xJ
ln -sf $T/node-v26.14.0-linux-arm64/bin/node $T/bin/node

# Python 3.15.2, with and without the GIL (python-build-standalone via uv)
curl -fsSL https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=$T/uv sh
UV_PYTHON_INSTALL_DIR=$T/python $T/uv/uv python install 3.15.2 3.15.2t
ln -sf "$(UV_PYTHON_INSTALL_DIR=$T/python $T/uv/uv python find 3.15.2)" $T/bin/python3.15
ln -sf "$(UV_PYTHON_INSTALL_DIR=$T/python $T/uv/uv python find 3.15.2t)" $T/bin/python3.15t
chmod -R a+rX $T

cat > /etc/profile.d/lang192.sh <<EOF
export PATH=$T/bin:\$PATH
EOF

export PATH=$T/bin:$PATH
for c in cc rustc cargo go zig swiftc java javac node python3.15 python3.15t; do
  printf "%-12s %s\n" $c "$( ($c --version 2>/dev/null || $c version) 2>&1 | head -1)"
done | tee $T/VERSIONS.txt
python3.15t -c "import sys; assert not sys._is_gil_enabled()"
python3.15 -c "import sys; assert sys._is_gil_enabled()"
echo SETUP-OK
