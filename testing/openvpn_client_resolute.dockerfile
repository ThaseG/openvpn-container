# ============================================
# Stage 1: Build OpenSSL and OpenVPN from source
# ============================================

FROM ubuntu:resolute AS openvpn-builder

ENV DEBIAN_FRONTEND=noninteractive
ENV OPENVPN_VERSION=v2.7.10
ENV OPENSSL_VERSION=openssl-4.1.1
ENV OPENSSL_PREFIX=/opt/openssl

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
    build-essential \
    autoconf \
    automake \
    python3-docutils \
    libtool \
    perl \
    liblzo2-dev \
    liblz4-dev \
    libpam0g-dev \
    libpkcs11-helper1-dev \
    libcap-ng-dev \
    libnl-3-dev \
    libnl-genl-3-dev \
    pkg-config \
    ca-certificates \
    git \
    && apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Build OpenSSL from the upstream GitHub tag
RUN git clone --depth 1 --branch ${OPENSSL_VERSION} https://github.com/openssl/openssl.git /tmp/openssl && \
    cd /tmp/openssl && \
    ./Configure \
        --prefix=${OPENSSL_PREFIX} \
        --openssldir=${OPENSSL_PREFIX}/ssl \
        --libdir=lib \
        shared no-tests no-docs \
        "-Wl,-rpath,${OPENSSL_PREFIX}/lib" && \
    make -j$(nproc) && \
    make install_sw install_ssldirs && \
    rm -rf /tmp/openssl ${OPENSSL_PREFIX}/lib/*.a && \
    ${OPENSSL_PREFIX}/bin/openssl version -a

# Build OpenVPN against that OpenSSL
RUN git clone --depth 1 --branch ${OPENVPN_VERSION} https://github.com/OpenVPN/openvpn.git /tmp/openvpn && \
    cd /tmp/openvpn && \
    autoreconf -vi && \
    ./configure \
        OPENSSL_CFLAGS="-I${OPENSSL_PREFIX}/include" \
        OPENSSL_LIBS="-L${OPENSSL_PREFIX}/lib -lssl -lcrypto" \
        LDFLAGS="-Wl,-rpath,${OPENSSL_PREFIX}/lib" && \
    make -j$(nproc) && \
    make install && \
    ldd /usr/local/sbin/openvpn | grep -q "${OPENSSL_PREFIX}/lib/libssl" && \
    /usr/local/sbin/openvpn --version | head -n 2 && \
    rm -rf /tmp/openvpn

# ============================================
# Stage 2: Client image
# ============================================

FROM ubuntu:resolute

# Set environment variables to avoid interactive prompts during package installation
ENV DEBIAN_FRONTEND=noninteractive

# Update package list and install required packages
# (OpenVPN runtime libraries instead of the distro openvpn package)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
    ca-certificates \
    liblzo2-2 \
    liblz4-1 \
    libpam0g \
    libpkcs11-helper1t64 \
    libcap-ng0 \
    libnl-3-200 \
    libnl-genl-3-200 \
    net-tools \
    tcpdump \
    ethtool \
    iputils-ping \
    iproute2 \
    curl \
    wget \
    vim \
    nano \
    ssh \
    sudo \
    iptables \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Copy OpenSSL and OpenVPN built from source
COPY --from=openvpn-builder /opt/openssl/bin /opt/openssl/bin
COPY --from=openvpn-builder /opt/openssl/lib /opt/openssl/lib
COPY --from=openvpn-builder /opt/openssl/ssl /opt/openssl/ssl
COPY --from=openvpn-builder /usr/local/sbin/openvpn /usr/local/sbin/openvpn
RUN rm -rf /opt/openssl/lib/pkgconfig /opt/openssl/ssl/certs && \
    ln -s /etc/ssl/certs /opt/openssl/ssl/certs && \
    ln -s /opt/openssl/bin/openssl /usr/local/bin/openssl && \
    openssl version && \
    openvpn --version | head -n 1

# Create a non-root user for running OpenVPN
RUN groupadd openvpn
RUN useradd -m -s /bin/bash openvpn -g openvpn

# Ensure /dev/net/tun exists
RUN mkdir -p /dev/net && \
    mknod /dev/net/tun c 10 200 && \
    chmod 666 /dev/net/tun

# Allow the openvpn user to execute sudo commands without password
RUN echo 'openvpn ALL=(ALL) NOPASSWD:ALL' >> /etc/sudoers

# Switch to the openvpn user
USER openvpn

# Create directory for OpenVPN configuration & logs
RUN mkdir -p /home/openvpn/config
RUN mkdir -p /home/openvpn/logs

# Set the working directory
WORKDIR /home/openvpn

# Send logs from openvpn to stdout
RUN ln -sf /dev/stdout /home/openvpn/logs/openvpn-client.log

# Copy the reload script to the container
COPY --chown=openvpn:openvpn testing/reload-client-resolute.sh /home/openvpn/reload-client-resolute.sh

# Ensure the script is executable
RUN chmod +x /home/openvpn/reload-client-resolute.sh

# Set the entrypoint to the script
ENTRYPOINT ["/home/openvpn/reload-client-resolute.sh"]
