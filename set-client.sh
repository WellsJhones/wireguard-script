#!/usr/bin/env bash
set -euo pipefail

# === WireGuard client/peer creator (Debian/Ubuntu) ===
# - Prompts for client name
# - Auto-assigns next free IP in 10.16.0.0/24 (from wg0.conf)
# - Generates client keys & config
# - Adds peer to server (wg set) and persists (wg-quick save), or appends if down
# - Prints QR code (ANSI) and saves PNG
# - Requires: wireguard-tools (wg, wg-quick), qrencode, iproute2, dig or curl

WG_DIR="/etc/wireguard"
WG_IFACE="wg0"
WG_CONF="${WG_DIR}/${WG_IFACE}.conf"
CLIENTS_DIR="${WG_DIR}/clients"
WG_PORT_DEFAULT="51820"

need_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run as root: sudo bash $0"
    exit 1
  fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

ensure_deps() {
  apt update -y
  apt install -y wireguard qrencode dnsutils curl
  # dnsutils provides 'dig'; curl is used to detect public IP
}

sanitize_name() {
  # Allow: letters, numbers, -, _
  echo "$1" | tr -cd '[:alnum:]_-'
}

get_server_pubkey() {
  if [[ -f "${WG_DIR}/server-publickey" ]]; then
    cat "${WG_DIR}/server-publickey"
  else
    # Try reading from running interface
    if command_exists wg; then
      wg show "${WG_IFACE}" public-key 2>/dev/null || true
    fi
  fi
}

get_server_port() {
  # Try from wg0.conf, else default
  if [[ -f "${WG_CONF}" ]]; then
    awk -F'=' '/^\s*ListenPort/{gsub(/[ \t]/,"",$2); print $2; exit}' "${WG_CONF}" || true
  fi
}

get_server_cidr() {
  # Finds the first IPv4 Address= line in wg0.conf, expects /24 as set by your server script
  awk -F'= ' '/^\s*Address\s*=/{
    # handle possible multiple addresses separated by commas
    split($2,a,","); 
    for(i in a){
      if (a[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/){ print a[i]; exit }
    }
  }' "${WG_CONF}"
}

cidr_prefix() {
  echo "$1" | awk -F'/' '{print $2}'
}

cidr_ip() {
  echo "$1" | awk -F'/' '{print $1}'
}

net24_base() {
  # For /24 only: replace last octet with 0
  local ip="$1"
  awk -F'.' '{printf "%d.%d.%d.0", $1,$2,$3}' <<< "$ip"
}

is_wg_up() {
  wg show "${WG_IFACE}" >/dev/null 2>&1
}

detect_public_endpoint() {
  # Try environment override first
  if [[ -n "${ENDPOINT_HOST:-}" ]]; then
    echo "${ENDPOINT_HOST}"
    return
  fi
  # Try curl (ipify), then dig (OpenDNS), else hostname -I (not ideal)
  local ip=""
  ip="$(curl -s https://api.ipify.org || true)"
  if [[ -z "$ip" ]]; then
    ip="$(dig +short myip.opendns.com @resolver1.opendns.com || true)"
  fi
  if [[ -z "$ip" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  echo "$ip"
}

next_free_ip_in_24() {
  local base_cidr="$1"   # e.g., 10.16.0.1/24
  local net_ip mask
  net_ip="$(cidr_ip "$base_cidr")"
  mask="$(cidr_prefix "$base_cidr")"

  if [[ "$mask" != "24" ]]; then
    echo "ERROR: This script expects a /24 server network (found /$mask)." >&2
    echo ""  # return empty to signal failure
    return
  fi

  local net_base
  net_base="$(net24_base "$net_ip")" # e.g., 10.16.0.0
  local used_file
  used_file="$(mktemp)"
  # Collect used host IPs from wg0.conf (AllowedIPs and server Address)
  awk '
    /^\s*Address\s*=/ {
      # may contain multiple addresses, take each IPv4
      n=split($0,parts,",")
      for(i=1;i<=n;i++){
        if (parts[i] ~ /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+/){
          gsub(/.*Address[ \t]*=[ \t]*/,"",parts[i])
          split(parts[i],a,"/")
          split(a[1],o,".")
          print o[4]
        }
      }
    }
    /^\s*\[Peer\]/ { inpeer=1; next }
    inpeer && /^\s*AllowedIPs\s*=/ {
      gsub(/[ \t]/,"")
      # Could be multiple, e.g., 10.16.0.5/32,192.168.0.0/24
      split($0,arr,"="); split(arr[2],ips,",");
      for(i in ips){
        if (ips[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/32$/){
          split(ips[i],a,"/"); split(a[1],o,".")
          print o[4]
        }
      }
      inpeer=0
    }
  ' "${WG_CONF}" | sort -n | uniq > "${used_file}"

  # Iterate from .2 to .254 ; reserve .1 for server
  local taken
  for host in $(seq 2 254); do
    if ! grep -qx "$host" "${used_file}"; then
      echo "${net_base%.*}.$host"
      rm -f "${used_file}"
      return
    fi
  done
  rm -f "${used_file}"
  echo ""  # none free
}

need_root
ensure_deps

if [[ ! -f "${WG_CONF}" ]]; then
  echo "ERROR: ${WG_CONF} not found. Please run the server setup script first."
  exit 1
fi

read -rp "Enter client name (e.g., alice, iphone-wells): " RAW_NAME
CLIENT_NAME="$(sanitize_name "$RAW_NAME")"
if [[ -z "${CLIENT_NAME}" ]]; then
  echo "ERROR: Invalid/empty client name."
  exit 1
fi

CLIENT_DIR="${CLIENTS_DIR}/${CLIENT_NAME}"
CLIENT_CONF="${CLIENT_DIR}/${CLIENT_NAME}.conf"
CLIENT_QR_PNG="${CLIENT_DIR}/${CLIENT_NAME}-qrcode.png"

if [[ -d "${CLIENT_DIR}" ]]; then
  echo "ERROR: Client '${CLIENT_NAME}' already exists at ${CLIENT_DIR}."
  echo "Choose a different name or delete the existing one."
  exit 1
fi

mkdir -p "${CLIENT_DIR}"
chmod 700 "${CLIENT_DIR}"

# Determine server properties
SERVER_PUBKEY="$(get_server_pubkey || true)"
if [[ -z "${SERVER_PUBKEY}" ]]; then
  echo "ERROR: Could not read server public key (expected ${WG_DIR}/server-publickey)."
  exit 1
fi

SERVER_PORT="$(get_server_port || true)"
SERVER_PORT="${SERVER_PORT:-$WG_PORT_DEFAULT}"

SERVER_ADDR_CIDR="$(get_server_cidr || true)"
if [[ -z "${SERVER_ADDR_CIDR}" ]]; then
  echo "ERROR: Could not find 'Address =' in ${WG_CONF}."
  exit 1
fi

SERVER_ENDPOINT_HOST="$(detect_public_endpoint || true)"
if [[ -z "${SERVER_ENDPOINT_HOST}" ]]; then
  echo "WARNING: Could not auto-detect public IP/hostname."
  read -rp "Enter the public endpoint (IP or DNS) for clients to connect: " SERVER_ENDPOINT_HOST
fi

# Assign next free IP
CLIENT_IP="$(next_free_ip_in_24 "${SERVER_ADDR_CIDR}")"
if [[ -z "${CLIENT_IP}" ]]; then
  echo "ERROR: Could not find a free IP in the /24 network."
  exit 1
fi

# Generate client keys
umask 077
wg genkey | tee "${CLIENT_DIR}/privatekey" | wg pubkey > "${CLIENT_DIR}/publickey"
CLIENT_PRIVKEY="$(cat "${CLIENT_DIR}/privatekey")"
CLIENT_PUBKEY="$(cat "${CLIENT_DIR}/publickey")"

# Build client config (full-tunnel by default; change AllowedIPs if you prefer split-tunnel)
# You can set a DNS below (e.g., 1.1.1.1 or 10.16.0.1 if you run DNS on the server)
DNS_SUGGEST="1.1.1.1"
cat > "${CLIENT_CONF}" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIVKEY}
Address = ${CLIENT_IP}/32
DNS = ${DNS_SUGGEST}

[Peer]
PublicKey = ${SERVER_PUBKEY}
AllowedIPs = 0.0.0.0/0
Endpoint = ${SERVER_ENDPOINT_HOST}:${SERVER_PORT}
PersistentKeepalive = 25
EOF

chmod 600 "${CLIENT_CONF}"

# Add peer to server
if is_wg_up; then
  echo "==> Adding peer to running interface ${WG_IFACE}..."
  wg set "${WG_IFACE}" peer "${CLIENT_PUBKEY}" allowed-ips "${CLIENT_IP}/32"
  # Persist to wg0.conf
  wg-quick save "${WG_IFACE}"
else
  echo "==> wg0 is not up. Appending peer to ${WG_CONF}..."
  {
    echo
    echo "[Peer]"
    echo "PublicKey = ${CLIENT_PUBKEY}"
    echo "AllowedIPs = ${CLIENT_IP}/32"
  } >> "${WG_CONF}"
  echo "You may need to start/restart: systemctl restart wg-quick@${WG_IFACE}"
fi

# Show and save QR code for mobile import
echo
echo "===== ${CLIENT_NAME} — QR Code (scan with WireGuard app) ====="
qrencode -t ansiutf8 < "${CLIENT_CONF}" || {
  echo "WARNING: Could not render ANSI QR. Is 'qrencode' installed?"
}
qrencode -o "${CLIENT_QR_PNG}" -s 8 < "${CLIENT_CONF}" && \
  echo "Saved PNG QR to: ${CLIENT_QR_PNG}"

echo
echo "===== ${CLIENT_NAME} — Client config path ====="
echo "${CLIENT_CONF}"
echo
echo "To display again later:"
echo "  qrencode -t ansiutf8 < ${CLIENT_CONF}"
echo "To copy the file off the server:"
echo "  scp root@\$(hostname -I | awk '{print \$1}'):${CLIENT_CONF} ."
