
#!/usr/bin/env bash
set -euo pipefail

# Direct Ethernet configuration
SUBNET="192.168.50"
PROFILE_TYPE="802-3-ethernet"

usage() {
    echo "Usage: $0 {on 1|on 2|off}"
    exit 1
}

[[ $EUID -eq 0 ]] || {
    echo "Run with sudo."
    exit 1
}

[[ $# -ge 1 ]] || usage

# Find Ethernet connection profiles automatically
mapfile -t PROFILES < <(
    nmcli -t -f NAME,TYPE connection show |
    grep ":${PROFILE_TYPE}$" |
    sed "s/:${PROFILE_TYPE}$//"
)

if [[ ${#PROFILES[@]} -eq 0 ]]; then
    echo "No Ethernet connection profile found."
    exit 1
elif [[ ${#PROFILES[@]} -gt 1 ]]; then
    echo "Multiple Ethernet profiles found:"
    printf '  %s\n' "${PROFILES[@]}"
    echo "Please remove ambiguity or select a profile manually."
    exit 1
fi

PROFILE="${PROFILES[0]}"

case "$1" in
    on)
        [[ $# -eq 2 ]] || usage

        case "$2" in
            1) IP="${SUBNET}.1/24" ;;
            2) IP="${SUBNET}.2/24" ;;
            *) usage ;;
        esac

        echo "Enabling direct Ethernet: $PROFILE -> $IP"

        nmcli connection modify "$PROFILE" \
            ipv4.method manual \
            ipv4.addresses "$IP" \
            ipv4.gateway "" \
            ipv4.dns "" \
            ipv4.never-default yes \
            ipv6.method disabled

        nmcli connection up "$PROFILE"
        echo "Direct Ethernet enabled."
        ;;

    off)
        echo "Restoring automatic network configuration: $PROFILE"

        nmcli connection modify "$PROFILE" \
            ipv4.method auto \
            ipv4.addresses "" \
            ipv4.gateway "" \
            ipv4.dns "" \
            ipv4.never-default no \
            ipv6.method auto

        nmcli connection up "$PROFILE"
        echo "Automatic network configuration restored."
        ;;

    *)
        usage
        ;;
esac
