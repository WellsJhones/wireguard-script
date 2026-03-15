#!/usr/bin/env bash
set -euo pipefail

# === Automated Pi-hole + WireGuard DNS integration ===
# Runs Pi-hole in fully unattended mode and prepares it for wg0 clients.

need_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Run as root: sudo bash $0"
    exit 1
  fi
}

need_root

echo "==> Updating apt and installing dependencies..."
apt update -y
apt install -y curl git dnsutils

# -----------------------------
# 1. CREATE PIHOLE DIR FIRST
# -----------------------------
echo "==> Creating /etc/pihole directory..."
mkdir -p /etc/pihole

# -----------------------------
# 2. WRITE UNATTENDED CONFIG
# -----------------------------
echo "==> Writing Pi-hole unattended setupVars.conf..."
cat >/etc/pihole/setupVars.conf <<EOF
PIHOLE_INTERFACE=wg0
IPV4_ADDRESS=10.16.0.1/24
IPV6_ADDRESS=
QUERY_LOGGING=true
INSTALL_WEB_SERVER=true
INSTALL_WEB_INTERFACE=true
LIGHTTPD_ENABLED=true

# DNS UPSTREAM (Cloudflare)
PIHOLE_DNS_1=1.1.1.1
PIHOLE_DNS_2=1.0.0.1

# DNS behavior
DNS_FQDN_REQUIRED=true
DNS_BOGUS_PRIV=true
DNSMASQ_LISTENING=all

# DHCP disabled (WireGuard does not use DHCP)
DHCP_ACTIVE=false
EOF

# -----------------------------
# 3. RUN PI-HOLE INSTALLER
# -----------------------------
echo "==> Running Pi-hole unattended installation..."
curl -sSL https://install.pi-hole.net | bash /dev/stdin --unattended

# -----------------------------
# 4. ALLOW WIREGUARD SUBNET
# -----------------------------
echo "==> Configuring Pi-hole DNS binding + WG subnet..."
echo "interface=wg0" >> /etc/dnsmasq.d/01-pihole.conf
echo "local-service" >> /etc/dnsmasq.d/01-pihole.conf

# -----------------------------
# 5. RESTART PIHOLE SERVICES
# -----------------------------
echo "==> Restarting Pi-hole DNS..."
pihole restartdns

echo ""
echo "========================================"
echo " Pi-hole Installed & Integrated w/ WG 👌"
echo "========================================"
echo "Admin Panel:  http://10.16.0.1/admin"
echo "Clients will automatically use Pi-hole because"
echo "you already added:  DNS = 10.16.0.1"
echo "========================================"
