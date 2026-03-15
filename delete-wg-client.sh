#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "ERROR: failed at line $LINENO" >&2; exit 1' ERR

# Interactive WireGuard client remover
# - Lists clients from /etc/wireguard/clients/
# - Select a client, then choose:
#     1) DELETE the client (runtime removal + config cleanup + delete files)
#     2) DRY-RUN (show actions only)
#     0) Back/Exit
# - Prints menus/prompts to STDERR; only final values to STDOUT as needed.

WG_IFACE="${WG_IFACE:-wg0}"
WG_DIR="/etc/wireguard"
WG_CONF="${WG_DIR}/${WG_IFACE}.conf"
CLIENTS_DIR="${WG_DIR}/clients"

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run as root: sudo bash $0" >&2
    exit 1
  fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }
is_running() { command_exists wg && wg show "$WG_IFACE" >/dev/null 2>&1; }
timestamp() { date +"%Y%m%d-%H%M%S"; }
log()  { echo -e "==> $*" >&2; }
warn() { echo -e "WARN: $*" >&2; }
err()  { echo -e "ERROR: $*" >&2; }

sanitize_name() { echo "$1" | tr -cd '[:alnum:]_-'; }

list_clients() {
  [[ -d "$CLIENTS_DIR" ]] || return 0
  find "$CLIENTS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
}

select_client() {
  mapfile -t CLIENTS < <(list_clients)
  if ((${#CLIENTS[@]}==0)); then
    echo "No clients found in ${CLIENTS_DIR}." >&2
    exit 0
  fi

  echo "Select a client to remove:" >&2
  local i=1
  for c in "${CLIENTS[@]}"; do
    printf "  %2d) %s\n" "$i" "$c" >&2
    ((i++))
  done

  while true; do
    echo -n "Enter number (or 0 to quit): " >&2
    read -r n
    [[ "$n" =~ ^[0-9]+$ ]] || { echo "Invalid input." >&2; continue; }
    (( n==0 )) && { echo "Bye." >&2; exit 0; }
    if (( n<1 || n>${#CLIENTS[@]} )); then
      echo "Invalid selection." >&2; continue
    fi
    echo "${CLIENTS[n-1]}"   # only chosen name to STDOUT
    return
  done
}

client_pubkey_from_dir() {
  local name="$1"
  local pkfile="${CLIENTS_DIR}/${name}/publickey"
  if [[ -f "$pkfile" ]]; then
    tr -d '\n\r' < "$pkfile"
  else
    echo ""
  fi
}

peer_allowed_ip_from_conf() {
  local pubkey="$1"
  [[ -f "$WG_CONF" ]] || { echo ""; return; }
  # Find the AllowedIPs for the peer with this PublicKey
  awk -v PK="$pubkey" '
    BEGIN{inpeer=0; pk=""}
    /^\s*\[Peer\]\s*$/ {inpeer=1; pk=""; next}
    inpeer && /^\s*PublicKey\s*=/ {
      line=$0; gsub(/[ \t]/,"",line); split(line,a,"="); pk=a[2]; next
    }
    inpeer && /^\s*AllowedIPs\s*=/ {
      line=$0; gsub(/[ \t]/,"",line); split(line,a,"=");
      if (pk==PK) { print a[2]; exit }
    }
    NF==0 { inpeer=0 }
  ' "$WG_CONF"
}

confirm() {
  local prompt="$1"
  read -r -p "$prompt [y/N]: " ans
  [[ "${ans:-N}" =~ ^[Yy]$ ]]
}

remove_peer() {
  local name="$1"
  local pubkey="$2"
  local dryrun="$3"   # 0/1

  if [[ -z "$pubkey" ]]; then
    err "Missing public key for client '$name'."
    return 1
  fi

  log "Interface      : $WG_IFACE"
  log "Config path    : $WG_CONF"
  log "Peer public key: ${pubkey:0:6}…${pubkey: -6}"
  log "Client name    : $name"
  local client_dir="${CLIENTS_DIR}/${name}"
  if [[ -d "$client_dir" ]]; then
    log "Client dir     : $client_dir"
  else
    warn "Client directory not found: $client_dir"
  fi
  echo >&2

  # 1) Remove from running interface
  if is_running; then
    log "Removing peer from running interface ${WG_IFACE}…"
    if (( dryrun )); then
      echo "DRY-RUN: wg set ${WG_IFACE} peer ${pubkey} remove" >&2
    else
      if wg show "${WG_IFACE}" peers | grep -qF "$pubkey"; then
        wg set "${WG_IFACE}" peer "${pubkey}" remove || warn "wg set remove reported an error."
      else
        warn "Peer not present in running interface; skipping runtime removal."
      fi
    fi
  else
    warn "Interface ${WG_IFACE} is not running; skipping runtime removal."
  fi

  # 2) Backup config
  local backup="${WG_CONF}.bak-$(timestamp)"
  log "Creating backup: ${backup}"
  if (( dryrun )); then
    echo "DRY-RUN: cp ${WG_CONF} ${backup}" >&2
  else
    cp -a "${WG_CONF}" "${backup}"
  fi

  # 3) Persist removal (prefer wg-quick save if up)
  local persisted=0
  if is_running && command_exists wg-quick; then
    log "Persisting current runtime config to ${WG_CONF} using wg-quick save…"
    if (( dryrun )); then
      echo "DRY-RUN: wg-quick save ${WG_IFACE}" >&2
      persisted=1
    else
      if wg-quick save "${WG_IFACE}"; then
        persisted=1
      else
        warn "wg-quick save failed; will attempt manual removal."
      fi
    fi
  fi

  # 4) Manual removal from config (if not persisted)
  if (( ! persisted )); then
    log "Removing peer block from ${WG_CONF} (manual edit)…"
    if (( dryrun )); then
      echo "DRY-RUN: awk peer block removal" >&2
    else
      local tmp; tmp="$(mktemp)"
      awk -v PK="${pubkey}" '
        BEGIN{ inpeer=0; drop=0; buf="" }
        function flush(){ if (buf!=""){ if(!drop) printf "%s", buf; buf=""; drop=0 } }
        {
          # Start of a Peer block
          if ($0 ~ /^\s*\[Peer\]\s*$/) { flush(); inpeer=1; drop=0; buf=$0 ORS; pk=""; next }
          # Capture PublicKey inside peer
          if (inpeer && $0 ~ /^\s*PublicKey\s*=/) {
            line=$0; gsub(/[ \t]/,"",line); split(line,a,"="); pk=a[2];
            if (pk==PK) drop=1;
            buf=buf $0 ORS; next
          }
          # End of peer block (next section header) or keep buffering
          if ($0 ~ /^\s*\[/ && inpeer && $0 !~ /^\s*\[Peer\]/) { flush(); inpeer=0 }
          buf=buf $0 ORS
        }
        END{ flush() }
      ' "${WG_CONF}" > "${tmp}"
      mv "${tmp}" "${WG_CONF}"
      chmod 600 "${WG_CONF}"
    fi
  fi

  # 5) Delete client files
  if [[ -d "$client_dir" ]]; then
    log "Deleting client directory: ${client_dir}"
    if (( dryrun )); then
      echo "DRY-RUN: rm -rf ${client_dir}" >&2
    else
      rm -rf "${client_dir}"
    fi
  else
    warn "Client directory not found; skipping delete."
  fi

  # 6) Final info
  if is_running; then
    log "Peer removed from runtime. Config updated."
    log "No service restart required."
  else
    warn "Interface is DOWN. To apply config changes when ready, run:"
    echo "  sudo systemctl restart wg-quick@${WG_IFACE}" >&2
  fi

  echo >&2
  log "Done."
  log "Backup of original config: ${backup}"
}

# ---- main
require_root
if [[ ! -f "$WG_CONF" ]]; then
  err "WireGuard config not found: ${WG_CONF}"
  exit 1
fi

while true; do
  CLIENT_NAME="$(select_client)"              # STDOUT = chosen client
  CLIENT_NAME="$(sanitize_name "$CLIENT_NAME")"
  CLIENT_DIR="${CLIENTS_DIR}/${CLIENT_NAME}"
  if [[ ! -d "$CLIENT_DIR" ]]; then
    err "Client directory not found: ${CLIENT_DIR}"
    continue
  fi

  PUBKEY="$(client_pubkey_from_dir "$CLIENT_NAME")"
  ALLOWED="$(peer_allowed_ip_from_conf "$PUBKEY")"

  echo >&2
  echo "== Selected client ==" >&2
  echo "Name       : $CLIENT_NAME" >&2
  echo "PublicKey  : ${PUBKEY:0:6}…${PUBKEY: -6}" >&2
  [[ -n "$ALLOWED" ]] && echo "AllowedIPs : $ALLOWED" >&2
  echo >&2
  echo "Actions:" >&2
  echo "  1) DELETE this client" >&2
  echo "  2) DRY-RUN delete (no changes)" >&2
  echo "  0) Back / Pick another client" >&2
  echo -n "Selection: " >&2
  read -r act

  case "$act" in
    1)
      if confirm "This will REMOVE the peer and DELETE files for '$CLIENT_NAME'. Continue?"; then
        remove_peer "$CLIENT_NAME" "$PUBKEY" 0
      else
        echo "Cancelled." >&2
      fi
      ;;
    2)
      echo "DRY-RUN selected. No changes will be made." >&2
      remove_peer "$CLIENT_NAME" "$PUBKEY" 1
      ;;
    0) ;;
    *) echo "Invalid selection." >&2 ;;
  esac

  echo >&2
  if ! confirm "Do you want to manage another client?"; then
    echo "Bye." >&2
    exit 0
  fi
done

