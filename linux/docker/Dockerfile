# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: pinned reproducible cross-build container for aarch64 guest binaries,
# Android NDK host bridges, Mesa Turnip KGSL, virglrenderer (7e17c8e), and rootfs images.
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG ANDROID_NDK_VERSION=r28c
ARG ANDROID_NDK_DIR_VERSION=28.2.13676358
ARG VIRGL_COMMIT=7e17c8e

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    unzip \
    xz-utils \
    bison \
    flex \
    gawk \
    make \
    cmake \
    meson \
    ninja-build \
    pkg-config \
    gcc \
    g++ \
    libc6-dev \
    gcc-aarch64-linux-gnu \
    g++-aarch64-linux-gnu \
    libc6-dev-arm64-cross \
    binutils-aarch64-linux-gnu \
    qemu-user-static \
    libwayland-bin \
    wayland-protocols \
    libvulkan-dev \
    glslang-tools \
    spirv-tools \
    python3 \
    python3-mako \
    python3-yaml \
    python3-packaging \
    e2fsprogs \
    erofs-utils \
    libarchive-tools \
    shellcheck \
    adb \
    sudo \
    && rm -rf /var/lib/apt/lists/*

# Install pinned Android NDK r28c (28.2.13676358)
ENV ANDROID_HOME=/opt/android-sdk
ENV ANDROID_NDK_HOME=/opt/android-sdk/ndk/${ANDROID_NDK_DIR_VERSION}
ENV VIRGL_PINNED_COMMIT=${VIRGL_COMMIT}
RUN mkdir -p /opt/android-sdk/ndk && \
    curl -fSL --retry 3 \
      "https://dl.google.com/android/repository/android-ndk-${ANDROID_NDK_VERSION}-linux.zip" \
      -o /tmp/ndk.zip && \
    unzip -q /tmp/ndk.zip -d /opt/android-sdk/ndk && \
    mv "/opt/android-sdk/ndk/android-ndk-${ANDROID_NDK_VERSION}" "${ANDROID_NDK_HOME}" && \
    rm -f /tmp/ndk.zip

ENV PATH="${ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/linux-x86_64/bin:${PATH}"
WORKDIR /workspace
CMD ["/bin/bash"]
