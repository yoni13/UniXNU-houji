FROM docker.io/library/ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      python3 llvm clang lld mtools git ca-certificates xz-utils zstd file bash openssl \
      device-tree-compiler cmake ninja-build make unzip cpio \
    && rm -rf /var/lib/apt/lists/*
