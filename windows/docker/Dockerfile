# SPDX-License-Identifier: Apache-2.0
# OneOS Windows: pinned reproducible build container for edk2-gunyah UEFI firmware
# and Droid-VM/crosvm (aarch64-linux-android / Gunyah + PCIe ECAM).
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG RUST_VERSION=1.85.1

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    patch \
    make \
    gcc \
    g++ \
    libc6-dev \
    uuid-dev \
    acpica-tools \
    python3 \
    gcc-aarch64-linux-gnu \
    binutils-aarch64-linux-gnu \
    && rm -rf /var/lib/apt/lists/*

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl \
    pkg-config \
    clang \
    libclang-dev \
    llvm-dev \
    mtools \
    gdisk \
    dosfstools \
    && rm -rf /var/lib/apt/lists/*

ENV RUSTUP_HOME=/opt/rustup \
    CARGO_HOME=/opt/cargo \
    PATH=/opt/cargo/bin:${PATH}

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --default-toolchain ${RUST_VERSION} --profile minimal \
    && rustup target add --toolchain ${RUST_VERSION} aarch64-linux-android aarch64-unknown-linux-gnu \
    && chmod -R a+rX /opt/rustup /opt/cargo

RUN rustup target add --toolchain ${RUST_VERSION} aarch64-unknown-none-softfloat \
    && chmod -R a+rX /opt/rustup /opt/cargo

RUN apt-get update && apt-get install -y --no-install-recommends \
    meson \
    ninja-build \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /workspace
CMD ["/bin/bash"]
