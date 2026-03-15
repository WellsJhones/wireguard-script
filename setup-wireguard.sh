#!/usr/bin/env bash
set -euo pipefail

# === WireGuard setup with iptables NAT (Debian/Ubuntu) ===
# - Installs wireguard + iptables
# - Detects public interface
# - Generates server keys (idempotent)
# - Creates wg0.conf with PreUp/PostUp/PostDown firewall rules (iptables)
# - Enables IPv4 forwarding at runtime
# - Restarts wg-quick@wg0

WG_DIR="/etc/wireguard"
WG_IFACE="wg0"
WG_CONF="${WG_DIR}/${WG_IFACE}.conf"
WG_ADDR="10.16.0.1/24"   # /24 to allow multiple peers
WG_PORT="51820"
WG_NET_CIDR="10.16.0.0/24"

need_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run as root: sudo bash $0"
    exit 1
  fi
}

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

detect_public_iface() {
  local dev=""
  if command_exists ip; then
    dev="$(ip route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    if [[ -z "${dev}" ]]; then
      dev="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    fi
  fi
  echo "${dev}"
}

need_root

echo "==> Updating apt index..."
apt update -y

echo "==> Installing WireGuard and iptables..."
apt install -y wireguard iptables neovim

if ! command_exists wg || ! command_exists wg-quick; then
  echo "Error: 'wg' and/or 'wg-quick' not found after install."
  exit 1
fi

PUB_IFACE="$(detect_public_iface || true)"
if [[ -z "${PUB_IFACE}" ]]; then
  echo "WARNING: Could not auto-detect the public interface."
  read -r -p "Enter your public interface name (e.g., eth0, ens3, enp0s3): " PUB_IFACE
fi
echo "==> Public (WAN) interface detected/selected: ${PUB_IFACE}"

echo "==> Preparing ${WG_DIR} with secure permissions..."
mkdir -p "${WG_DIR}"
chmod 700 "${WG_DIR}"
cd "${WG_DIR}"

echo "==> Ensuring restrictive umask for key generation..."
umask 077

# Generate keys if missing
if [[ ! -f server-privatekey ]]; then
  echo "==> Generating server private/public keys..."
  wg genkey | tee server-privatekey | wg pubkey > server-publickey
else
  echo "==> Reusing existing server-privatekey and server-publickey."
fi
SERVER_PRIV_KEY="$(cat server-privatekey)"

# iptables lifecycle rules bound to wg-quick
PRE_UP="PreUp = sysctl -w net.ipv4.ip_forward=1"
POST_UP="PostUp = iptables -I INPUT -p udp --dport ${WG_PORT} -j ACCEPT; \
iptables -t nat -I POSTROUTING 1 -s ${WG_NET_CIDR} -o ${PUB_IFACE} -j MASQUERADE; \
iptables -I INPUT 1 -i ${WG_IFACE} -j ACCEPT; \
iptables -I FORWARD 1 -i ${PUB_IFACE} -o ${WG_IFACE} -j ACCEPT; \
iptables -I FORWARD 1 -i ${WG_IFACE} -o ${PUB_IFACE} -j ACCEPT"
POST_DOWN="PostDown = iptables -D INPUT -p udp --dport ${WG_PORT} -j ACCEPT || true; \
iptables -t nat -D POSTROUTING 1 -s ${WG_NET_CIDR} -o ${PUB_IFACE} -j MASQUERADE || true; \
iptables -D INPUT 1 -i ${WG_IFACE} -j ACCEPT || true; \
iptables -D FORWARD 1 -i ${PUB_IFACE} -o ${WG_IFACE} -j ACCEPT || true; \
iptables -D FORWARD 1 -i ${WG_IFACE} -o ${PUB_IFACE} -j ACCEPT || true"

# Note: deleting by numeric position can fail if chains were modified; '|| true' avoids hard errors.

# Create/overwrite wg0.conf after asking if exists
OVERWRITE=1
if [[ -f "${WG_CONF}" ]]; then
  echo "==> ${WG_CONF} already exists."
  read -r -p "Do you want to overwrite it with the iptables-based config? [y/N]: " ans
  ans="${ans:-N}"
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    OVERWRITE=0
  fi
fi

if [[ "${OVERWRITE}" -eq 1 ]]; then
  echo "==> Writing ${WG_CONF}..."
  cat > "${WG_CONF}" <<EOF
[Interface]
Address = ${WG_ADDR}
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV_KEY}
${PRE_UP}
${POST_UP}
${POST_DOWN}
EOF
  chmod 600 "${WG_CONF}"
else
  echo "==> Keeping existing ${WG_CONF}"
fi

# Apply runtime IPv4 forwarding immediately
sysctl -w net.ipv4.ip_forward=1 >/dev/null

echo "==> Enabling and restarting wg-quick@${WG_IFACE}..."
systemctl enable "wg-quick@${WG_IFACE}" >/dev/null 2>&1 || true
systemctl restart "wg-quick@${WG_IFACE}"

echo "==> WireGuard status (summary):"
systemctl --no-pager --full status "wg-quick@${WG_IFACE}" || true
echo
echo "==> Done."
echo "    - Config: ${WG_CONF}"
echo "    - Keys:   ${WG_DIR}/server-privatekey, ${WG_DIR}/server-publickey"
echo "    - Interface: ${WG_IFACE} (${WG_ADDR}), Port ${WG_PORT}"
echo "    - Public iface used in firewall rules: ${PUB_IFACE}"
echo
echo "Useful commands:"
echo "  * wg show"
echo "  * iptables -S; iptables -t nat -S"
echo "  * journalctl -u wg-quick@${WG_IFACE} -e"
