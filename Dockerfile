# Multi-stage build for optimized APT server
FROM nginx:alpine

# Maintainer information
LABEL maintainer="Gochu APT Server"
LABEL description="Custom APT repository server with auto-sync capabilities"
LABEL version="2.0.0"

# Install necessary tools in a single layer
RUN apk add --no-cache \
    dpkg \
    dpkg-dev \
    curl \
    wget \
    tar \
    zstd \
    gnupg \
    jq \
    bash \
    coreutils \
    findutils \
    grep \
    sed \
    && rm -rf /var/cache/apk/*

# Install distro-info-data for automatic distribution detection
# Note: Not available in Alpine, we'll fetch from Debian
RUN wget -q -O /tmp/distro-info-data.deb http://ftp.debian.org/debian/pool/main/d/distro-info-data/distro-info-data_0.60_all.deb 2>/dev/null || true \
    && if [ -f /tmp/distro-info-data.deb ]; then \
        dpkg-deb -x /tmp/distro-info-data.deb /tmp/distro-info && \
        mkdir -p /usr/share/distro-info && \
        cp /tmp/distro-info/usr/share/distro-info/* /usr/share/distro-info/ 2>/dev/null || true && \
        rm -rf /tmp/distro-info /tmp/distro-info-data.deb; \
    fi

# Create necessary directories
RUN mkdir -p /usr/share/nginx/html/packages \
    && mkdir -p /var/log \
    && mkdir -p /tmp

# Remove default Nginx pages
RUN rm -f /usr/share/nginx/html/index.html /usr/share/nginx/html/50x.html

# Copy configuration files
COPY nginx.conf /etc/nginx/nginx.conf
COPY entrypoint.sh /entrypoint.sh

# Set proper permissions
RUN chmod +x /entrypoint.sh \
    && chown -R nginx:nginx /usr/share/nginx/html/packages

# Environment variables
ENV SYNC_INTERVAL=300 \
    KEEP_VERSIONS=3 \
    LOG_FILE=/var/log/apt-server.log

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD wget --quiet --tries=1 --spider http://localhost/health.json || exit 1

# Expose HTTP port
EXPOSE 80

# Volume for persistent package storage
VOLUME ["/usr/share/nginx/html/packages"]

# Set custom entrypoint
ENTRYPOINT ["/entrypoint.sh"]
CMD ["nginx", "-g", "daemon off;"]
