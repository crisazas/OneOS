# SPDX-License-Identifier: Apache-2.0
# OneOS Windows: pinned reproducible build container for edk2-gunyah UEFI firmware
# (and future Gunyah crosvm host builds).
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive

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

WORKDIR /workspace
CMD ["/bin/bash"]
