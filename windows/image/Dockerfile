# SPDX-License-Identifier: Apache-2.0
# OneOS Windows: pinned Linux container for Windows 11 ARM64 unattended installer
# generation and offline ESP BCD testsigning patching (hivex + wimlib + GPT/FAT32).
# Credits: Droid-VM/win11-arm64-image-builder (hivex/wimlib pipeline).
FROM debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    perl \
    python3 \
    openssl \
    unzip \
    libwin-hivex-perl \
    wimtools \
    xorriso \
    dosfstools \
    mtools \
    gdisk \
    fdisk \
    kpartx \
    mount \
    qemu-utils \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /workspace
CMD ["/bin/bash"]
