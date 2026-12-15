# SPDX-License-Identifier: Apache-2.0
# Reproducible Linux x86_64 builder for OneOS iOS (Native-EL1 virtio XNU + oneios-gunyah + oneios-tool).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git patch xz-utils zstd unzip tar file \
    build-essential clang lld llvm \
    libblocksruntime-dev \
    cmake ninja-build meson pkg-config autoconf automake libtool \
    flex bison m4 gperf python3 python3-pip python3-yaml python3-mako \
    libssl-dev libxml2-dev uuid-dev zlib1g-dev libbz2-dev liblzma-dev \
    libncurses-dev libreadline-dev libsqlite3-dev libffi-dev \
    tmux dash \
    && rm -rf /var/lib/apt/lists/*

# Build libdispatch from source (swiftlang/swift-corelibs-libdispatch) for cctools-port / ld64
RUN git clone --depth 1 --branch swift-6.0.3-RELEASE \
        https://github.com/swiftlang/swift-corelibs-libdispatch.git /tmp/libdispatch \
    && cmake -S /tmp/libdispatch -B /tmp/libdispatch/build -G Ninja \
        -DCMAKE_C_COMPILER=clang \
        -DCMAKE_CXX_COMPILER=clang++ \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DENABLE_SWIFT=OFF \
        -DBUILD_TESTING=OFF \
    && ninja -C /tmp/libdispatch/build install \
    && ldconfig \
    && rm -rf /tmp/libdispatch

# Install Rustup + targets required by OneiOS (host oneios-tool + ARM64 Android oneios-gunyah + bare-metal)
ENV RUSTUP_HOME=/opt/rustup \
    CARGO_HOME=/opt/cargo \
    PATH=/opt/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --default-toolchain 1.100.1 --profile minimal \
    && rustup target add aarch64-linux-android aarch64-unknown-none \
    && rustup component add rustfmt clippy

# Install Android NDK r28c (28.2.13676358) matching OneiOS docs/building.md
ENV ANDROID_NDK_HOME=/opt/android-ndk \
    NDK=/opt/android-ndk

RUN curl -fsSL https://dl.google.com/android/repository/android-ndk-r28c-linux.zip -o /tmp/ndk.zip \
    && unzip -q /tmp/ndk.zip -d /opt \
    && mv /opt/android-ndk-r28c /opt/android-ndk \
    && rm -f /tmp/ndk.zip

RUN apt-get update && apt-get install -y --no-install-recommends \
    libbsd-dev lsb-release wget gnupg software-properties-common \
    && curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | gpg --dearmor -o /usr/share/keyrings/llvm.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/llvm.gpg] http://apt.llvm.org/noble/ llvm-toolchain-noble-23 main" \
        > /etc/apt/sources.list.d/llvm-23.list \
    && apt-get update && apt-get install -y --no-install-recommends \
        clang-23 lld-23 llvm-23 \
    && for tool in clang clang++ lld ld.lld dsymutil llvm-dsymutil llvm-ar llvm-nm llvm-ranlib llvm-strip llvm-objcopy llvm-lipo llvm-config; do \
        if [ -x "/usr/bin/${tool}-23" ]; then ln -sf "/usr/bin/${tool}-23" "/usr/local/bin/${tool}"; fi; \
    done \
    && rm -rf /var/lib/apt/lists/*

# Components for iOS userland Metal plugin (Turnip + metal2vulkan-rt + ld64-tapi)
RUN apt-get update && apt-get install -y --no-install-recommends patchelf glslang-tools \
    && rm -rf /var/lib/apt/lists/* \
    && pip3 install --no-cache-dir --break-system-packages 'meson==1.12.1' \
    && for tool in llvm-as llvm-dis opt llc; do \
        if [ -x "/usr/bin/${tool}-23" ]; then ln -sf "/usr/bin/${tool}-23" "/usr/local/bin/${tool}"; fi; \
    done \
    && if [ -x /opt/android-ndk/shader-tools/linux-x86_64/glslc ]; then \
        ln -sf /opt/android-ndk/shader-tools/linux-x86_64/glslc /usr/local/bin/glslc; \
    fi \
    && rustup toolchain install nightly-2026-11-03 --profile minimal -c rust-src \
    && rustup component add rust-src

# Additional pinned toolchains & host utilities for 100% containerized builds:
# - Rust 1.85.1 + aarch64-linux-android + aarch64-unknown-none-softfloat + libclang-dev (crosvm + droidvm-shim)
# - gcc-aarch64-linux-gnu + nasm + acpica-tools (edk2-gunyah, UniXNU.efi, DarwinBoot.efi)
# - dosfstools + mtools + openssl + bc + cpio (FAT32 UEFI boot disk & VerifiedRoot signing)
RUN apt-get update && apt-get install -y --no-install-recommends \
        libclang-dev gcc-aarch64-linux-gnu g++-aarch64-linux-gnu \
        nasm acpica-tools dosfstools mtools openssl bc cpio \
    && rm -rf /var/lib/apt/lists/* \
    && rustup toolchain install 1.85.1 --profile minimal \
        --target aarch64-linux-android \
        --target aarch64-unknown-none-softfloat \
    && for tool in llvm-lib llvm-rc lld-link; do \
        if [ -x "/usr/bin/${tool}-23" ]; then ln -sf "/usr/bin/${tool}-23" "/usr/local/bin/${tool}"; fi; \
    done \
    && chmod -R a+rX /opt/rustup /opt/cargo /opt/android-ndk

WORKDIR /work
