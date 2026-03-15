# --- Add Steven Black adlist(s) and update gravity ---
apt install -y sqlite3 curl >/dev/null 2>&1 || true
GRAVITY_DB="/etc/pihole/gravity.db"

# Base list
sqlite3 "$GRAVITY_DB" "INSERT OR IGNORE INTO adlist (address, enabled, comment) VALUES ('https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts', 1, 'StevenBlack base');"

# Optional: add variants (uncomment those you want)
# sqlite3 "$GRAVITY_DB" "INSERT OR IGNORE INTO adlist (address, enabled, comment) VALUES ('https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/fakenews/hosts', 1, 'StevenBlack fakenews');"
# sqlite3 "$GRAVITY_DB" "INSERT OR IGNORE INTO adlist (address, enabled, comment) VALUES ('https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/gambling/hosts', 1, 'StevenBlack gambling');"
# sqlite3 "$GRAVITY_DB" "INSERT OR IGNORE INTO adlist (address, enabled, comment) VALUES ('https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/social/hosts', 1, 'StevenBlack social');"

# Refresh gravity
pihole -g
