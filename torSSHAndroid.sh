#!/data/data/com.termux/files/usr/bin/bash
# Universal Termux Tor+SSH setup for Android (LineageOS friendly).
#
# Run it INSIDE Termux, one of these ways:
#   curl -fsSL https://raw.githubusercontent.com/DaUmega/miscTools/refs/heads/main/torSSHAndroid.sh | bash
#   bash torSSHAndroid.sh
#   bash torSSHAndroid.sh ai@youraddress.onion   (setup, then connect)
#
# "cannot execute: required file not found" means the shebang
# interpreter above does not exist on the phone: Termux is not
# installed, it is a fork with a different package name, or the
# file was saved with CRLF line endings. Running it through
# `bash script` or `curl | bash` skips the shebang entirely.
# Get Termux from F-Droid or GitHub, not the Play Store build,
# which is years out of date and breaks package installs.
set -euo pipefail

# Refuse to run outside Termux (adb shell, another terminal app).
# $PREFIX is set by Termux itself and points at its own tree.
if [ -z "${PREFIX:-}" ] || [ ! -d "$PREFIX" ]; then
  echo "[!] Not running inside Termux (no \$PREFIX)." >&2
  echo "    Install Termux from F-Droid, open it, run this there." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "[*] Updating Termux packages..."
pkg update -y
# --force-confdef/--force-confold: never prompt on conffiles (dpkg would read
# stdin, which is the finished curl pipe under `curl | bash`, and die on EOF).
apt upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"

echo "[*] Installing required packages..."
# curl and ca-certificates were missing before: the bootstrap
# check at the end calls curl, so a fresh phone failed there.
pkg install -y openssh tor torsocks nano curl ca-certificates

# Hold a wake lock so Tor/SSH survive with the screen off (needs
# the Termux:API app plus the termux-api package; both optional).
# Also set: Settings > Apps > Termux > Battery > Unrestricted.
command -v termux-wake-lock >/dev/null && termux-wake-lock 2>/dev/null || true

SSH_DIR="$HOME/.ssh"
KEY="$SSH_DIR/id_ed25519"
TOR_DIR="$HOME/.tor"
TORRC="$TOR_DIR/torrc"
PIDF="$TOR_DIR/tor.pid"
TORSOCKS_CONF="$PREFIX/etc/tor/torsocks.conf"

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

if [ ! -f "$KEY" ]; then
  echo "[*] Generating SSH key (ed25519)..."
  ssh-keygen -t ed25519 -a 100 -f "$KEY" -N ""
else
  echo "[*] SSH key already exists, skipping generation."
fi
chmod 600 "$KEY"
chmod 644 "$KEY.pub"

echo
echo "==== YOUR SSH PUBLIC KEY ===="
cat "$KEY.pub"
echo "============================="
echo "Add this to ~/.ssh/authorized_keys on the server."
echo

mkdir -p "$TOR_DIR"
chmod 700 "$TOR_DIR"

# Rewrite the torrc every run instead of only creating it once,
# so fixes here reach phones that already ran an older version.
# DataDirectory must be explicit: tor otherwise defaults to
# ~/.tor anyway, but a stale or root-owned dir breaks startup
# with a vague permission error.
echo "[*] Writing Tor config..."
cat > "$TORRC" <<EOF
DataDirectory $TOR_DIR/data
SocksPort 127.0.0.1:9050
DNSPort 127.0.0.1:9053
PidFile $PIDF
AvoidDiskWrites 1
Log notice file $TOR_DIR/tor.log
EOF
mkdir -p "$TOR_DIR/data"
chmod 700 "$TOR_DIR/data"

echo "[*] Configuring torsocks..."
mkdir -p "$(dirname "$TORSOCKS_CONF")"
cat > "$TORSOCKS_CONF" <<'EOF'
TorAddress 127.0.0.1
TorPort 9050
EOF

echo "[*] Starting Tor..."
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then
  echo "[*] Tor already running (pid $(cat "$PIDF"))."
else
  rm -f "$PIDF"
  nohup tor -f "$TORRC" >"$TOR_DIR/tor-stdout.log" 2>&1 &
  # tor writes its own PidFile; wait briefly for it to appear.
  for _ in 1 2 3 4 5; do
    [ -f "$PIDF" ] && break
    sleep 1
  done
fi

echo "[*] Waiting for a Tor circuit (up to ~90s)..."
ok=0
for _ in $(seq 1 18); do
  if torsocks curl -s --max-time 8 https://check.torproject.org/api/ip 2>/dev/null | grep -q '"IsTor":true'; then
    ok=1
    break
  fi
  sleep 5
done
if [ "$ok" -eq 0 ]; then
  echo "[!] Tor is not bootstrapped. Last log lines:"
  tail -n 20 "$TOR_DIR/tor.log" 2>/dev/null || true
  exit 1
fi

echo
echo "[✓] Tor is working."

# Optional: pass a target and connect right away.
#   bash torSSHAndroid.sh ai@youraddress.onion
if [ -n "${1:-}" ]; then
  echo "[*] Connecting to $1 over Tor..."
  exec torsocks ssh -o StrictHostKeyChecking=accept-new \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=4 "$1"
fi

echo "You can now connect with:"
echo "  torsocks ssh user@toraddress.onion"
echo "Or rerun with a target:  bash torSSHAndroid.sh ai@toraddress.onion"
