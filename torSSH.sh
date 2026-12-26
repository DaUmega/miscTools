#!/usr/bin/env bash
# tor-ssh: minimal Tor hidden-service SSH toolkit.
# Works on Debian/Ubuntu (apt) and Arch/CachyOS (pacman).
#
# Direct run, no TTY (everything comes in as args; needs passwordless sudo or root):
#   curl -fsSL https://raw.githubusercontent.com/DaUmega/miscTools/refs/heads/main/torSSH.sh | bash -s -- install
#
#   install [key] [--tor-only]  server: install tor + openssh, harden sshd,
                               open sshd port in active ufw if blocked,
#                               open sshd port in active ufw if blocked
#                               --tor-only also binds sshd to 127.0.0.1,
#                               so it stops answering on the LAN
#   serve                    server: create hidden service, print .onion
#   unserve                  server: remove hidden service (keys backed up)
#   onion                    server: show .onion address
#   keygen [--force]         client: new ed25519 keypair, print pubkey
#   auth "ssh-ed25519 AAAA"  server: add pubkey to authorized_keys
#   connect user@onion       client: ssh to .onion over tor
#   tunnel user@onion [port] client: SOCKS5 proxy over tor (default 1080)
#
# Env: TOR_SOCKS (default 127.0.0.1:9050, e.g. 127.0.0.1:9150 for
# Tor Browser), TOR_SSH_USER (account to harden/authorize when run
# under sudo, default: the sudo caller).
set -euo pipefail

TOR_HS_DIR=${TOR_HS_DIR:-/var/lib/tor/ssh_hidden}
TORRC=${TORRC:-/etc/tor/torrc}
SSHD=${SSHD:-/etc/ssh/sshd_config}
TOR_SOCKS=${TOR_SOCKS:-127.0.0.1:9050}
BEGIN="# BEGIN tor-ssh"
END="# END tor-ssh"

die() { echo "error: $*" >&2; exit 1; }

run_root() { # sudo only when not already root
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

target_user() { echo "${TOR_SSH_USER:-${SUDO_USER:-$USER}}"; }
target_home() {
  if [ -n "${TOR_SSH_HOME:-}" ]; then echo "$TOR_SSH_HOME"; return; fi
  getent passwd "$(target_user)" | cut -d: -f6
}

distro() {
  if command -v pacman >/dev/null; then echo arch
  elif command -v apt-get >/dev/null; then echo debian
  elif command -v dnf >/dev/null; then echo fedora
  else echo unknown; fi
}

ssh_pkg() { # openssh server package name differs per distro
  case "$(distro)" in arch) echo openssh ;; *) echo openssh-server ;; esac
}

nc_pkg() { # an nc that can do SOCKS5, package name per distro
  case "$(distro)" in
    arch) echo openbsd-netcat ;;
    fedora) echo nmap-ncat ;;
    *) echo netcat-openbsd ;;
  esac
}

install_pkgs() {
  case "$(distro)" in
    debian)
      run_root apt-get update -qq
      run_root env DEBIAN_FRONTEND=noninteractive \
        apt-get install -y -qq --no-install-recommends "$@"
      ;;
    arch)
      # No -Sy here: refreshing the database then installing single
      # packages is a partial upgrade, which Arch does not support.
      # If the database is stale, run pacman -Syu yourself first.
      run_root pacman -S --needed --noconfirm "$@"
      ;;
    fedora) run_root dnf install -y -q "$@" ;;
    *) die "unsupported distro; install manually: $*" ;;
  esac
}

need_nc() { # client-side: ensure an nc that can do SOCKS5 exists
  command -v nc >/dev/null && return 0
  install_pkgs "$(nc_pkg)"
}

proxy_cmd() { # ProxyCommand resolving .onion through tor's SOCKS
  # Capture first: nc -h exits nonzero, and under pipefail that
  # used to flip this test to the ncat branch even when nc was fine.
  local help
  help=$(nc -h 2>&1 || true)
  if printf '%s' "$help" | grep -q -- '-X'; then
    echo "nc -X 5 -x $TOR_SOCKS %h %p"
  elif command -v ncat >/dev/null; then
    echo "ncat --proxy-type socks5 --proxy $TOR_SOCKS %h %p"
  else
    die "nc has no SOCKS5 support (-X) and ncat is missing; install $(nc_pkg)"
  fi
}

tor_user() {
  local u
  for u in debian-tor tor toranon _tor; do
    id "$u" >/dev/null 2>&1 && { echo "$u"; return 0; }
  done
  return 1
}

ssh_unit() { # Debian calls it ssh, Arch/Fedora call it sshd
  if systemctl cat ssh.service >/dev/null 2>&1; then echo ssh
  elif systemctl cat sshd.service >/dev/null 2>&1; then echo sshd
  else echo ""; fi
}

sshd_port() { # actual port sshd will use, for the hidden service
  local p
  p=$(run_root sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' || true)
  echo "${p:-22}"
}

sshd_set() { # fallback when there is no sshd_config.d drop-in support
  run_root sed -i -E "s/^#?${1}[[:space:]].*/${1} ${2}/" "$SSHD"
  run_root grep -qiE "^${1}[[:space:]]" "$SSHD" \
    || echo "${1} ${2}" | run_root tee -a "$SSHD" >/dev/null
}

harden_sshd() { # $1 = tor-only (1/0)
  local user conf
  user=$(target_user)
  [[ $user =~ ^[a-z_][a-z0-9_-]*$ ]] || die "bad username: $user"
  conf="# tor-ssh hardening, managed by torSSH.sh
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
PermitRootLogin no
PermitEmptyPasswords no
AllowUsers $user
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowAgentForwarding no
PermitTunnel no
ClientAliveInterval 300
ClientAliveCountMax 2"
  # AllowTcpForwarding stays on: the tunnel command needs it.
  [ "$1" = "1" ] && conf="$conf
ListenAddress 127.0.0.1"
  if grep -qE '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d' "$SSHD"; then
    # Drop-in wins: sshd uses the first value it reads, and the
    # Include sits at the top of both Debian and Arch configs.
    # 00- prefix beats later drop-ins too.
    run_root mkdir -p /etc/ssh/sshd_config.d
    printf '%s\n' "$conf" | run_root tee /etc/ssh/sshd_config.d/00-tor-ssh.conf >/dev/null
    run_root chmod 600 /etc/ssh/sshd_config.d/00-tor-ssh.conf
  else
    local k v
    while read -r k v; do
      case "$k" in ''|'#'*) continue ;; esac
      sshd_set "$k" "$v"
    done <<< "$conf"
  fi
  run_root ssh-keygen -A >/dev/null 2>&1 || true
  run_root sshd -t || die "sshd config test failed, not restarting sshd"
}

open_ufw_ssh() { # $1 = tor-only (1/0); only touch an active ufw
  if [ "$1" = "1" ]; then
    echo "ufw: tor-only loopback bind, no inbound SSH rule needed"
    return 0
  fi
  command -v ufw >/dev/null 2>&1 || { echo "ufw: not installed, skipping"; return 0; }

  local status verbose port first num action
  status=$(run_root ufw status numbered 2>/dev/null || true)
  case "$status" in
    *"Status: active"*) ;;
    *) echo "ufw: inactive, leaving it alone"; return 0 ;;
  esac

  port=$(sshd_port)
  # Ufw is first-match. Find the first unrestricted inbound rule for
  # the sshd port (or the OpenSSH app profile when the port is 22).
  first=$(printf '%s\n' "$status" \
    | sed -nE 's/^\[[[:space:]]*([0-9]+)\][[:space:]]+/\1 /p' \
    | awk -v p="$port" '
        { num=$1; to=$2; action=$3; dir=$4; from=$5
          if ($3 == "(v6)") { action=$4; dir=$5; from=$6 }
          if (dir == "IN" && from == "Anywhere" &&
              (to == p || to == p "/tcp" || (p == 22 && to == "OpenSSH"))) {
            print num, action; exit
          }
        }')
  num=${first%% *}; action=${first##* }
  case "$action" in
    ALLOW|LIMIT)
      echo "ufw: SSH port $port/tcp already allowed"
      return 0
      ;;
    DENY|REJECT)
      # Insert before the blocking rule; appending after it would
      # never match.
      echo "ufw: SSH port $port/tcp blocked by rule $num, inserting allow"
      run_root ufw insert "$num" allow "$port/tcp" comment 'torSSH'
      return 0
      ;;
  esac

  verbose=$(run_root ufw status verbose 2>/dev/null || true)
  if printf '%s\n' "$verbose" | grep -q 'Default: allow (incoming)'; then
    echo "ufw: default incoming policy allows SSH port $port/tcp"
  else
    echo "ufw: opening SSH port $port/tcp"
    run_root ufw allow "$port/tcp" comment 'torSSH'
  fi
}

cmd_install() {
  local key="" tor_only=0 a
  for a in "$@"; do
    case "$a" in
      --tor-only) tor_only=1 ;;
      ssh-*|ecdsa-*|sk-*) key=$a ;;
      *) die "unknown install argument: $a" ;;
    esac
  done
  install_pkgs tor "$(ssh_pkg)"
  [ -f "$SSHD" ] || die "no $SSHD"
  # Never kill password auth before a key exists, that is how
  # lockouts happen. Keys may live in files or in your agent
  # (Bitwarden); an explicit arg wins.
  local home; home=$(target_home)
  [ -n "$home" ] || die "cannot find home for user $(target_user)"
  if [ ! -s "$home/.ssh/authorized_keys" ]; then
    [ -n "$key" ] || key=$(ssh-add -L 2>/dev/null | grep -E '^(ssh|ecdsa|sk)-' | head -1 || true)
    [ -n "$key" ] || die "no key found: pass one as arg, unlock it in Bitwarden, or run keygen + auth first"
    cmd_auth "$key"
  fi
  run_root cp -n "$SSHD" "$SSHD.bak.$(date +%s)" 2>/dev/null || true
  harden_sshd "$tor_only"
  open_ufw_ssh "$tor_only"
  run_root systemctl enable --now tor
  local unit; unit=$(ssh_unit)
  [ -n "$unit" ] || die "no ssh/sshd systemd unit found"
  run_root systemctl enable "$unit" >/dev/null
  run_root systemctl restart "$unit"
  echo "installed and hardened (user: $(target_user), tor-only bind: $tor_only)"
  echo "next: $0 serve"
}

cmd_serve() {
  run_root mkdir -p "$(dirname "$TOR_HS_DIR")" "$(dirname "$TORRC")"
  run_root touch "$TORRC"
  run_root mkdir -p "$TOR_HS_DIR"
  local u; u=$(tor_user || true)
  [ -n "$u" ] && run_root chown "$u:$u" "$TOR_HS_DIR"
  run_root chmod 700 "$TOR_HS_DIR"
  run_root cp "$TORRC" "$TORRC.bak.$(date +%s)"
  run_root awk -v dir="$TOR_HS_DIR" -v begin="$BEGIN" -v end="$END" '
    $0 == begin { inmark=1; next }
    $0 == end { inmark=0; next }
    inmark { next }
    $1 == "HiddenServiceDir" && $2 == dir { skip=1; next }
    $1 == "HiddenServiceDir" { skip=0 }
    skip && $1 == "HiddenServicePort" { next }
    { skip=0; print }
  ' "$TORRC" | run_root tee "$TORRC.tmp" >/dev/null \
    && run_root mv "$TORRC.tmp" "$TORRC"
  printf '\n%s\nHiddenServiceDir %s\nHiddenServiceVersion 3\nHiddenServicePort 22 127.0.0.1:%s\n%s\n' \
    "$BEGIN" "$TOR_HS_DIR" "$(sshd_port)" "$END" \
    | run_root tee -a "$TORRC" >/dev/null
  if [ -n "$u" ]; then
    run_root sudo -u "$u" tor --verify-config -f "$TORRC" >/dev/null 2>&1 \
      || echo "warning: tor --verify-config failed, check $TORRC" >&2
  fi
  run_root systemctl restart tor
  local i
  for i in $(seq 1 60); do
    run_root test -f "$TOR_HS_DIR/hostname" && break
    sleep 1
  done
  run_root cat "$TOR_HS_DIR/hostname" 2>/dev/null \
    || die "no hostname yet; see 'sudo journalctl -u tor'"
}

cmd_unserve() {
  run_root sed -i "/$BEGIN/,/$END/d" "$TORRC"
  if run_root test -d "$TOR_HS_DIR"; then
    # Back the keys up instead of deleting: restoring this folder
    # brings the same .onion back.
    local bak="$TOR_HS_DIR.bak.$(date +%s)"
    run_root mv "$TOR_HS_DIR" "$bak"
    echo "hidden service keys backed up to $bak"
  fi
  run_root systemctl restart tor
  echo "hidden service removed"
}

cmd_onion() {
  run_root cat "$TOR_HS_DIR/hostname" 2>/dev/null \
    || die "no hidden service yet; run: $0 serve"
}

cmd_keygen() { # keygen [--force]
  local home; home=$(target_home)
  if [ -e "$home/.ssh/id_ed25519" ] && [ "${1:-}" != "--force" ]; then
    die "key exists; pass --force to overwrite"
  fi
  [ "${1:-}" = "--force" ] && rm -f "$home/.ssh/id_ed25519" "$home/.ssh/id_ed25519.pub"
  install -m 700 -d "$home/.ssh"
  ssh-keygen -q -t ed25519 -f "$home/.ssh/id_ed25519" -N "" \
    -C "$(target_user)@$(hostname)"
  chmod 600 "$home/.ssh/id_ed25519"
  cat "$home/.ssh/id_ed25519.pub"
}

cmd_auth() {
  local key=${1:?usage: tor-ssh auth '"ssh-ed25519 AAAA..."'}
  # Validate the key parses, and dedupe on the key blob, not the
  # whole line, so a changed comment does not duplicate it.
  printf '%s\n' "$key" | ssh-keygen -l -f /dev/stdin >/dev/null 2>&1 \
    || die "that does not parse as a public key"
  local home blob; home=$(target_home)
  blob=$(printf '%s' "$key" | awk '{print $2}')
  install -m 700 -d "$home/.ssh"
  touch "$home/.ssh/authorized_keys"
  chmod 600 "$home/.ssh/authorized_keys"
  if awk '{print $2}' "$home/.ssh/authorized_keys" | grep -qxF "$blob"; then
    echo "key already authorized"
  else
    printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
    echo "key added for $(target_user)"
  fi
  # When run under sudo, files must belong to the target user.
  if [ "$(id -u)" -eq 0 ] && [ "$(target_user)" != "root" ] \
     && id "$(target_user)" >/dev/null 2>&1; then
    chown -R "$(target_user)" "$home/.ssh"
  fi
}

check_target() {
  case "$1" in
    *@*.onion|*@*.onion:*) ;;
    *) die "target should look like user@<address>.onion" ;;
  esac
}

cmd_connect() { # connect user@onion [extra ssh args...]
  [ $# -ge 1 ] || die "usage: tor-ssh connect user@onion"
  check_target "$1"
  need_nc
  ssh -o "ProxyCommand=$(proxy_cmd)" \
      -o StrictHostKeyChecking=accept-new \
      -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
      "$@"
}

cmd_tunnel() { # tunnel user@onion [port]
  local target=${1:?usage: tor-ssh tunnel user@onion [port]} port=${2:-1080}
  check_target "$target"
  [[ $port =~ ^[0-9]+$ ]] || die "port must be a number"
  need_nc
  echo "SOCKS5 on 127.0.0.1:$port, Ctrl-C to stop"
  exec ssh -o "ProxyCommand=$(proxy_cmd)" \
      -o StrictHostKeyChecking=accept-new \
      -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
      -D "127.0.0.1:$port" -N "$target"
}

usage() {
  cat <<EOF
usage: tor-ssh <command>
  install [key] [--tor-only]  server: install tor + openssh, harden sshd,
                               open sshd port in active ufw if blocked
  serve                    server: create hidden service, print .onion
  unserve                  server: remove hidden service (keys backed up)
  onion                    server: show .onion address
  keygen [--force]         client: new ed25519 keypair, print pubkey
  auth "ssh-ed25519 AAAA"  server: add pubkey to authorized_keys
  connect user@onion       client: ssh to .onion over tor
  tunnel user@onion [port] client: SOCKS5 proxy over tor (default 1080)
env: TOR_SOCKS (default 127.0.0.1:9050), TOR_SSH_USER
EOF
  exit 1
}

main() {
  case "${1:-}" in
    install|serve|unserve|onion|keygen|auth|connect|tunnel) "cmd_$1" "${@:2}" ;;
    *) usage ;;
  esac
}

# Sourcing the file loads functions without running, for tests.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
