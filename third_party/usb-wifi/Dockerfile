FROM ubuntu:22.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    gcc gcc-x86-64-linux-gnu libc6-dev libc6-dev-amd64-cross make bc xz-utils e2fsprogs kmod ca-certificates \
    && rm -rf /var/lib/apt/lists/*
