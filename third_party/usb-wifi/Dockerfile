# Pin linux/arm64 so gcc-11-x86-64-linux-gnu (11.4.0-1ubuntu1~22.04.4cross1) produces
# bit-identical .comment sections and SHA-256 digests on both arm64 and x86_64 hosts.
FROM --platform=linux/arm64 ubuntu:22.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    gcc gcc-x86-64-linux-gnu libc6-dev libc6-dev-amd64-cross make bc xz-utils e2fsprogs kmod ca-certificates \
    && rm -rf /var/lib/apt/lists/*
