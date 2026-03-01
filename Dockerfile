# Multi-arch Dockerfile for MTProxy (supports linux/arm64 and linux/amd64)
FROM ubuntu:22.04 AS builder

# Install build dependencies
RUN apt-get update && apt-get install -y \
    build-essential \
    libssl-dev \
    zlib1g-dev \
    git \
    curl \
    perl \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src

# Build a static OpenSSL (the Makefile links against /usr/local/openssl-static)
ARG OPENSSL_VERSION=1.1.1w
RUN curl -OL https://www.openssl.org/source/openssl-${OPENSSL_VERSION}.tar.gz \
    && tar -xzf openssl-${OPENSSL_VERSION}.tar.gz \
    && cd openssl-${OPENSSL_VERSION} \
    && ./config no-shared no-zlib --prefix=/usr/local/openssl-static \
    && make -j$(nproc) \
    && make install_sw \
    && cd .. \
    && rm -rf openssl-${OPENSSL_VERSION} openssl-${OPENSSL_VERSION}.tar.gz

# Copy source code
COPY . .

# Build mtproto-proxy, setting ARCH appropriately per platform.
# ARM64 uses -march=armv8-a (Makefile default); AMD64 overrides to -march=x86-64.
ARG TARGETARCH
RUN if [ "$TARGETARCH" = "amd64" ]; then \
        make clean && make -j$(nproc) ARCH="-march=x86-64"; \
    else \
        make clean && make -j$(nproc); \
    fi

# ---------------------------------------------------------------------------
# Runtime image
# ---------------------------------------------------------------------------
FROM ubuntu:22.04

RUN apt-get update && apt-get install -y --no-install-recommends \
    libssl3 \
    zlib1g \
    curl \
    ca-certificates \
    xxd \
    && rm -rf /var/lib/apt/lists/*

# Unprivileged user for the proxy process
RUN useradd -r -s /bin/false mtproxy

WORKDIR /opt/mtproxy

# Copy binary from builder
COPY --from=builder /src/objs/bin/mtproto-proxy /opt/mtproxy/
RUN chmod +x /opt/mtproxy/mtproto-proxy

# Startup script ---------------------------------------------------------
COPY <<'SCRIPT' /opt/mtproxy/start.sh
#!/bin/bash
set -e

# Download proxy secret if not exists
if [ ! -f proxy-secret ]; then
    echo "Downloading proxy secret..."
    curl -s https://core.telegram.org/getProxySecret -o proxy-secret
fi

# Download proxy config if not exists or older than 1 day
if [ ! -f proxy-multi.conf ] || [ $(find proxy-multi.conf -mtime +1 | wc -l) -gt 0 ]; then
    echo "Downloading proxy config..."
    curl -s https://core.telegram.org/getProxyConfig -o proxy-multi.conf
fi

# Generate secret if not provided
if [ -z "$SECRET" ]; then
    echo "No SECRET provided, generating one..."
    SECRET=$(head -c 16 /dev/urandom | xxd -ps)
    export SECRET
    echo "Generated secret: $SECRET"
fi

# Default values
PORT=${PORT:-443}
STATS_PORT=${STATS_PORT:-8888}
WORKERS=${WORKERS:-1}
MAX_CONNECTIONS=${MAX_CONNECTIONS:-60000}

# Detect container-local IPv4 for NAT
LOCAL_IP=$(hostname -I | awk '{print $1}')
EXTERNAL_IP=${EXTERNAL_IP:-}

NAT_INFO_ARGS=""
if [ -n "$EXTERNAL_IP" ] && [ -n "$LOCAL_IP" ]; then
    NAT_INFO_ARGS="--nat-info $LOCAL_IP:$EXTERNAL_IP"
fi

# Build command
CMD="./mtproto-proxy -p $STATS_PORT -H $PORT -S $SECRET -c $MAX_CONNECTIONS --http-stats $NAT_INFO_ARGS"

if [ -n "${PROXY_TAG:-}" ]; then
    CMD="$CMD -P $PROXY_TAG"
fi

if [ "${RANDOM_PADDING:-}" = "true" ]; then
    CMD="$CMD -R"
fi

if [ -n "${EE_DOMAIN:-}" ]; then
    CMD="$CMD -D $EE_DOMAIN"
fi

CMD="$CMD --aes-pwd proxy-secret proxy-multi.conf -M $WORKERS -u mtproxy $@"

echo "Starting MTProxy: $CMD"
exec $CMD
SCRIPT
RUN chmod +x /opt/mtproxy/start.sh

EXPOSE 443 8888

ENTRYPOINT ["/opt/mtproxy/start.sh"]
