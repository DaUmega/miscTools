#!/bin/bash
# CachyOS post-install script (port of newMint.sh). Official repos only,
# plus an optional AUR section. Safe to re-run: installed packages,
# existing groups, existing config lines, and existing files are left
# alone, and one failed optional step does not kill the rest.
set -uo pipefail
[[ $EUID -eq 0 ]] && { echo "[!] Don't run as root."; exit 1; }

confirm() { # confirm "do thing" -> yes/no, EOF counts as no
    local c=""
    read -rp "[?] Do you want to $1? [y/N] " c || return 1
    [[ $c == [yY] ]] || { echo "[-] Skipped."; return 1; }
}
pac() { sudo pacman -S --needed --noconfirm "$@" || echo "[!] pacman failed for: $*"; }
have() { command -v "$1" &>/dev/null; }
installed() { pacman -Qq "$1" &>/dev/null; }
in_group() { id -nG "$USER" | tr ' ' '\n' | grep -qx "$1"; }
add_group() { # add_group <group>: no-op if already a member
    if in_group "$1"; then echo "[i] Already in $1 group."
    else sudo usermod -aG "$1" "$USER" && echo "[i] Added $USER to $1; log out and back in to apply."; fi
}

FISH=""
case "${SHELL:-}" in
    */fish) RC=~/.config/fish/config.fish; FISH=1; mkdir -p "${RC%/*}" ;;
    */zsh)  RC=~/.zshrc ;;
    *)      RC=~/.bashrc ;;
esac
rc_add() { # rc_add "<bash/zsh line>" "<fish line>": append once only
    local l=$1; [[ -n $FISH ]] && l=$2
    touch "$RC"
    grep -qxF "$l" "$RC" || echo "$l" >> "$RC"
}

aur() { # aur <pkg>: warn, make the user type the name, paru reviews
    local p=$1 t=""
    if installed "$p"; then echo "[i] $p already installed, skipping AUR."; return 0; fi
    echo -e "\n[!] '$p' is from the AUR: NOT official, an unreviewed build script that runs as you."
    echo "    Read the PKGBUILD and install scripts before approving. paru shows them for review."
    read -rp "[?] Type '$p' to install (anything else skips): " t || return 1
    [[ $t == "$p" ]] || { echo "[-] Skipped."; return 1; }
    have paru || pac paru
    have paru || { echo "[!] paru unavailable, skipping $p."; return 1; }
    paru -S --needed "$p"
}

detect_gpu() { # nvidia | amd | intel | none, no lspci needed
    if have nvidia-smi && nvidia-smi -L &>/dev/null; then echo nvidia
    elif [[ -d /sys/module/amdgpu ]]; then echo amd
    elif [[ -d /sys/module/i915 || -d /sys/module/xe ]]; then echo intel
    else echo none; fi
}

if confirm "update the system first (pacman -Syu)"; then
    # A failed full upgrade is the one failure worth stopping for:
    # installing new packages on a half-upgraded system is how Arch breaks.
    sudo pacman -Syu --noconfirm || { echo "[!] System update failed, stopping."; exit 1; }
fi

# Official-repo packages: "prompt|packages". Already-installed sets
# skip their prompt entirely, so re-runs only ask about what is missing.
for item in \
    "install common tools|curl wget git unzip pacman-contrib openssh rsync jq ripgrep tmux" \
    "install gaming support (CachyOS gaming meta + apps incl. Proton-CachyOS, plus Steam)|cachyos-gaming-meta cachyos-gaming-applications steam" \
    "install QEMU/KVM virtualization (QEMU + virt-manager + TPM support)|qemu-full virt-manager swtpm" \
    "install ffmpeg|ffmpeg" \
    "install Discord|discord" \
    "install Code - OSS (open-source VS Code)|code" \
    "install VLC|vlc vlc-plugins-all" \
    "install Xournal++|xournalpp" \
    "install Signal|signal-desktop" \
    "install Bitwarden|bitwarden" \
    "install qBittorrent|qbittorrent" \
    "install tor,torsocks|tor torsocks" \
    "install Nicotine+|nicotine+"; do
    pkgs=${item#*|}; missing=0
    for p in $pkgs; do installed "$p" || missing=1; done
    if [[ $missing -eq 0 ]]; then echo "[i] Already installed: $pkgs"
    elif confirm "${item%%|*}"; then pac $pkgs; fi
done

if confirm "install Docker (engine + compose + buildx)"; then
    pac docker docker-compose docker-buildx
    sudo systemctl enable --now docker.socket
    echo "[i] Note: docker group membership is root-equivalent."
    add_group docker
fi

# GPU detection + per-vendor container suggestions (only if docker is around).
if have docker; then
    case "$(detect_gpu)" in
        nvidia)
            if docker info 2>/dev/null | grep -qi nvidia; then
                echo "[i] Docker already sees the NVIDIA runtime (docker --gpus works)."
            elif confirm "install nvidia-container-toolkit (lets Docker containers use your NVIDIA GPU, AUR)"; then
                if aur nvidia-container-toolkit; then
                    sudo nvidia-ctk runtime configure --runtime=docker
                    sudo systemctl restart docker
                    docker info 2>/dev/null | grep -qi nvidia \
                        && echo "[✔] Docker NVIDIA runtime ready." \
                        || echo "[!] Still not visible; reboot, then check: docker info | grep -i nvidia"
                fi
            fi
            ;;
        amd)
            echo "[i] AMD GPU + Docker: containers need /dev/dri and the render group."
            if confirm "add yourself to the render group (GPU access for containers)"; then
                add_group render
            fi
            ;;
        intel)
            echo "[i] Intel GPU + Docker: pass --device /dev/dri to containers that need the GPU."
            ;;
    esac
fi

if have nvidia-smi && ! installed lib32-nvidia-utils; then
    echo "[!] NVIDIA GPU found but lib32-nvidia-utils is missing (needed for 32-bit games). Install the one matching your driver (see: chwd --list-installed)."
fi

if confirm "raise the NVIDIA shader cache limit to 12GB (CachyOS wiki tip, avoids recompiling shaders)"; then
    mkdir -p ~/.config/environment.d
    echo "__GL_SHADER_DISK_CACHE_SIZE=12000000000" > ~/.config/environment.d/gaming.conf
fi

if have virsh; then
    if confirm "enable libvirt for QEMU/KVM virtual machines"; then
        add_group libvirt
        sudo systemctl enable --now libvirtd.socket
        echo "[i] Create/manage VMs with: virt-manager"
    fi
    if sudo virsh net-info default &>/dev/null; then
        if confirm "enable the default libvirt NAT network"; then
            sudo virsh net-autostart default
            sudo virsh net-info default | grep -q '^Active:.*yes' || sudo virsh net-start default
        fi
    fi
else
    echo "[i] virsh not found, skipping libvirt setup."
fi

if [[ -x ~/.venv/bin/python ]]; then
    echo "[i] Python venv already exists at ~/.venv, leaving it alone."
elif confirm "create a python virtual environment (~/.venv)"; then
    pac python python-pip
    python -m venv ~/.venv && echo "[i] Activate: source ~/.venv/bin/activate (fish: activate.fish)"
fi

if have kwriteconfig6; then
    if confirm "set dark mode"; then plasma-apply-colorscheme BreezeDark || true; fi
    if confirm "enable Night Light"; then
        kwriteconfig6 --file kwinrc --group NightColor --key Active true
        have qdbus6 && qdbus6 org.kde.KWin /KWin reconfigure 2>/dev/null || true
    fi
    if confirm "never sleep/lock, screen off after 15 min idle (video playback inhibits this)"; then
        for p in AC Battery LowBattery; do
            kwriteconfig6 --file powerdevilrc --group $p --group Display --key DimDisplayWhenIdle false
            kwriteconfig6 --file powerdevilrc --group $p --group Display --key TurnOffDisplayWhenIdle true
            kwriteconfig6 --file powerdevilrc --group $p --group Display --key TurnOffDisplayIdleTimeoutSec 900
            kwriteconfig6 --file powerdevilrc --group $p --group Display --key LockBeforeTurnOffDisplay false
            kwriteconfig6 --file powerdevilrc --group $p --group SuspendAndShutdown --key AutoSuspendAction 0
            kwriteconfig6 --file powerdevilrc --group $p --group SuspendAndShutdown --key LidAction 0
        done
        kwriteconfig6 --file kscreenlockerrc --group Daemon --key Autolock false
        systemctl --user restart plasma-powerdevil.service 2>/dev/null || true
    fi
else
    echo "[i] KDE tools not found, skipping desktop settings."
fi

if confirm "disable shell history (and delete existing history files)"; then
    rc_add 'unset HISTFILE; HISTSIZE=0; SAVEHIST=0' 'set -g fish_private_mode 1'
    rm -f ~/.bash_history ~/.zsh_history ~/.local/share/fish/fish_history
    echo "[i] Applies to new shells ($RC)."
fi

echo "[i] Bitwarden SSH agent: open Bitwarden, log in, and enable the SSH agent in Settings first."
if confirm "add SSH_AUTH_SOCK to $RC"; then
    rc_add "export SSH_AUTH_SOCK=$HOME/.bitwarden-ssh-agent.sock" "set -gx SSH_AUTH_SOCK $HOME/.bitwarden-ssh-agent.sock"
fi

if confirm "set bootloader timeout to 3 seconds"; then
    if [[ -f /boot/limine.conf ]]; then
        # CachyOS default. Menu settings live in /boot/limine.conf and
        # apply on save; kernel params live in /etc/default/limine.
        if sudo test -w /boot/limine.conf; then
            sudo sed -i -E 's/^#?timeout:.*/timeout: 3/' /boot/limine.conf
            grep -q '^timeout:' /boot/limine.conf || echo 'timeout: 3' | sudo tee -a /boot/limine.conf >/dev/null
            echo "[i] Limine timeout set to 3 seconds."
        else
            echo "[!] /boot/limine.conf is not writable, skipping. Check the /boot mount."
        fi
    elif [[ -f /etc/default/grub ]] && have grub-mkconfig; then
        sudo sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=3/;s/^#\?\s*GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' /etc/default/grub
        sudo grub-mkconfig -o /boot/grub/grub.cfg
    elif lc="$(bootctl --print-esp-path 2>/dev/null)/loader/loader.conf" && [[ -f $lc ]]; then
        sudo sed -i '/^#\?timeout/d' "$lc"; echo "timeout 3" | sudo tee -a "$lc" >/dev/null
    else
        echo "[!] Unsupported bootloader, edit the timeout manually."
    fi
fi

if confirm "ignore lid switch in systemd (takes effect after reboot)"; then
    sudo mkdir -p /etc/systemd/logind.conf.d
    printf '[Login]\nHandleLidSwitch=ignore\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\n' \
        | sudo tee /etc/systemd/logind.conf.d/lid.conf >/dev/null
fi

# Server settings: unattended reboot after power loss. TPM unlocks the
# LUKS disk (passphrase stays as fallback), autologin reaches the
# desktop. Anyone who powers the box on gets the desktop; lock with
# Meta+L after use. Idle lock settings are left alone.
ini_set() { # ini_set <file> <section> <key> <value>: set one INI key
    local f=$1 sec=$2 key=$3 val=$4 tmp
    tmp=$(mktemp) || return 1
    sudo test -f "$f" && sudo cat "$f" > "$tmp"
    awk -v sec="[$sec]" -v key="$key" -v val="$val" '
        /^\[/ { if (insec && !done) { print key "=" val; done=1 }
                insec = ($0 == sec); if (insec) seen=1 }
        insec && $0 ~ "^" key "=" { if (!done) { print key "=" val; done=1 } next }
        { print }
        END { if (!seen) print sec
              if (!done) print key "=" val }' "$tmp" > "$tmp.new" \
        && sudo install -m 644 "$tmp.new" "$f"
    local rc=$?; rm -f "$tmp" "$tmp.new"; return $rc
}

if confirm "apply server settings (TPM disk auto-unlock + desktop autologin, for unattended reboot)"; then
    # TPM LUKS auto-unlock, bound to PCR 7 (Secure Boot state).
    uuid=$(sed -n 's/.*rd\.luks\.uuid=\([^ ]*\).*/\1/p' /proc/cmdline)
    dev=/dev/disk/by-uuid/$uuid
    if [[ -z $uuid || ! -b $dev ]]; then
        echo "[i] No LUKS root in kernel cmdline, skipping TPM unlock."
    elif ! grep -q 'sd-encrypt' /etc/mkinitcpio.conf; then
        echo "[!] mkinitcpio hooks lack sd-encrypt, skipping TPM unlock (switch hooks manually first)."
    elif [[ $(systemd-analyze has-tpm2 2>/dev/null | head -1) != yes ]]; then
        echo "[!] No TPM2 found, skipping TPM unlock."
    elif sudo systemd-cryptenroll "$dev" 2>/dev/null | grep -qw tpm2; then
        echo "[i] TPM already enrolled for $dev, leaving it alone."
    else
        echo "[i] Enrolling TPM for $dev (asks your LUKS passphrase). Toggling Secure Boot later breaks auto-unlock until re-enrolled; passphrase still works."
        if sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 "$dev"; then
            if have limine-mkinitcpio; then sudo limine-mkinitcpio
            else sudo mkinitcpio -P; fi
        else
            echo "[!] TPM enrollment failed, passphrase unlock unchanged."
        fi
    fi

    # Desktop autologin, first boot only (Relogin=false).
    dm=$(systemctl show display-manager -p Id --value 2>/dev/null)
    session=""
    for s in /usr/share/wayland-sessions/plasma.desktop \
             /usr/share/wayland-sessions/*.desktop \
             /usr/share/xsessions/*.desktop; do
        [[ -f $s ]] && { session=$(basename "$s" .desktop); break; }
    done
    case $dm in
        plasmalogin.service) conf=/etc/plasmalogin.conf ;;
        sddm.service) sudo mkdir -p /etc/sddm.conf.d; conf=/etc/sddm.conf.d/autologin.conf ;;
        *) conf="" ;;
    esac
    if [[ -n $conf && -n $session ]]; then
        ini_set "$conf" Autologin User "$USER" \
            && ini_set "$conf" Autologin Session "$session" \
            && ini_set "$conf" Autologin Relogin false \
            && echo "[i] Autologin set for $USER ($session) in $conf. Lock manually with Meta+L."
    else
        echo "[!] Unsupported display manager (${dm:-none}) or no session found, skipping autologin."
    fi

    echo "[i] BIOS (manual, cannot script): enable 'Power on AC attach' / 'Restore on AC Power Loss' so the box restarts itself after an outage."
fi

echo -e "\n[!] Next: UNOFFICIAL AUR packages (MEGAsync, Eddie, AppImageLauncher). Read each PKGBUILD before approving."
if confirm "continue to the AUR section"; then
    if confirm "install MEGAsync (AUR)"; then aur megasync-bin || true; fi
    if confirm "install Eddie (AUR)"; then aur eddie-ui || true; fi
    if confirm "install AppImageLauncher (AUR)"; then aur appimagelauncher || true; fi
fi

if confirm "install Canon imageCLASS MF3010 printer driver (CUPS + AUR)"; then
    pac cups
    sudo systemctl enable --now cups
    if aur cnrdrvcups-lb-bin; then
        sudo systemctl restart cups
        echo "[i] Plug in the printer, then add it in System Settings > Printers and pick the Canon MF3010 driver."
    fi
fi

if confirm "remove orphaned packages and clean the package cache"; then
    o=$(pacman -Qdtq 2>/dev/null || true)
    if [[ -n $o ]]; then
        echo "[i] Orphans to remove:"; echo "$o"
        # shellcheck disable=SC2086 # intentional word splitting, one pkg per line
        sudo pacman -Rns --noconfirm $o || echo "[!] Orphan removal failed, nothing else affected."
    else
        echo "[i] No orphaned packages."
    fi
    have paccache && sudo paccache -rk2
fi

if confirm "autostart Steam, Discord and MEGAsync on login (if installed)"; then
    mkdir -p ~/.config/autostart
    for a in steam discord megasync; do
        # -n: never overwrite an autostart entry you may have edited
        [[ -f /usr/share/applications/$a.desktop ]] && cp -n /usr/share/applications/$a.desktop ~/.config/autostart/
    done
fi

d=$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: \([0-9.]*\).*/\1/p' | head -1)
t=$(PATH=$PATH:/opt/cuda/bin nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9.]*\).*/\1/p' | tail -1)
n=$(ldconfig -p 2>/dev/null | grep -m1 libnvrtc.so | sed 's/.*libnvrtc.so.\([0-9.]*\).*/\1/')
echo "[i] CUDA driver: ${d:-n/a} | toolkit: ${t:-n/a} | NVRTC: ${n:-n/a}"
if [[ -n $d && -n $t ]] && (( ${t%%.*} < ${d%%.*} )); then
    echo "[!] Possible CUDA mismatch. Check: pacman -Qi cuda; sudo pacman -S cuda"
fi

echo "[i] Firefox: add uBlock Origin and review Settings > Privacy & Security. Move the panel: right-click it > Enter Edit Mode."
echo "[✔] Setup complete. Reboot for all changes to take effect."
