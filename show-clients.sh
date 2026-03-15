#!/usr/bin/env bash
set -euo pipefail

# Simple interactive WireGuard client browser
# - Lists clients from /etc/wireguard/clients/
# - Lets you pick a client, then choose:
#     1) Show .conf (for PC)
#     2) Show QR (ANSI)  [requires: qrencode]
#     3) Generate QR PNG [requires: qrencode]
# - Menu text is printed to STDERR; only the chosen value is printed to STDOUT
#   so command substitution won't capture the menu itself.

WG_CLIENTS_DIR="/etc/wireguard/clients"

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run as root: sudo bash $0" >&2
    exit 1
  fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

list_clients() {
  [[ -d "$WG_CLIENTS_DIR" ]] || return 0
  # One directory per client, name is folder name
  find "$WG_CLIENTS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
}

client_conf_path() {
  local name="$1" dir="${WG_CLIENTS_DIR}/${name}"
  local conf="${dir}/${name}.conf"
  if [[ -f "$conf" ]]; then
    echo "$conf"; return
  fi
  # Fallback: first .conf in the dir
  conf="$(find "$dir" -maxdepth 1 -type f -name '*.conf' | head -n1 || true)"
  echo "${conf:-}"
}

client_qr_png_path() {
  local name="$1" dir="${WG_CLIENTS_DIR}/${name}"
  echo "${dir}/${name}-qrcode.png"
}

select_client() {
  mapfile -t CLIENTS < <(list_clients)
  if ((${#CLIENTS[@]}==0)); then
    echo "No clients found in ${WG_CLIENTS_DIR}." >&2
    exit 0
  fi

  # Print menu to STDERR so it won't be captured
  echo "Select a client:" >&2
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
    # Only print the chosen name to STDOUT (nothing else)
    echo "${CLIENTS[n-1]}"
    return
  done
}

client_actions_menu() {
  local name="$1"
  local conf; conf="$(client_conf_path "$name")"
  if [[ -z "$conf" || ! -f "$conf" ]]; then
    echo "ERROR: Could not find a .conf for client '${name}'." >&2
    return 1
  fi

  while true; do
    echo >&2
    echo "== Client: ${name} ==" >&2
    echo "Config file: $conf" >&2
    echo >&2
    echo "Choose an action:" >&2
    echo "  1) Show client config (.conf)  [Sensitive: contains PrivateKey]" >&2
    echo "  2) Show QR in terminal (ANSI)  [requires: qrencode]" >&2
    echo "  3) Generate/refresh QR PNG and show path [requires: qrencode]" >&2
    echo "  0) Back/Exit" >&2
    echo -n "Selection: " >&2
    read -r act

    case "$act" in
      1)
        echo >&2
        echo "⚠️  WARNING: This file contains the client's PRIVATE KEY." >&2
        echo "Press Enter to reveal, or Ctrl+C to abort." >&2
        read -r _
        echo "----- BEGIN ${name}.conf -----"
        cat "$conf"
        echo "----- END ${name}.conf -----"
        ;;
      2)
        if ! command_exists qrencode; then
          echo "qrencode is not installed. Install with: sudo apt install -y qrencode" >&2
          continue
        fi
        echo >&2
        echo "===== ${name} — QR Code (scan with WireGuard app) =====" >&2
        qrencode -t ansiutf8 < "$conf" || echo "QR render failed." >&2
        ;;
      3)
        if ! command_exists qrencode; then
          echo "qrencode is not installed. Install with: sudo apt install -y qrencode" >&2
          continue
        fi
        local png; png="$(client_qr_png_path "$name")"
        qrencode -o "$png" -s 8 < "$conf" \
          && echo "Saved QR PNG to: $png" >&2 \
          || echo "Failed to generate QR PNG." >&2
        ;;
      0)
        break
        ;;
      *)
        echo "Invalid selection." >&2
        ;;
    esac
  done
}

# ---- main
require_root
CLIENT="$(select_client)"     # only the selected name is captured
client_actions_menu "$CLIENT"
