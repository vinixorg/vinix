# SPDX-License-Identifier: GPL-2.0-or-later
FROM ubuntu:24.04

LABEL org.opencontainers.image.title="Vinix build environment" \
      org.opencontainers.image.source="https://github.com/vinixorg/vinix" \
      org.opencontainers.image.licenses="GPL-2.0-or-later"

RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential clang lld llvm libarchive-dev ca-certificates curl git && \
    rm -rf /var/lib/apt/lists/*

# Use the same compiler and standard library as the kernel and utility CI builds.
COPY tools/m1-wifi/get-v.sh /opt/vinix-tools/get-v.sh
RUN sh /opt/vinix-tools/get-v.sh /opt/vinix-tools/v-kernel

ENV PATH=/opt/vinix-tools/v-kernel:$PATH
RUN install -d -o ubuntu -g ubuntu /src
USER ubuntu
WORKDIR /src
CMD ["bash"]
