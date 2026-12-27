#!/data/data/com.termux/files/usr/bin/bash
# Termux Tor + SSH client setup (LineageOS friendly).
#   curl -fsSL https://raw.githubusercontent.com/DaUmega/miscTools/refs/heads/main/torSSHAndroid.sh | bash
#   bash torSSHAndroid.sh [user@address.onion]
set -euo pipefail

[ -n "${PREFIX:-}" ] && [ -d "$PREFIX" ] || { echo "Run inside Termux." >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

# </dev/null: under curl|bash, stdin is the script itself; apt must not eat it.
pkg update -y </dev/null
apt upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" </dev/null
# libandroid-execinfo: tor links it but the Termux tor package does not
# declare it, so without this tor dies instantly with a linker error.
pkg install -y openssh tor torsocks nano curl ca-certificates libandroid-execinfo </dev/null
tor --version >/dev/null 2>&1 || { echo "[!] tor cannot execute:" >&2; tor --version; exit 1; }
command -v termux-wake-lock >/dev/null && termux-wake-lock 2>/dev/null || true

KEY="$HOME/.ssh/id_ed25519"
TOR_DIR="$HOME/.tor"
mkdir -p "$HOME/.ssh" "$TOR_DIR/data" "$PREFIX/etc/tor"
chmod 700 "$HOME/.ssh" "$TOR_DIR" "$TOR_DIR/data"

[ -f "$KEY" ] || ssh-keygen -t ed25519 -a 100 -f "$KEY" -N "" </dev/null
[ -f "$KEY.pub" ] || ssh-keygen -y -f "$KEY" >"$KEY.pub"
chmod 600 "$KEY"
chmod 644 "$KEY.pub"
echo "==== YOUR SSH PUBLIC KEY ===="
cat "$KEY.pub"
echo "Add to ~/.ssh/authorized_keys on the server."

cat >"$TOR_DIR/torrc" <<EOF
DataDirectory $TOR_DIR/data
SocksPort 127.0.0.1:9050
DNSPort 127.0.0.1:9053
PidFile $TOR_DIR/tor.pid
AvoidDiskWrites 1
Log notice file $TOR_DIR/tor.log
Log notice stdout
EOF
printf 'TorAddress 127.0.0.1\nTorPort 9050\n' >"$PREFIX/etc/tor/torsocks.conf"

# Both logs: early fatal errors land in tor-stdout.log, bootstrap in tor.log.
logs() { tail -n 20 "$TOR_DIR/tor.log" "$TOR_DIR/tor-stdout.log" 2>/dev/null; }

if [ -f "$TOR_DIR/tor.pid" ] && grep -qa tor "/proc/$(cat "$TOR_DIR/tor.pid")/cmdline" 2>/dev/null; then
  TOR_PID="$(cat "$TOR_DIR/tor.pid")"
  echo "[*] Tor already running (pid $TOR_PID)."
else
  rm -f "$TOR_DIR/tor.pid"
  nohup tor -f "$TOR_DIR/torrc" </dev/null >>"$TOR_DIR/tor-stdout.log" 2>&1 &
  TOR_PID=$!
  sleep 2
  kill -0 "$TOR_PID" 2>/dev/null || { echo "[!] Tor died on startup:" >&2; logs >&2; exit 1; }
  echo "[*] Tor started (pid $TOR_PID)."
fi

echo "[*] Waiting for a Tor circuit (up to ~90s)..."
ok=0
for _ in $(seq 18); do
  kill -0 "$TOR_PID" 2>/dev/null || { echo "[!] Tor died bootstrapping:" >&2; logs >&2; exit 1; }
  torsocks curl -s --max-time 8 https://check.torproject.org/api/ip </dev/null 2>/dev/null |
    grep -q '"IsTor":true' && { ok=1; break; }
  sleep 5
done
[ "$ok" = 1 ] || { echo "[!] Tor not bootstrapped:" >&2; logs >&2; exit 1; }
echo "[✓] Tor is working."

if [ -n "${1:-}" ]; then
  exec torsocks ssh -o StrictHostKeyChecking=accept-new \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=4 "$1"
fi
echo "Connect with: torsocks ssh user@toraddress.onion"
