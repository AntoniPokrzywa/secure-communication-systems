#!/usr/bin/env bash
# =============================================================================
# setup_client.sh  -  test-client (192.168.56.20)
# Installs the tools, adds the /etc/hosts entry, imports rootCA.crt into the
# system trust store and (optionally) builds curl with HTTP/3.
#   sudo ROOT_CA_SRC=/tmp/rootCA.crt ./setup_client.sh
#   (or ROOT_CA_SRC=user@192.168.56.10:/opt/tls-poc/pki/rootCA.crt)
# Build curl with HTTP/3 (a few minutes):  BUILD_CURL_H3=1 (default 1)
# =============================================================================
set -euo pipefail

BASE="/opt/tls-poc"
SERVER_IP="192.168.56.10"
DOMAIN="poc.local"
ROOT_CA_SRC="${ROOT_CA_SRC:-/tmp/rootCA.crt}"
BUILD_CURL_H3="${BUILD_CURL_H3:-1}"
OPENSSL_VERSION="${OPENSSL_VERSION:-3.5.9}"
CURL_VERSION="${CURL_VERSION:-8.16.0}"

[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)."; exit 1; }
log() { echo -e "\n\033[1;32m[+] $*\033[0m"; }

mkdir -p "$BASE"/{src,pki,tools}

# ---- 1. Packages ------------------------------------------------------------
log "Installing tools"
export DEBIAN_FRONTEND=noninteractive
# tshark: do not ask whether non-root users may capture packets
echo "wireshark-common wireshark-common/install-setuid boolean true" | debconf-set-selections || true
# right after the VM boots apt can be busy (cloud-init, unattended-upgrades) - wait instead of failing
for _ in $(seq 30); do apt-get update -y && break; echo "apt is busy, waiting 10 s..."; sleep 10; done
apt-get -o DPkg::Lock::Timeout=300 install -y nmap sslscan openssl curl nghttp2-client tshark iproute2 \
    dsniff mitmproxy sysstat git jq bc dnsutils iptables openssh-client \
    build-essential pkg-config perl libnghttp3-dev libnghttp2-dev zlib1g-dev libpsl-dev
# nghttp2-client provides h2load; iproute2 provides tc

# ---- 2. testssl.sh ----------------------------------------------------------
log "testssl.sh"
[[ -d $BASE/tools/testssl.sh ]] || git clone --depth 1 https://github.com/testssl/testssl.sh.git "$BASE/tools/testssl.sh"
ln -sf "$BASE/tools/testssl.sh/testssl.sh" /usr/local/bin/testssl.sh

# ---- 3. /etc/hosts ----------------------------------------------------------
log "/etc/hosts"
grep -qE "^\s*${SERVER_IP}\s+${DOMAIN}" /etc/hosts || echo "${SERVER_IP} ${DOMAIN}" >> /etc/hosts

# ---- 4. Import the Root CA --------------------------------------------------
log "Importing rootCA.crt into the system trust store"
if [[ $ROOT_CA_SRC == *:* && ! -f $ROOT_CA_SRC ]]; then
  scp "$ROOT_CA_SRC" /tmp/rootCA.crt; ROOT_CA_SRC=/tmp/rootCA.crt
fi
[[ -f $ROOT_CA_SRC ]] || { echo "Missing $ROOT_CA_SRC - copy rootCA.crt from the server."; exit 1; }
install -m 644 "$ROOT_CA_SRC" "$BASE/pki/rootCA.crt"
install -m 644 "$ROOT_CA_SRC" /usr/local/share/ca-certificates/tls-poc-rootCA.crt
update-ca-certificates

# ---- 5. curl with HTTP/3 (optional) -----------------------------------------
# The packaged curl in Ubuntu/Debian has no HTTP/3. We build curl with the
# QUIC backend of OpenSSL >= 3.5 (--with-openssl-quic + nghttp3) in $BASE/curl-h3.
if [[ $BUILD_CURL_H3 == 1 && ! -x $BASE/curl-h3/bin/curl ]]; then
  log "Building OpenSSL ${OPENSSL_VERSION} + curl ${CURL_VERSION} with HTTP/3"
  cd "$BASE/src"
  [[ -f openssl-${OPENSSL_VERSION}.tar.gz ]] || wget -q "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"
  tar xzf openssl-${OPENSSL_VERSION}.tar.gz
  [[ -f $BASE/openssl-client/lib/libssl.so ]] || (cd openssl-${OPENSSL_VERSION} \
    && ./config --prefix="$BASE/openssl-client" --libdir=lib no-docs \
         enable-weak-ssl-ciphers -Wl,-rpath,"$BASE/openssl-client/lib" \
    && make -j"$(nproc)" && make install_sw)
  [[ -f curl-${CURL_VERSION}.tar.xz ]] || wget -q "https://curl.se/download/curl-${CURL_VERSION}.tar.xz"
  tar xJf curl-${CURL_VERSION}.tar.xz
  (cd curl-${CURL_VERSION} \
    && ./configure --prefix="$BASE/curl-h3" \
         --with-openssl="$BASE/openssl-client" --with-openssl-quic --with-nghttp3 \
         --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt \
         LDFLAGS="-Wl,-rpath,$BASE/openssl-client/lib" \
    && make -j"$(nproc)" && make install)
  ln -sf "$BASE/curl-h3/bin/curl" /usr/local/bin/curl-h3
  curl-h3 -V | head -3
fi

log "Done. Test:  curl -sI https://${DOMAIN}/   |   curl-h3 --http3 -sI https://${DOMAIN}/"
