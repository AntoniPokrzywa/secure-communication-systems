#!/usr/bin/env bash
# =============================================================================
# vmctl.sh - two Debian 12 VMs (QEMU/KVM, no root needed) for "Securing a Webserver"
#   ./vmctl.sh init            # downloads the image, creates the SSH key, disks (overlay) and cloud-init
#   ./vmctl.sh up [web|client|all]
#   ./vmctl.sh down [web|client|all]
#   ./vmctl.sh status
#   ./vmctl.sh ssh  <web|client> [command...]
#   ./vmctl.sh scp  <web|client> <src...> <dst-on-VM>     (e.g. scp web ../tls-poc /home/$USER/)
#   ./vmctl.sh wait <web|client>
#   ./vmctl.sh reset <web|client>   # deletes the VM disk (recreated on the next init)
#
# Network of each VM:
#   eth0 : QEMU user-mode (NAT, internet, DHCP 10.0.2.15) + port forwards on localhost
#   eth1 : private L2 link between the VMs (socket) -> 192.168.56.10 / 192.168.56.20
# =============================================================================
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
D="$PWD"
BASE_IMG="$D/debian-12-generic-amd64.qcow2"
IMG_URL="https://cloud.debian.org/images/cloud/bookworm/latest"
KEY="$D/id_poc"
LAN_PORT=12345                      # L2 socket between the VMs (localhost)
USER_NAME="${VM_USER:-$(id -un)}"   # user on both VMs (same as on the host; passwordless sudo, key login only)

# --- per-VM parameters -------------------------------------------------------
cfg() {  # cfg <vm>  -> sets the variables
  case "$1" in
    web)    NAME=web-server;  SSHP=2210; MEM=${WEB_MEM:-1536};    CPUS=${WEB_CPUS:-2}
            LANIP=192.168.56.10; MAC_NAT=52:54:00:56:10:01; MAC_LAN=52:54:00:56:10:02
            FWD=",hostfwd=tcp::8080-:80,hostfwd=tcp::8443-:443,hostfwd=udp::8443-:443"
            LANOPT="listen=127.0.0.1:${LAN_PORT}" ;;
    client) NAME=test-client; SSHP=2220; MEM=${CLIENT_MEM:-1024}; CPUS=${CLIENT_CPUS:-2}
            LANIP=192.168.56.20; MAC_NAT=52:54:00:56:20:01; MAC_LAN=52:54:00:56:20:02
            FWD=""
            LANOPT="connect=127.0.0.1:${LAN_PORT}" ;;
    *) echo "VM: web|client"; exit 1 ;;
  esac
  DISK="$D/$NAME.qcow2"; SEED="$D/$NAME-seed.iso"; PID="$D/$NAME.pid"; LOG="$D/$NAME-console.log"
}

SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)

need() {  # need <program...>  - stops if something is missing on the host
  for p in "$@"; do
    command -v "$p" >/dev/null || { echo "Missing program: $p (see README -> Requirements)"; exit 1; }
  done
}

# Debian 12 base image (cloud, generic) + SHA-512 check
get_image() {
  need curl sha512sum
  echo "Downloading the Debian 12 image (~430 MB)"
  curl -fL -o SHA512SUMS "$IMG_URL/SHA512SUMS"
  curl -fL -o "$BASE_IMG.part" "$IMG_URL/debian-12-generic-amd64.qcow2"
  mv "$BASE_IMG.part" "$BASE_IMG"
  grep ' debian-12-generic-amd64.qcow2$' SHA512SUMS | sha512sum -c - || { rm -f "$BASE_IMG"; exit 1; }
}

# cloud-init ISO: genisoimage (Debian/Ubuntu/Fedora), mkisofs (Arch: cdrtools) or xorriso
mkiso() {
  if   command -v genisoimage >/dev/null; then genisoimage "$@"
  elif command -v mkisofs     >/dev/null; then mkisofs "$@"
  elif command -v xorriso     >/dev/null; then xorriso -as mkisofs "$@"
  else echo "Missing genisoimage / mkisofs / xorriso (see README)"; exit 1; fi
}

init_vm() {
  cfg "$1"
  need qemu-img ssh-keygen
  [[ -f $BASE_IMG ]] || get_image
  [[ -f $KEY ]] || ssh-keygen -q -t ed25519 -N "" -C "tls-lab" -f "$KEY"
  # relative path to the base image - the repo folder can be moved later
  [[ -f $DISK ]] || qemu-img create -q -f qcow2 -b "$(basename "$BASE_IMG")" -F qcow2 "$DISK" 20G
  local t; t="$(mktemp -d)"
  cat > "$t/meta-data" <<EOF
instance-id: ${NAME}-1
local-hostname: ${NAME}
EOF
  cat > "$t/user-data" <<EOF
#cloud-config
hostname: ${NAME}
manage_etc_hosts: false
users:
  - name: ${USER_NAME}
    groups: [sudo]
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: true
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
ssh_pwauth: false
EOF
  # Network config (v2) - interfaces are matched by MAC, so their names do not matter
  cat > "$t/network-config" <<EOF
version: 2
ethernets:
  nat:
    match: {macaddress: "${MAC_NAT}"}
    set-name: eth0
    dhcp4: true
  lan:
    match: {macaddress: "${MAC_LAN}"}
    set-name: eth1
    dhcp4: false
    addresses: [${LANIP}/24]
EOF
  mkiso -quiet -output "$SEED" -volid cidata -joliet -rock \
    "$t/user-data" "$t/meta-data" "$t/network-config"
  rm -rf "$t"
  echo "init: $NAME ok ($DISK)"
}

is_up() { [[ -f $PID ]] && kill -0 "$(cat "$PID")" 2>/dev/null; }

up_vm() {
  cfg "$1"
  need qemu-system-x86_64
  [[ -f $DISK && -f $SEED ]] || init_vm "$1"
  if is_up; then echo "$NAME is already running"; return; fi
  # Without access to /dev/kvm QEMU emulates the CPU in software (works, but very slowly)
  local accel="kvm" cpu="host"
  if [[ ! -w /dev/kvm ]]; then
    echo "WARNING: no access to /dev/kvm - TCG emulation (very slow). Add yourself to the kvm group."
    accel="tcg"; cpu="max"
  fi
  qemu-system-x86_64 \
    -name "$NAME" -machine q35,accel=$accel -cpu $cpu -smp "$CPUS" -m "$MEM" \
    -drive file="$DISK",if=virtio,format=qcow2 \
    -drive file="$SEED",if=virtio,format=raw,readonly=on \
    -netdev "user,id=nat,hostfwd=tcp:127.0.0.1:${SSHP}-:22${FWD}" \
    -device virtio-net-pci,netdev=nat,mac="$MAC_NAT" \
    -netdev "socket,id=lan,${LANOPT}" \
    -device virtio-net-pci,netdev=lan,mac="$MAC_LAN" \
    -display none -serial "file:$LOG" -daemonize -pidfile "$PID"
  echo "start: $NAME (ssh: localhost:$SSHP)"
}

down_vm() {
  cfg "$1"
  if is_up; then
    ssh "${SSH_OPTS[@]}" -p "$SSHP" "$USER_NAME@127.0.0.1" 'sudo systemctl poweroff' 2>/dev/null || true
    for _ in $(seq 20); do is_up || break; sleep 1; done
    is_up && kill "$(cat "$PID")"
    echo "stop: $NAME"
  else echo "$NAME is not running"; fi
}

wait_vm() {
  cfg "$1"
  echo -n "waiting for SSH on $NAME "
  for _ in $(seq 150); do
    ssh "${SSH_OPTS[@]}" -p "$SSHP" "$USER_NAME@127.0.0.1" 'cloud-init status --wait >/dev/null 2>&1; true' 2>/dev/null && { echo " ready"; return; }
    echo -n "."; sleep 2
  done
  echo " TIMEOUT (see $LOG)"; exit 1
}

each() { local f=$1 t=${2:-all}; if [[ $t == all ]]; then $f web; $f client; else $f "$t"; fi; }

case "${1:-}" in
  init)   each init_vm "${2:-all}" ;;
  up)     # web must start first (listen), then client (connect)
          if [[ ${2:-all} == all ]]; then up_vm web; sleep 1; up_vm client; else up_vm "$2"; fi ;;
  down)   if [[ ${2:-all} == all ]]; then down_vm client; down_vm web; else down_vm "$2"; fi ;;
  status) for v in web client; do cfg $v; is_up && echo "$NAME: UP (ssh :$SSHP)" || echo "$NAME: down"; done ;;
  wait)   wait_vm "${2:?web|client}" ;;
  ssh)    cfg "${2:?web|client}"; shift 2
          exec ssh "${SSH_OPTS[@]}" -p "$SSHP" "$USER_NAME@127.0.0.1" "$@" ;;
  scp)    cfg "${2:?web|client}"; shift 2
          dst="${*: -1}"; srcs=("${@:1:$#-1}")
          exec scp -r "${SSH_OPTS[@]}" -P "$SSHP" "${srcs[@]}" "$USER_NAME@127.0.0.1:$dst" ;;
  reset)  cfg "${2:?web|client}"; is_up && { echo "run down first"; exit 1; }; rm -f "$DISK" "$SEED"; echo "deleted the $NAME disk" ;;
  *) sed -n '2,15p' "$0"; exit 1 ;;
esac
