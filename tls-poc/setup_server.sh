#!/usr/bin/env bash
# =============================================================================
# setup_server.sh  -  web-server (192.168.56.10, poc.local)
# Builds Nginx + OpenSSL (TLS 1.3, HTTP/3), creates the PKI, the systemd
# service and the test page. Run as root from the directory with conf/ and scripts/:
#     sudo ./setup_server.sh
# =============================================================================
set -euo pipefail

# ---- Parameters -------------------------------------------------------------
NGINX_VERSION="${NGINX_VERSION:-1.30.6}"
OPENSSL_VERSION="${OPENSSL_VERSION:-3.5.9}"
BASE="/opt/tls-poc"
DOMAIN="poc.local"
SERVER_IP="192.168.56.10"
SRC_DIR="$(dirname "$(readlink -f "$0")")"   # where conf/ and scripts/ are copied from

[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)."; exit 1; }

log() { echo -e "\n\033[1;32m[+] $*\033[0m"; }

# ---- 1. Dependencies --------------------------------------------------------
log "Installing dependencies"
export DEBIAN_FRONTEND=noninteractive
# right after the VM boots apt can be busy (cloud-init, unattended-upgrades) - wait instead of failing
for _ in $(seq 30); do apt-get update -y && break; echo "apt is busy, waiting 10 s..."; sleep 10; done
apt-get -o DPkg::Lock::Timeout=300 install -y build-essential perl libpcre2-dev zlib1g-dev libxml2-dev \
    curl wget ca-certificates openssl sysstat iproute2 tcpdump

# ---- 2. Directory structure -------------------------------------------------
log "Creating the ${BASE} structure"
mkdir -p "$BASE"/{src,nginx,pki,www,conf/snippets,scripts,logs}
chmod 755 "$BASE"

# ---- 3. Download sources (+ OpenSSL SHA-256 check) --------------------------
log "Downloading sources"
cd "$BASE/src"
OSSL_TGZ="openssl-${OPENSSL_VERSION}.tar.gz"
NGX_TGZ="nginx-${NGINX_VERSION}.tar.gz"
[[ -f $OSSL_TGZ ]] || wget -q --show-progress \
  "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/${OSSL_TGZ}"
[[ -f $OSSL_TGZ.sha256 ]] || wget -q \
  "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/${OSSL_TGZ}.sha256"
# the .sha256 file is either "<hash>  <name>" or just "<hash>"
EXPECTED="$(awk '{print $1}' "$OSSL_TGZ.sha256")"
echo "${EXPECTED}  ${OSSL_TGZ}" | sha256sum -c -
[[ -f $NGX_TGZ ]] || wget -q --show-progress "https://nginx.org/download/${NGX_TGZ}"
tar xzf "$OSSL_TGZ"
tar xzf "$NGX_TGZ"

# ---- 4. Build Nginx with a bundled (static) OpenSSL -------------------------
# --with-openssl=...      : Nginx builds and links OpenSSL 3.5.x itself (the
#                           system libssl is not touched). 3.5 has a native QUIC
#                           API that Nginx uses for HTTP/3.
# enable-weak-ssl-ciphers : enables RC4 / (3DES) in the build - needed ONLY
#                           for the legacy profile (vulnerable baseline).
# enable-ssl3 is not enabled: SSLv3 is out of scope.
log "Building Nginx ${NGINX_VERSION} + OpenSSL ${OPENSSL_VERSION}"
cd "$BASE/src/nginx-${NGINX_VERSION}"
./configure \
  --prefix="$BASE/nginx" \
  --sbin-path="$BASE/nginx/sbin/nginx" \
  --conf-path="$BASE/nginx/conf/nginx.conf" \
  --pid-path=/run/nginx-poc.pid \
  --error-log-path="$BASE/logs/error.log" \
  --http-log-path="$BASE/logs/access.log" \
  --with-http_ssl_module \
  --with-http_v2_module \
  --with-http_v3_module \
  --with-http_stub_status_module \
  --with-threads \
  --with-openssl="$BASE/src/openssl-${OPENSSL_VERSION}" \
  --with-openssl-opt="enable-weak-ssl-ciphers" \
  --with-cc-opt="-O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2"
make -j"$(nproc)"
make install
ln -sf "$BASE/nginx/sbin/nginx" /usr/local/sbin/nginx-poc
"$BASE/nginx/sbin/nginx" -V 2>&1 | grep -E "OpenSSL|http_v3" || true

# ---- 5. systemd service -----------------------------------------------------
log "systemd unit: nginx-poc.service"
cat > /etc/systemd/system/nginx-poc.service <<EOF
[Unit]
Description=Nginx (TLS lab, OpenSSL ${OPENSSL_VERSION})
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=/run/nginx-poc.pid
ExecStartPre=${BASE}/nginx/sbin/nginx -t
ExecStart=${BASE}/nginx/sbin/nginx
ExecReload=${BASE}/nginx/sbin/nginx -s reload
ExecStop=${BASE}/nginx/sbin/nginx -s quit
# Many concurrent connections during h2load:
LimitNOFILE=65536
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

# ---- 6. Private PKI ---------------------------------------------------------
log "Generating the Root CA and the server certificate"
PKI="$BASE/pki"
cd "$PKI"
umask 077

# 6a. Root CA (RSA-4096, 10 years)
if [[ ! -f rootCA.key ]]; then
  openssl genrsa -out rootCA.key 4096
  openssl req -x509 -new -nodes -key rootCA.key -sha256 -days 3650 \
    -subj "/C=PL/O=TLS Lab/CN=TLS Lab Root CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -addext "subjectKeyIdentifier=hash" \
    -out rootCA.crt
fi

# 6b. Server certificate. RSA-2048 (not ECDSA) on purpose: only an RSA certificate
#     allows the legacy profile to use RSA key exchange ciphers (no PFS).
if [[ ! -f ${DOMAIN}.key ]]; then
  openssl genrsa -out ${DOMAIN}.key 2048
  openssl req -new -key ${DOMAIN}.key -subj "/C=PL/O=TLS Lab/CN=${DOMAIN}" -out ${DOMAIN}.csr
  cat > ${DOMAIN}.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${DOMAIN},IP:${SERVER_IP}
EOF
  # 397 days = max lifetime accepted for public certificates; a good habit
  openssl x509 -req -in ${DOMAIN}.csr -CA rootCA.crt -CAkey rootCA.key -CAcreateserial \
    -days 397 -sha256 -extfile ${DOMAIN}.ext -out ${DOMAIN}.crt
fi
openssl verify -CAfile rootCA.crt ${DOMAIN}.crt
openssl x509 -in ${DOMAIN}.crt -noout -ext subjectAltName

# 6c. DH 2048 - only for DHE ciphers in the legacy profile (generation takes
#     from tens of seconds to a few minutes).
[[ -f dhparam.pem ]] || openssl dhparam -out dhparam.pem 2048

chmod 644 rootCA.crt ${DOMAIN}.crt dhparam.pem
chmod 600 rootCA.key ${DOMAIN}.key        # keys are read only by the master process (root)
umask 022

# ---- 7. Test page -----------------------------------------------------------
log "Test page"
WWW="$BASE/www"
cat > "$WWW/index.html" <<EOF
<!doctype html><html><head><meta charset="utf-8"><title>TLS lab</title></head>
<body><h1>poc.local - TLS lab</h1><p>Server: Nginx ${NGINX_VERSION}, OpenSSL ${OPENSSL_VERSION}</p></body></html>
EOF
head -c 1024    /dev/urandom > "$WWW/1KB.bin"   # small file: handshake cost
head -c 1048576 /dev/urandom > "$WWW/1MB.bin"   # big file: encryption cost (CPU)
# The demo website (car workshop) becomes the home page; the default page stays as poc-index.html
if [[ -f "$SRC_DIR/www/index.html" ]]; then
  mv "$WWW/index.html" "$WWW/poc-index.html"
  install -m 644 "$SRC_DIR/www/index.html" "$SRC_DIR/www/style.css" "$WWW/"
fi
chmod -R a+rX "$WWW"

# ---- 8. Configs and scripts -------------------------------------------------
log "Copying configs and scripts"
install -m 644 "$SRC_DIR"/conf/nginx_*.conf "$BASE/conf/"
install -m 755 "$SRC_DIR"/scripts/*.sh "$BASE/scripts/"

systemctl enable nginx-poc.service
"$BASE/scripts/switch_profile.sh" legacy

log "Done. Install rootCA.crt on the client:"
echo "    scp ${PKI}/rootCA.crt <user>@192.168.56.20:/tmp/rootCA.crt"
