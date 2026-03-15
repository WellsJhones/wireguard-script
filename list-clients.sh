#!/usr/bin/env bash
set -euo pipefail

# List WireGuard clients with IPs, keys, and connection status.
# - Reads running state via `wg show dump`
# - Falls back to parsing wg0.conf when interface is down
# - Maps public keys to client names from /etc/wireguard/clients/<name>/publickey
#
# Usage:
#   sudo bash list-wg-clients.sh              # default interface wg0, show all
#   sudo bash list-wg-clients.sh wg0          # specify interface
#   sudo bash list-wg-clients.sh wg0 --active # only clients active in last 5 minutes
#
# Output columns:
#   NAME | PUBKEY(short) | ALLOWED_IPS | ENDPOINT | HANDSHAKE_AGO | RX | TX | STATUS

WG_IFACE="${1:-wg0}"
FILTER="${2:-all}"    # all | --active
WG_DIR="/etc/wireguard"
WG_CONF="${WG_DIR}/${WG_IFACE}.conf"
CLIENTS_DIR="${WG_DIR}/clients"
ACTIVE_WINDOW_SECS=$((5 * 60))  # 5 minutes

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run as root: sudo bash $0 [iface] [--active]"
    exit 1
  fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

is_running() {
  command_exists wg && wg show "${WG_IFACE}" >/dev/null 2>&1
}

human_bytes() {
  # convert bytes to human-readable
  local bytes="$1"
  local units=(B KB MB GB TB)
  local i=0
  while (( bytes >= 1024 && i < ${#units[@]}-1 )); do
    bytes=$((bytes/1024))
    ((i++))
  done
  printf "%d%s" "$bytes" "${units[$i]}"
}

human_ago() {
  local ts="$1"
  if [[ -z "$ts" || "$ts" == "0" ]]; then
    echo "never"
    return
  fi
  local now
  now="$(date +%s)"
  local diff=$(( now - ts ))
  if (( diff < 60 )); then
    printf "%ds" "$diff"
  elif (( diff < 3600 )); then
    printf "%dm%ds" $((diff/60)) $((diff%60))
  elif (( diff < 86400 )); then
    printf "%dh%dm" $((diff/3600)) $(((diff%3600)/60))
  else
    printf "%dd%dh" $((diff/86400)) $(((diff%86400)/3600))
  fi
}

short_key() {
  local key="$1"
  # show first 6 + … + last 6 for readability
  if (( ${#key} > 14 )); then
    printf "%s…%s" "${key:0:6}" "${key: -6}"
  else
    printf "%s" "$key"
  fi
}

# Build a map of public_key -> client_name from /etc/wireguard/clients
declare -A KEY2NAME
if [[ -d "$CLIENTS_DIR" ]]; then
  while IFS= read -r -d '' pkfile; do
    name="$(basename "$(dirname "$pkfile")")"
    pk="$(tr -d '\n\r' < "$pkfile")"
    [[ -n "$pk" ]] && KEY2NAME["$pk"]="$name"
  done < <(find "$CLIENTS_DIR" -mindepth 2 -maxdepth 2 -type f -name publickey -print0 2>/dev/null || true)
fi

# Collect data rows into an array
rows=()

if is_running; then
  # wg show dump format:
  # interface: privatekey publickey listen_port fwmark
  # peer: public_key preshared_key endpoint allowed_ips latest_handshake_epoch transfer_rx_bytes transfer_tx_bytes persistent_keepalive
  while IFS=$'\t' read -r pkey psk endpoint allowed latest rx tx keepalive; do
    # Skip header-like or empty lines
    [[ -z "$pkey" ]] && continue
    # Derive name
    name="${KEY2NAME[$pkey]:-unknown}"
    # Determine status
    status="🔴"
    if [[ -n "$latest" && "$latest" != "0" ]]; then
      if (( $(date +%s) - latest <= ACTIVE_WINDOW_SECS )); then
        status="🟢"
      fi
    fi
    rows+=( "$(printf "%-18s | %-16s | %-18s | %-22s | %-12s | %-8s | %-8s | %s" \
      "$name" "$(short_key "$pkey")" "${allowed:-"-"}" "${endpoint:-"-"}" \
      "$(human_ago "${latest:-0}")" "$(human_bytes "${rx:-0}")" "$(human_bytes "${tx:-0}")" "$status")" )
  done < <(wg show "${WG_IFACE}" dump 2>/dev/null | awk 'NR>1{print $1"\t"$2"\t"$3"\t"$4"\t"$5"\t"$6"\t"$7"\t"$8}')
else
  # Fallback: parse wg0.conf for peers when interface is down
  if [[ ! -f "$WG_CONF" ]]; then
    echo "No data: ${WG_CONF} not found and interface ${WG_IFACE} is not running."
    exit 0
  fi
  # Parse peers from config
  awk -v clients_dir="$CLIENTS_DIR" '
    BEGIN{inpeer=0}
    /^\s*\[Peer\]\s*$/ {inpeer=1; pubkey=""; allowed=""; next}
    inpeer && /^\s*PublicKey\s*=/ {gsub(/[ \t]/,""); split($0,a,"="); pubkey=a[2]}
    inpeer && /^\s*AllowedIPs\s*=/ {gsub(/[ \t]/,""); split($0,a,"="); allowed=a[2]}
    inpeer && NF==0 && pubkey!="" {print pubkey"\t"allowed; inpeer=0}
    END{if(inpeer && pubkey!=""){print pubkey"\t"allowed}}
  ' "$WG_CONF" | while IFS=$'\t' read -r pkey allowed; do
    name="unknown"
    # try to map from clients directory (cheap scan per peer if associative map not available)
    if [[ -d "$CLIENTS_DIR" ]]; then
      match_name="$(grep -rl --exclude-dir='*' -F "$pkey" "$CLIENTS_DIR" 2>/dev/null | awk -F'/' 'NF>0{print $(NF-1); exit}')"
      [[ -n "$match_name" ]] && name="$match_name"
    fi
    rows+=( "$(printf "%-18s | %-16s | %-18s | %-22s | %-12s | %-8s | %-8s | %s" \
      "$name" "$(short_key "$pkey")" "${allowed:-"-"}" "-" "down" "-" "-" "⚪")" )
  done
fi

# If filter active, keep only 🟢
if [[ "$FILTER" == "--active" ]]; then
  filtered=()
  for r in "${rows[@]}"; do
    [[ "$r" =~ 🟢 ]] && filtered+=( "$r" )
  done
  rows=( "${filtered[@]}" )
fi

# Print
printf "%-18s | %-16s | %-18s | %-22s | %-12s | %-8s | %-8s | %s\n" \
  "NAME" "PUBKEY" "ALLOWED_IPS" "ENDPOINT" "HANDSHAKE_AGO" "RX" "TX" "STATUS"
printf "%0.s-" {1..128}; echo
if ((${#rows[@]}==0)); then
  echo "No peers found for ${WG_IFACE} ${FILTER/--/}."
else
  for r in "${rows[@]}"; do
    echo "$r"
  done
fi
