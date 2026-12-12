#!/usr/bin/env bash
# =============================================================================
# CHEZOK UNIVERSAL CACHYOS / NIRI REPLICATOR INSTALLER
# Version: 4.0  |  Architecture: Dynamic Hardware Probe + Clean Niri Desktop
#
# Modes:
#   bash install-arch.sh              # Phase 1 + 2 (from Arch/CachyOS Live ISO)
#   AUTORUN=1 TARGET_DISK=/dev/nvme0n1 bash install-arch.sh
#   bash install-arch.sh --chroot     # Internal Phase 2 inside /mnt
#   bash install-arch.sh --apply-dotfiles  # Re-probe & re-deploy configs on live system
#   bash install-arch.sh --github     # Sync live system back to ~/dotfiles
# =============================================================================

set -Eeuo pipefail
ORIG_ARGS=("$@")

# ────────────────────────────── TERMINAL UI & LOGGING ─────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

INSTALL_LOG="${INSTALL_LOG:-/tmp/chezok-install.log}"
if [[ -z "${REPORT_HOST:-}" ]]; then
    if [[ "$EUID" -eq 0 ]]; then
        REPORT_HOST="/root/chezok-install-report.txt"
    else
        REPORT_HOST="${HOME}/chezok-install-report.txt"
    fi
fi
CURRENT_PHASE="INIT"
CURRENT_STEP="Инициализация скрипта"
ERR_REPORT_WRITTEN=0

declare -a INSTALL_WARNINGS=()

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()      { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; INSTALL_WARNINGS+=("$*"); }
header()  { echo -e "\n${BOLD}${CYAN}════════════════════════════════════════════════════════════${NC}"; echo -e "${BOLD}${CYAN}  $*${NC}"; echo -e "${BOLD}${CYAN}════════════════════════════════════════════════════════════${NC}\n"; }
set_step() { CURRENT_STEP="$1"; info "▶ Шаг: $CURRENT_STEP"; }

die_with_msg() {
    local msg="$1"
    echo -e "${RED}[ERROR]${NC} $msg" >&2
    false
}

setup_console_cyrillic() {
    if [[ "${TERM:-}" == "linux" ]] && command -v setfont >/dev/null 2>&1; then
        setfont cyr-sun16 2>/dev/null || setfont latarcyrheb-sun16 2>/dev/null || true
    fi
}

self_update_from_github() {
    [[ "${NO_SELF_UPDATE:-0}" == "1" || "${_CHEZOK_SELF_UPDATED:-0}" == "1" ]] && return 0
    command -v curl >/dev/null 2>&1 || return 0

    local tmp_script="/tmp/install-arch-github.sh"
    if curl -fsSL --max-time 10 "$DOTFILES_RAW_URL" -o "$tmp_script" 2>/dev/null && [[ -s "$tmp_script" ]]; then
        if bash -n "$tmp_script" 2>/dev/null && ! cmp -s "$SCRIPT_SELF" "$tmp_script"; then
            chmod +x "$tmp_script"
            export _CHEZOK_SELF_UPDATED=1
            info "Найдена свежая версия установщика на GitHub — перезапускаюсь..."
            exec bash "$tmp_script" "${ORIG_ARGS[@]}"
        fi
    fi
    rm -f "$tmp_script" 2>/dev/null || true
}

enable_logging() {
    if [[ "${_CHEZOK_LOG_INIT:-0}" != "1" ]]; then
        if [[ "${_CHEZOK_PTY_PHASE:-}" == "${CURRENT_PHASE}" ]]; then
            export _CHEZOK_LOG_INIT=1
            return 0
        fi
        if [[ -t 0 && -t 1 ]] && command -v script >/dev/null 2>&1; then
            export _CHEZOK_PTY_PHASE="${CURRENT_PHASE}"
            touch "$INSTALL_LOG"
            local cmd_q
            printf -v cmd_q '%q ' bash "$SCRIPT_SELF" "${ORIG_ARGS[@]}"
            exec script -q -a -e -f -c "$cmd_q" "$INSTALL_LOG"
        fi
        export _CHEZOK_LOG_INIT=1
        touch "$INSTALL_LOG"
        exec > >(tee -a "$INSTALL_LOG") 2>&1
    fi
}

diagnose_failure() {
    local log_tail="$1"
    local cmd="$2"
    if grep -qiE "Could not resolve host|Temporary failure in name resolution|Failed to connect|Network is unreachable|Connection timed out" <<< "$log_tail"; then
        echo "Сетевая ошибка или сломанный DNS (проверь Wi-Fi/кабель, прокси или /etc/resolv.conf)."
    elif grep -qiE "404 Not Found|The requested URL returned error: 404" <<< "$log_tail"; then
        echo "Зеркало вернуло 404 — файл/пакет на сервере обновился или недоступен ($cmd)."
    elif grep -qiE "target not found" <<< "$log_tail"; then
        echo "Пакет не найден в подключённых репозиториях pacman (проверь подключение [cachyos] или имя пакета)."
    elif grep -qiE "unable to lock database" <<< "$log_tail"; then
        echo "База pacman заблокирована (/var/lib/pacman/db.lck)."
    elif grep -qiE "marginal trust|invalid or corrupted package|PGP|signature from .* is unknown" <<< "$log_tail"; then
        echo "Ошибка ключей PGP pacman-key (keyring не синхронизирован)."
    elif grep -qiE "No space left on device" <<< "$log_tail"; then
        echo "Закончилось место на разделе диска или в RAM-диске /tmp."
    elif grep -qiE "grub-install|EFI variables|cannot find EFI|will not proceed with blocklists" <<< "$log_tail"; then
        echo "Ошибка установки загрузчика GRUB (проверь UEFI vs Legacy BIOS разметку и свободное место)."
    elif grep -qiE "makepkg|yay|Running makepkg as root" <<< "$log_tail"; then
        echo "Ошибка сборки AUR-пакета через yay/makepkg (сеть, зависимости или права sudo)."
    elif grep -qiE "mkinitcpio" <<< "$log_tail"; then
        echo "Ошибка генерации initramfs (mkinitcpio)."
    elif grep -qiE "Device or resource busy" <<< "$log_tail"; then
        echo "Диск занят смонтированным разделом или swap."
    else
        echo "Сбой на команде: $cmd (смотри хвост лога ниже)."
    fi
}

on_installer_error() {
    local rc="$1"
    local lineno="$2"
    local cmd="$3"
    [[ "$ERR_REPORT_WRITTEN" -eq 1 ]] && exit "$rc"
    ERR_REPORT_WRITTEN=1
    set +e

    local tail_log=""
    [[ -f "$INSTALL_LOG" ]] && tail_log="$(tail -n 45 "$INSTALL_LOG" 2>/dev/null || true)"
    local hint
    hint="$(diagnose_failure "$tail_log" "$cmd")"

    local hw_cpu hw_ram hw_boot hw_vga hw_drm hw_disks hw_dns
    hw_cpu="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | xargs || uname -m)"
    hw_ram="$(awk '/MemTotal/ {printf "%.0f MB", $2/1024}' /proc/meminfo 2>/dev/null || echo '?')"
    hw_boot="$([[ -d /sys/firmware/efi ]] && echo 'UEFI' || echo 'Legacy BIOS')"
    hw_vga="$(lspci -nn 2>/dev/null | grep -iE 'VGA|3D|Display' | tr '\n' ';' || echo 'unknown')"
    hw_drm="$(for d in /sys/class/drm/card*-*; do [[ -f "$d/status" ]] && printf '%s=%s(%s) ' "$(basename "$d")" "$(cat "$d/status" 2>/dev/null)" "$(head -n1 "$d/modes" 2>/dev/null)"; done)"
    hw_disks="$(lsblk -dn -o NAME,SIZE,TYPE 2>/dev/null | tr '\n' ';' || echo 'unknown')"
    hw_dns="$(grep -v '^#' /etc/resolv.conf 2>/dev/null | tr '\n' ';' || echo 'empty')"

    local report_text
    report_text=$(cat <<REPORT_EOF
================================================================================
              КРИТИЧЕСКАЯ ОШИБКА УСТАНОВКИ ARCH / CACHYOS (CHEZOK)
================================================================================
Фаза      : ${CURRENT_PHASE}
Шаг       : ${CURRENT_STEP}
Файл      : ${BASH_SOURCE[0]:-$0} (строка ${lineno})
Код выхода: ${rc}
Команда   : ${cmd}
Диагноз   : ${hint}

Полный лог сохранён в: ${INSTALL_LOG}
Отчёт для нейросети    : ${REPORT_HOST}

---------------- СКОПИРУЙ И ОТПРАВЬ В DEEPSEEK / НЕЙРОСЕТЬ --------------------
Привет, упал скрипт установки моей Arch/CachyOS + Niri системы. Помоги исправить:

Phase: ${CURRENT_PHASE}
Step: ${CURRENT_STEP}
Line: ${lineno} | Exit code: ${rc}
Failed command: ${cmd}
Auto-diagnosis: ${hint}

Hardware:
- CPU: ${hw_cpu} | AVX2: ${HW_HAS_AVX2:-?} | v3: ${HW_HAS_V3:-?} | RAM: ${hw_ram}
- Boot: ${hw_boot}
- GPU (lspci): ${hw_vga} | Detected stack: ${HW_GPU_STACK:-not_probed}
- DRM outputs: ${hw_drm:-none}
- Disks: ${hw_disks}
- DNS (/etc/resolv.conf): ${hw_dns}

Last 45 log lines:
${tail_log}
-------------------------------- КОНЕЦ ОТЧЁТА ---------------------------------
REPORT_EOF
)

    printf '%s\n' "$report_text" > "$REPORT_HOST" 2>/dev/null || true
    if [[ -d /mnt/var/log ]]; then
        printf '%s\n' "$report_text" > /mnt/var/log/chezok-install-report.txt 2>/dev/null || true
        cp "$INSTALL_LOG" /mnt/var/log/chezok-install.log 2>/dev/null || true
    fi
    printf '\n%b%s%b\n' "$RED" "$report_text" "$NC" >&2
    exit "$rc"
}

trap 'on_installer_error $? $LINENO "$BASH_COMMAND"' ERR

# ────────────────────────────── КОНФИГ ПО УМОЛЧАНИЮ ───────────────────────────
DOTFILES_REPO="${DOTFILES_REPO:-https://github.com/CHEZ0K/dotfiles.git}"
DOTFILES_RAW_URL="${DOTFILES_RAW_URL:-https://raw.githubusercontent.com/CHEZ0K/dotfiles/main/install-arch.sh}"
SCRIPT_SELF="$(realpath "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_SELF")" && pwd)"

USERNAME="${USERNAME:-chezok}"
HOSTNAME="${HOSTNAME:-chezok}"
TIMEZONE="${TIMEZONE:-Europe/Moscow}"
LOCALE_LANG="${LOCALE_LANG:-en_US.UTF-8}"
LOCALE_RU="${LOCALE_RU:-ru_RU.UTF-8}"
KEYMAP="${KEYMAP:-us}"

GRUB_THEME_MODE="${GRUB_THEME_MODE:-auto}"      # auto | asuka | text
ENABLE_AUTOLOGIN="${ENABLE_AUTOLOGIN:-1}"
ENABLE_CIRCLE_SEARCH="${ENABLE_CIRCLE_SEARCH:-1}"
ENABLE_ZAPRET="${ENABLE_ZAPRET:-1}"
INSTALL_EXTRAS="${INSTALL_EXTRAS:-1}"

# ────────────────────────────── ЖЕЛЕЗО И ВОЗМОЖНОСТИ ──────────────────────────
probe_hardware() {
    set_step "Определение процессора, памяти, прошивки, GPU и мониторов"

    # 1. CPU & Microcode
    if grep -qi "GenuineIntel" /proc/cpuinfo 2>/dev/null; then
        HW_CPU_VENDOR="intel"
        HW_UCODE_PKG="intel-ucode"
    elif grep -qi "AuthenticAMD" /proc/cpuinfo 2>/dev/null; then
        HW_CPU_VENDOR="amd"
        HW_UCODE_PKG="amd-ucode"
    else
        HW_CPU_VENDOR="other"
        HW_UCODE_PKG=""
    fi

    HW_CPU_CORES="$(nproc 2>/dev/null || echo 2)"
    HW_RAM_MB="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 4096)"

    if grep -qiw "avx2" /proc/cpuinfo 2>/dev/null; then
        HW_HAS_AVX2=1
    else
        HW_HAS_AVX2=0
    fi

    if [[ "$HW_HAS_AVX2" -eq 1 ]] && /lib/ld-linux-x86-64.so.2 --help 2>/dev/null | grep -q "x86-64-v3 (supported"; then
        HW_HAS_V3=1
    else
        HW_HAS_V3=0
    fi

    # 2. Boot mode
    if [[ -d /sys/firmware/efi ]]; then
        HW_BOOT_MODE="uefi"
    else
        HW_BOOT_MODE="bios"
    fi

    # 3. GPU & Virtualization (strict PCI vendor IDs — zero substring false positives!)
    HW_GPU_LINES="$(lspci -nn 2>/dev/null | grep -iE 'VGA|3D|Display' || true)"
    local is_vm=0 is_intel=0 is_amd=0 is_nvidia=0 is_legacy_intel=0 is_legacy_nvidia=0

    if systemd-detect-virt --vm -q 2>/dev/null || grep -qiE '\[(1234|1af4|80ee|15ad|1414|1b36):' <<< "$HW_GPU_LINES"; then
        is_vm=1
    fi
    grep -qE '\[8086:' <<< "$HW_GPU_LINES" && is_intel=1 || true
    grep -qE '\[1002:' <<< "$HW_GPU_LINES" && is_amd=1 || true
    grep -qE '\[10de:' <<< "$HW_GPU_LINES" && is_nvidia=1 || true

    if [[ "$is_intel" -eq 1 ]]; then
        if grep -qiE '2nd Gen|3rd Gen|4th Gen|Sandy Bridge|Ivy Bridge|Haswell|Broadwell|Bay Trail|Braswell|Cherryview|HD Graphics (2000|2500|3000|4000|4400|4600|5000|5300|5500)|GMA|Pentium.*20|Celeron.*10|Atom' <<< "$HW_GPU_LINES" || [[ "$HW_HAS_AVX2" -eq 0 ]]; then
            is_legacy_intel=1
        fi
    fi

    if [[ "$is_nvidia" -eq 1 ]]; then
        if grep -qiE 'GeForce (GT|GTX|GTS|G)? ?[1-9][0-9]{2}\b|GTX 10|MX[0-9]|Quadro [KMP]|NVS|Tesla|Fermi|Kepler|Maxwell|Pascal' <<< "$HW_GPU_LINES" || [[ "$HW_HAS_AVX2" -eq 0 ]]; then
            is_legacy_nvidia=1
        fi
    fi

    if [[ "$is_vm" -eq 1 ]]; then
        HW_GPU_STACK="vm"
        HW_SUPPORTS_BLUR=0
        HW_SUPPORTS_VAAPI=0
        HW_SUPPORTS_VRR=0
        HW_SUPPORTS_WESTON=0
    elif [[ "$is_amd" -eq 1 && "$is_nvidia" -eq 0 ]]; then
        HW_GPU_STACK="amd"
        HW_SUPPORTS_BLUR=1
        HW_SUPPORTS_VAAPI=1
        HW_SUPPORTS_VRR=1
        HW_SUPPORTS_WESTON=1
    elif [[ "$is_intel" -eq 1 && "$is_nvidia" -eq 1 ]]; then
        if [[ "$is_legacy_nvidia" -eq 1 || "$is_legacy_intel" -eq 1 ]]; then
            HW_GPU_STACK="hybrid_intel_nvidia_legacy"
            HW_SUPPORTS_BLUR=1
            HW_SUPPORTS_VAAPI=1
            HW_SUPPORTS_VRR=0
            HW_SUPPORTS_WESTON=0
        else
            HW_GPU_STACK="hybrid_intel_nvidia_open"
            HW_SUPPORTS_BLUR=1
            HW_SUPPORTS_VAAPI=1
            HW_SUPPORTS_VRR=1
            HW_SUPPORTS_WESTON=0
        fi
    elif [[ "$is_nvidia" -eq 1 ]]; then
        if [[ "$is_legacy_nvidia" -eq 1 ]]; then
            HW_GPU_STACK="nvidia_legacy"
            HW_SUPPORTS_BLUR=0
            HW_SUPPORTS_VAAPI=0
            HW_SUPPORTS_VRR=0
            HW_SUPPORTS_WESTON=0
        else
            HW_GPU_STACK="nvidia_open"
            HW_SUPPORTS_BLUR=1
            HW_SUPPORTS_VAAPI=1
            HW_SUPPORTS_VRR=1
            HW_SUPPORTS_WESTON=0
        fi
    elif [[ "$is_intel" -eq 1 ]]; then
        if [[ "$is_legacy_intel" -eq 1 ]]; then
            HW_GPU_STACK="intel_legacy"
            HW_SUPPORTS_BLUR=1
            HW_SUPPORTS_VAAPI=1
            HW_SUPPORTS_VRR=0
            HW_SUPPORTS_WESTON=1
        else
            HW_GPU_STACK="intel_modern"
            HW_SUPPORTS_BLUR=1
            HW_SUPPORTS_VAAPI=1
            HW_SUPPORTS_VRR=1
            HW_SUPPORTS_WESTON=1
        fi
    else
        HW_GPU_STACK="generic"
        HW_SUPPORTS_BLUR=0
        HW_SUPPORTS_VAAPI=0
        HW_SUPPORTS_VRR=0
        HW_SUPPORTS_WESTON=0
    fi

    # 4. Peripherals (Bluetooth, Battery, Whisper capability)
    HW_HAS_BT=0
    if compgen -G "/sys/class/bluetooth/*" >/dev/null 2>&1 || lsusb 2>/dev/null | grep -qi "bluetooth"; then
        HW_HAS_BT=1
    fi

    HW_HAS_BATTERY=0
    if compgen -G "/sys/class/power_supply/BAT*" >/dev/null 2>&1; then
        HW_HAS_BATTERY=1
    fi

    HW_SUPPORTS_WHISPER=0
    if [[ "$HW_HAS_AVX2" -eq 1 && "$HW_RAM_MB" -ge 3000 ]]; then
        HW_SUPPORTS_WHISPER=1
    fi

    # 5. Connected Display Geometry & Optimal HiDPI Scale
    HW_DISPLAY_CONN="eDP-1"
    HW_PHYS_RES=""
    HW_PHYS_W=1920
    HW_PHYS_H=1080
    HW_IS_INTERNAL=1

    local fallback_conn="" fallback_res=""
    for d in /sys/class/drm/card*-*; do
        [[ -f "$d/status" ]] || continue
        local st conn first_mode
        st="$(tr -d '[:space:]' < "$d/status" 2>/dev/null || true)"
        [[ "$st" == "connected" ]] || continue
        conn="$(basename "$d" | sed -E 's/^card[0-9]+-//')"
        first_mode="$(head -n 1 "$d/modes" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "$conn" =~ ^(eDP|LVDS|DSI) ]]; then
            HW_DISPLAY_CONN="$conn"
            HW_PHYS_RES="$first_mode"
            HW_IS_INTERNAL=1
            break
        elif [[ -z "$fallback_conn" ]]; then
            fallback_conn="$conn"
            fallback_res="$first_mode"
        fi
    done

    if [[ -z "$HW_PHYS_RES" && -n "$fallback_conn" ]]; then
        HW_DISPLAY_CONN="$fallback_conn"
        HW_PHYS_RES="$fallback_res"
        if [[ "$HW_DISPLAY_CONN" =~ ^(eDP|LVDS|DSI) ]]; then
            HW_IS_INTERNAL=1
        else
            HW_IS_INTERNAL=0
        fi
    fi

    if [[ "$HW_PHYS_RES" =~ ^([0-9]+)x([0-9]+) ]]; then
        HW_PHYS_W="${BASH_REMATCH[1]}"
        HW_PHYS_H="${BASH_REMATCH[2]}"
    else
        HW_PHYS_RES="1920x1080"
        HW_PHYS_W=1920
        HW_PHYS_H=1080
    fi

    if [[ "$HW_IS_INTERNAL" -eq 1 ]]; then
        if (( HW_PHYS_W >= 2560 )); then
            HW_SCALE="1.75"
        elif (( HW_PHYS_W >= 1920 )); then
            HW_SCALE="1.5"
        else
            HW_SCALE="1.0"
        fi
    else
        if (( HW_PHYS_W >= 3840 )); then
            HW_SCALE="2.0"
        elif (( HW_PHYS_W >= 2560 )); then
            HW_SCALE="1.25"
        else
            HW_SCALE="1.0"
        fi
    fi

    read -r HW_LOG_W HW_LOG_H <<< "$(python3 -c "print(int(round(${HW_PHYS_W}/${HW_SCALE})), int(round(${HW_PHYS_H}/${HW_SCALE})))" 2>/dev/null || echo "${HW_PHYS_W} ${HW_PHYS_H}")"

    export HW_CPU_VENDOR HW_UCODE_PKG HW_CPU_CORES HW_RAM_MB HW_HAS_AVX2 HW_HAS_V3 \
           HW_BOOT_MODE HW_GPU_STACK HW_GPU_LINES HW_SUPPORTS_BLUR HW_SUPPORTS_VAAPI \
           HW_SUPPORTS_VRR HW_SUPPORTS_WESTON HW_SUPPORTS_WHISPER HW_HAS_BT HW_HAS_BATTERY \
           HW_DISPLAY_CONN HW_PHYS_RES HW_PHYS_W HW_PHYS_H HW_IS_INTERNAL HW_SCALE HW_LOG_W HW_LOG_H

    ok "Профиль железа: CPU=${HW_CPU_VENDOR} (cores=${HW_CPU_CORES}, RAM=${HW_RAM_MB}MB, AVX2=${HW_HAS_AVX2}, v3=${HW_HAS_V3})"
    ok "GPU=${HW_GPU_STACK} | Boot=${HW_BOOT_MODE} | BT=${HW_HAS_BT} | Display=${HW_DISPLAY_CONN} (${HW_PHYS_RES} @ scale ${HW_SCALE} -> ${HW_LOG_W}x${HW_LOG_H})"
    ok "Возможности: blur=${HW_SUPPORTS_BLUR}, vaapi=${HW_SUPPORTS_VAAPI}, vrr=${HW_SUPPORTS_VRR}, weston=${HW_SUPPORTS_WESTON}, whisper=${HW_SUPPORTS_WHISPER}"
}

save_hw_profile() {
    cat > /etc/chezok-hw-profile.env <<EOF
HW_CPU_VENDOR='${HW_CPU_VENDOR}'
HW_UCODE_PKG='${HW_UCODE_PKG}'
HW_CPU_CORES='${HW_CPU_CORES}'
HW_RAM_MB='${HW_RAM_MB}'
HW_HAS_AVX2='${HW_HAS_AVX2}'
HW_HAS_V3='${HW_HAS_V3}'
HW_BOOT_MODE='${HW_BOOT_MODE}'
HW_GPU_STACK='${HW_GPU_STACK}'
HW_SUPPORTS_BLUR='${HW_SUPPORTS_BLUR}'
HW_SUPPORTS_VAAPI='${HW_SUPPORTS_VAAPI}'
HW_SUPPORTS_VRR='${HW_SUPPORTS_VRR}'
HW_SUPPORTS_WESTON='${HW_SUPPORTS_WESTON}'
HW_SUPPORTS_WHISPER='${HW_SUPPORTS_WHISPER}'
HW_HAS_BT='${HW_HAS_BT}'
HW_HAS_BATTERY='${HW_HAS_BATTERY}'
HW_DISPLAY_CONN='${HW_DISPLAY_CONN}'
HW_PHYS_RES='${HW_PHYS_RES}'
HW_PHYS_W='${HW_PHYS_W}'
HW_PHYS_H='${HW_PHYS_H}'
HW_SCALE='${HW_SCALE}'
HW_LOG_W='${HW_LOG_W}'
HW_LOG_H='${HW_LOG_H}'
EOF
}

# ────────────────────────────── ВСПОМОГАТЕЛЬНЫЕ ───────────────────────────────
ensure_resolv_conf() {
    mkdir -p /etc/tmpfiles.d
    ln -sf /dev/null /etc/tmpfiles.d/systemd-resolve.conf 2>/dev/null || true
    if [[ ! -s /etc/resolv.conf ]] || [[ -L /etc/resolv.conf ]] || ! grep -q "nameserver" /etc/resolv.conf 2>/dev/null; then
        rm -f /etc/resolv.conf
        cat > /etc/resolv.conf <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 10.0.2.3
EOF
        chmod 644 /etc/resolv.conf
    fi
}

configure_pacman_conf() {
    local conf="${1:-/etc/pacman.conf}"
    sed -i 's/^#Color/Color/' "$conf"
    sed -i 's/^#VerbosePkgLists/VerbosePkgLists/' "$conf"
    sed -i -E 's/^#?ParallelDownloads\s*=.*/ParallelDownloads = 20/' "$conf"
    grep -q "^ParallelDownloads" "$conf" || sed -i '/^Color/a ParallelDownloads = 20' "$conf"
    # Оставляем таймауты pacman включёнными, чтобы зависшие зеркала сбрасывались автоматически
    sed -i 's/^DisableDownloadTimeout/#DisableDownloadTimeout/' "$conf"
    grep -q "ILoveCandy" "$conf" || sed -i '/^Color/a ILoveCandy' "$conf"
    grep -q "VerbosePkgLists" "$conf" || sed -i '/^Color/a VerbosePkgLists' "$conf"
    sed -i '/^#\[multilib\]/{N;s/#\[multilib\]\n#Include/\[multilib\]\nInclude/}' "$conf"
    if ! grep -q '^\[multilib\]' "$conf"; then
        printf '\n[multilib]\nInclude = /etc/pacman.d/mirrorlist\n' >> "$conf"
    fi
}

configure_makepkg_timeouts() {
    local mconf="${1:-/etc/makepkg.conf}"
    [[ -f "$mconf" ]] || return 0
    python3 - "$mconf" <<'PYEOF'
import re, sys
from pathlib import Path

p = Path(sys.argv[1])
txt = p.read_text(encoding="utf-8")
flags = "--connect-timeout 15 --speed-limit 1024 --speed-time 60"
def patch_curl(m):
    line = m.group(0)
    if "--speed-time" in line:
        return line
    return line.replace("/usr/bin/curl ", f"/usr/bin/curl {flags} ", 1)
txt = re.sub(r"'(?:http|https)::/usr/bin/curl [^']*'", patch_curl, txt)
p.write_text(txt, encoding="utf-8")
PYEOF
}

rotate_mirror_and_refresh() {
    local mlist="/etc/pacman.d/mirrorlist"
    if [[ -f "$mlist" ]] && [[ "$(grep -c '^Server =' "$mlist" 2>/dev/null || echo 0)" -gt 1 ]]; then
        local dropped
        dropped="$(grep -m1 '^Server =' "$mlist" | sed 's/^Server = //')"
        sed -i '0,/^Server =/{//d;}' "$mlist" 2>/dev/null || true
        warn "Переключаю зеркало (убрано: ${dropped})"
    fi
    ensure_resolv_conf
    pacman -Syy --noconfirm >/dev/null 2>&1 || true
}

part_path() {
    local disk="$1"
    local num="$2"
    if [[ "$disk" =~ [0-9]$ ]]; then
        echo "${disk}p${num}"
    else
        echo "${disk}${num}"
    fi
}

ask_yes_no() {
    local prompt="$1"
    local default="$2" # 1 or 0
    local hint="Y/n"
    [[ "$default" -eq 0 ]] && hint="y/N"
    local ans
    read -rp "$(echo -e "${YELLOW}${prompt} [${hint}]: ${NC}")" ans
    ans="${ans,,}"
    if [[ -z "$ans" ]]; then
        echo "$default"
    elif [[ "$ans" == "y" || "$ans" == "yes" || "$ans" == "д" || "$ans" == "да" ]]; then
        echo "1"
    else
        echo "0"
    fi
}

# ────────────────────────────── ФАЗА 1: LIVE ISO ──────────────────────────────
phase_install() {
    CURRENT_PHASE="PHASE_1_INSTALL"
    setup_console_cyrillic
    self_update_from_github
    enable_logging
    header "CHEZOK ARCH / CACHYOS REPLICATOR — ФАЗА 1 (LIVE ISO)"

    [[ "$EUID" -eq 0 ]] || die_with_msg "Фаза 1 должна запускаться от root (sudo bash install-arch.sh)."
    [[ -d /run/archiso ]] || warn "Скрипт запущен не из стандартного Arch ISO. Продолжаем аккуратно."

    local host_boot_mode="uefi"
    [[ -d /sys/firmware/efi ]] || host_boot_mode="bios"
    info "Режим загрузки этой машины: ${BOLD}${host_boot_mode^^}${NC}"

    # ─── 1. Опрос всех параметров ОДИН РАЗ в самом начале ───
    set_step "Сбор параметров установки (один раз в начале)"

    echo ""
    info "Доступные физические диски:"
    lsblk -d -o NAME,SIZE,TYPE,TRAN,MODEL | grep -vE "loop|rom|airoot|zram" || lsblk -d -o NAME,SIZE,TYPE,MODEL
    echo ""

    local boot_device=""
    if [[ -d /run/archiso/bootmnt ]]; then
        boot_device="$(findmnt -n -o SOURCE /run/archiso/bootmnt 2>/dev/null | sed -E 's/p?[0-9]+$//;s|/dev/||' || true)"
    fi
    if [[ -n "$boot_device" ]]; then
        warn "Загрузочная флешка: /dev/${boot_device} (скрипт защищает её от случайного выбора!)"
    fi

    local target_disk_input=""
    if [[ "${AUTORUN:-0}" == "1" ]] || [[ -n "${TARGET_DISK:-}" ]]; then
        if [[ -n "${TARGET_DISK:-}" ]]; then
            target_disk_input="${TARGET_DISK}"
        elif [[ -b /dev/vda && "$boot_device" != "vda" ]]; then
            target_disk_input="/dev/vda"
        elif [[ -b /dev/nvme0n1 && "$boot_device" != "nvme0n1" ]]; then
            target_disk_input="/dev/nvme0n1"
        elif [[ -b /dev/sda && "$boot_device" != "sda" ]]; then
            target_disk_input="/dev/sda"
        else
            die_with_msg "AUTORUN=1 включён, но TARGET_DISK не задан или не найден подходящий диск."
        fi
        TARGET_DISK_RAW="${target_disk_input#/dev/}"
    else
        read -rp "$(echo -e "${YELLOW}Введите целевой диск для установки (например nvme0n1 или sda): ${NC}")" TARGET_DISK_RAW
        TARGET_DISK_RAW="${TARGET_DISK_RAW#/dev/}"
    fi

    [[ -n "$TARGET_DISK_RAW" ]] || die_with_msg "Целевой диск не указан."
    if [[ -n "$boot_device" && "$TARGET_DISK_RAW" == "$boot_device" ]]; then
        die_with_msg "Выбран диск флешки Live ISO (/dev/${boot_device})! Выбери внутренний SSD/HDD."
    fi

    TARGET_DISK="/dev/${TARGET_DISK_RAW}"
    [[ -b "$TARGET_DISK" ]] || die_with_msg "Блочное устройство ${TARGET_DISK} не найдено!"

    echo ""
    warn "Диск ${TARGET_DISK} будет ПОЛНОСТЬЮ СТЁРТ!"
    if [[ "$host_boot_mode" == "uefi" ]]; then
        warn "Схема UEFI (GPT): 1) 1G FAT32 (/boot/efi)  2) всё остальное XFS (/)"
    else
        warn "Схема Legacy BIOS (GPT+ef02): 1) 2M bios_grub  2) 1G ext4 (/boot)  3) всё остальное XFS (/)"
    fi
    echo ""

    if [[ "${AUTORUN:-0}" == "1" ]] || [[ "${CONFIRM:-}" == "YES" ]]; then
        CONFIRM="YES"
    else
        read -rp "$(echo -e "${RED}Подтверди полное удаление данных (введи YES): ${NC}")" CONFIRM
    fi
    [[ "${CONFIRM:-}" == "YES" ]] || die_with_msg "Установка отменена пользователем."

    if [[ "${AUTORUN:-0}" == "1" ]]; then
        ROOT_PASS="${ROOT_PASS:-root}"
        USER_PASS="${USER_PASS:-chezok}"
    else
        read -rp "$(echo -e "${YELLOW}Имя пользователя [по умолчанию ${USERNAME}]: ${NC}")" inp_user
        [[ -n "$inp_user" ]] && USERNAME="$inp_user"
        read -rp "$(echo -e "${YELLOW}Hostname ПК [по умолчанию ${HOSTNAME}]: ${NC}")" inp_host
        [[ -n "$inp_host" ]] && HOSTNAME="$inp_host"
        read -rp "$(echo -e "${YELLOW}Часовой пояс [по умолчанию ${TIMEZONE}]: ${NC}")" inp_tz
        [[ -n "$inp_tz" ]] && TIMEZONE="$inp_tz"

        if [[ -z "${ROOT_PASS:-}" ]]; then
            read -rsp "$(echo -e "${YELLOW}Пароль root: ${NC}")" ROOT_PASS; echo
            read -rsp "$(echo -e "${YELLOW}Повтори пароль root: ${NC}")" ROOT_PASS2; echo
            [[ "$ROOT_PASS" == "$ROOT_PASS2" && -n "$ROOT_PASS" ]] || die_with_msg "Пароли root не совпадают или пусты!"
        fi
        if [[ -z "${USER_PASS:-}" ]]; then
            read -rsp "$(echo -e "${YELLOW}Пароль пользователя ${USERNAME}: ${NC}")" USER_PASS; echo
            read -rsp "$(echo -e "${YELLOW}Повтори пароль пользователя ${USERNAME}: ${NC}")" USER_PASS2; echo
            [[ "$USER_PASS" == "$USER_PASS2" && -n "$USER_PASS" ]] || die_with_msg "Пароли пользователя не совпадают или пусты!"
        fi

        echo ""
        info "Опции системы (после ответов установка пойдёт полностью сама):"
        local g_ans
        read -rp "$(echo -e "${YELLOW}Тема GRUB Asuka? [A(авто с защитой)/y(всегда)/n(текст), по умолч. A]: ${NC}")" g_ans
        case "${g_ans,,}" in
            y|yes|д|да) GRUB_THEME_MODE="asuka" ;;
            n|no|н|нет) GRUB_THEME_MODE="text" ;;
            *)          GRUB_THEME_MODE="auto" ;;
        esac
        ENABLE_AUTOLOGIN="$(ask_yes_no "Включить автологин в SDDM для ${USERNAME}?" 1)"
        ENABLE_CIRCLE_SEARCH="$(ask_yes_no "Поставить Circle to Search (Google Lens + Shazam + голос)?" 1)"
        ENABLE_ZAPRET="$(ask_yes_no "Поставить и включить zapret (обход DPI)?" 1)"
        INSTALL_EXTRAS="$(ask_yes_no "Поставить Spotify + Spicetify, Steam и LibreOffice?" 1)"
    fi

    echo ""
    ok "Все параметры собраны! Дальше вмешательство не требуется — можно оставить ПК до конца установки."

    # ─── 2. Проверка сети на Live ISO ───
    set_step "Проверка интернета и времени на Live ISO"
    ensure_resolv_conf
    timedatectl set-ntp true 2>/dev/null || true
    if ! curl -fsSI --max-time 8 https://mirror.yandex.ru/archlinux/ >/dev/null 2>&1 &&
       ! curl -fsSI --max-time 8 https://geo.mirror.pkgbuild.com/ >/dev/null 2>&1; then
        die_with_msg "Нет доступа к интернету или зеркалам Arch! Подключи Wi-Fi (iwctl) или сеть перед запуском."
    fi
    ok "Интернет работает."

    # ─── 3. Очистка и разметка диска ───
    set_step "Разметка и форматирование диска ${TARGET_DISK} (${host_boot_mode})"
    umount -R /mnt 2>/dev/null || true
    for part in "${TARGET_DISK}"*; do
        [[ -b "$part" && "$part" != "$TARGET_DISK" ]] || continue
        swapoff "$part" 2>/dev/null || true
        umount -lf "$part" 2>/dev/null || true
    done

    wipefs -af "$TARGET_DISK"
    sgdisk --zap-all "$TARGET_DISK"

    local efi_part="" boot_part="" root_part=""
    if [[ "$host_boot_mode" == "uefi" ]]; then
        sgdisk --new=1:0:+1G --typecode=1:ef00 --change-name=1:"EFI" "$TARGET_DISK"
        sgdisk --new=2:0:0   --typecode=2:8300 --change-name=2:"ROOT" "$TARGET_DISK"
        efi_part="$(part_path "$TARGET_DISK" 1)"
        root_part="$(part_path "$TARGET_DISK" 2)"
    else
        sgdisk --new=1:0:+2M --typecode=1:ef02 --change-name=1:"BIOSBOOT" "$TARGET_DISK"
        sgdisk --new=2:0:+1G --typecode=2:8300 --change-name=2:"BOOT" "$TARGET_DISK"
        sgdisk --new=3:0:0   --typecode=3:8300 --change-name=3:"ROOT" "$TARGET_DISK"
        boot_part="$(part_path "$TARGET_DISK" 2)"
        root_part="$(part_path "$TARGET_DISK" 3)"
    fi

    partprobe "$TARGET_DISK" 2>/dev/null || true
    udevadm settle 2>/dev/null || sleep 2

    modprobe xfs 2>/dev/null || true
    mkfs.xfs -f -L ROOT "$root_part"
    mount -t xfs "$root_part" /mnt

    if [[ "$host_boot_mode" == "uefi" ]]; then
        mkfs.fat -F32 -n EFI "$efi_part"
        mkdir -p /mnt/boot/efi
        mount -t vfat "$efi_part" /mnt/boot/efi
    else
        mkfs.ext4 -F -L BOOT "$boot_part"
        mkdir -p /mnt/boot
        mount -t ext4 "$boot_part" /mnt/boot
    fi
    lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT "$TARGET_DISK"
    ok "Разметка и монтирование завершены."

    # ─── 4. Зеркала и pacstrap ───
    set_step "Настройка зеркал и установка базового Arch (pacstrap)"
    configure_pacman_conf /etc/pacman.conf
    if command -v reflector &>/dev/null; then
        timeout 15 reflector --country Russia,Germany,Finland --sort rate --latest 8 --protocol https --save /etc/pacman.d/mirrorlist || true
    fi
    if [[ ! -s /etc/pacman.d/mirrorlist ]] || ! grep -q "^Server" /etc/pacman.d/mirrorlist; then
        cat > /etc/pacman.d/mirrorlist <<'MIRRORS'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch
Server = https://archlinux.thaller.ws/$repo/os/$arch
MIRRORS
    else
        sed -i '1i Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch\nServer = https://fastly.mirror.pkgbuild.com/$repo/os/$arch' /etc/pacman.d/mirrorlist
    fi

    local ucode_pkg=""
    if grep -qi "GenuineIntel" /proc/cpuinfo 2>/dev/null; then
        ucode_pkg="intel-ucode"
    elif grep -qi "AuthenticAMD" /proc/cpuinfo 2>/dev/null; then
        ucode_pkg="amd-ucode"
    fi

    local pacstrap_ok=0 attempt
    for attempt in 1 2 3; do
        if pacstrap -K /mnt \
            base base-devel mkinitcpio \
            linux-firmware ${ucode_pkg:+"$ucode_pkg"} \
            grub efibootmgr xfsprogs e2fsprogs dosfstools \
            pciutils usbutils networkmanager sudo git curl nano vim python; then
            pacstrap_ok=1
            break
        fi
        warn "Попытка pacstrap $attempt не удалась, меняем зеркало и повторяем через 5 секунд..."
        rotate_mirror_and_refresh
        sleep 5
    done
    [[ "$pacstrap_ok" -eq 1 ]] || die_with_msg "pacstrap не смог установить базовые пакеты."

    set_step "Генерация fstab, DNS и передача контекста в chroot"
    genfstab -U /mnt >> /mnt/etc/fstab

    cp "$SCRIPT_SELF" /mnt/install-arch.sh
    chmod +x /mnt/install-arch.sh

    if [[ "${USE_LOCAL_DOTFILES:-0}" == "1" && -d "${SCRIPT_DIR}/dotfiles" ]]; then
        info "Копирование локального репозитория ${SCRIPT_DIR} в /mnt/dotfiles (USE_LOCAL_DOTFILES=1)..."
        rm -rf /mnt/dotfiles
        mkdir -p /mnt/dotfiles
        cp -a "${SCRIPT_DIR}/." /mnt/dotfiles/
    fi

    if [[ -f /root/.ssh/authorized_keys ]]; then
        mkdir -p /mnt/root/.ssh
        chmod 700 /mnt/root/.ssh
        cp /root/.ssh/authorized_keys /mnt/root/.ssh/authorized_keys
        chmod 600 /mnt/root/.ssh/authorized_keys
    fi

    cat > /mnt/install-vars.env <<EOF
AUTORUN='${AUTORUN:-0}'
ROOT_PASS='${ROOT_PASS}'
USER_PASS='${USER_PASS}'
USERNAME='${USERNAME}'
HOSTNAME='${HOSTNAME}'
TIMEZONE='${TIMEZONE}'
LOCALE_LANG='${LOCALE_LANG}'
LOCALE_RU='${LOCALE_RU}'
KEYMAP='${KEYMAP}'
TARGET_DISK='${TARGET_DISK}'
EFI_PART='${efi_part}'
BOOT_PART='${boot_part}'
ROOT_PART='${root_part}'
DOTFILES_REPO='${DOTFILES_REPO}'
GRUB_THEME_MODE='${GRUB_THEME_MODE}'
ENABLE_AUTOLOGIN='${ENABLE_AUTOLOGIN}'
ENABLE_CIRCLE_SEARCH='${ENABLE_CIRCLE_SEARCH}'
ENABLE_ZAPRET='${ENABLE_ZAPRET}'
INSTALL_EXTRAS='${INSTALL_EXTRAS}'
KEEP_INSTALLER_SUDO='${KEEP_INSTALLER_SUDO:-0}'
EOF
    chmod 600 /mnt/install-vars.env

    rm -f /mnt/etc/resolv.conf
    mkdir -p /mnt/etc/tmpfiles.d /mnt/etc/sudoers.d /mnt/var/log
    ln -sf /dev/null /mnt/etc/tmpfiles.d/systemd-resolve.conf
    cat > /mnt/etc/resolv.conf <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 10.0.2.3
EOF
    chmod 644 /mnt/etc/resolv.conf

    cat > /mnt/etc/sudoers.d/99-installer-nopasswd <<EOF
${USERNAME} ALL=(ALL) NOPASSWD: ALL
nobody ALL=(ALL) NOPASSWD: ALL
EOF
    chmod 0440 /mnt/etc/sudoers.d/99-installer-nopasswd

    set_step "Запуск Фазы 2 внутри arch-chroot"
    arch-chroot /mnt /bin/bash /install-arch.sh --chroot

    mkdir -p /mnt/var/log
    cp "$INSTALL_LOG" /mnt/var/log/chezok-install.log 2>/dev/null || true

    set_step "Финальное размонтирование /mnt"
    umount -R /mnt

    echo ""
    ok "════════════════════════════════════════════════════════════"
    ok " УСТАНОВКА ПОЛНОСТЬЮ ЗАВЕРШЕНА!"
    ok " Лог сохранён внутри системы: /var/log/chezok-install.log"
    ok " Можно перезагружаться: reboot"
    ok "════════════════════════════════════════════════════════════"
}

# ────────────────────────────── CACHYOS РЕПОЗИТОРИИ ───────────────────────────
fetch_latest_pkg_file() {
    local base_url="$1"
    local prefix="$2"
    local html fname
    html="$(curl -fsSL --max-time 15 "$base_url" 2>/dev/null || true)"
    fname="$(grep -oE "${prefix}-[0-9][^\"'<>[:space:]]*\.pkg\.tar\.zst" <<< "$html" | grep -v '\.sig' | sort -V | tail -n 1 || true)"
    [[ -n "$fname" ]] && echo "$fname"
}

setup_cachyos_repos() {
    set_step "Подключение репозиториев CachyOS (динамический поиск актуальных ключей и зеркал)"
    ensure_resolv_conf

    mkdir -p /tmp/cachyos-bootstrap
    local mirrors=("https://mirror.cachyos.org/repo/x86_64/cachyos" "https://mirror.cachy-arch.ru/repo/x86_64/cachyos" "https://mirror.jura12.ru/repo/x86_64/cachyos")
    local chosen_url="" keyring_file="" mirrorlist_file="" v3_file=""

    for murl in "${mirrors[@]}"; do
        keyring_file="$(fetch_latest_pkg_file "${murl}/" "cachyos-keyring")"
        mirrorlist_file="$(fetch_latest_pkg_file "${murl}/" "cachyos-mirrorlist")"
        if [[ -n "$keyring_file" && -n "$mirrorlist_file" ]]; then
            chosen_url="$murl"
            [[ "$HW_HAS_V3" -eq 1 ]] && v3_file="$(fetch_latest_pkg_file "${murl}/" "cachyos-v3-mirrorlist")"
            break
        fi
    done

    [[ -n "$chosen_url" ]] || die_with_msg "Не удалось получить список пакетов cachyos-keyring/mirrorlist ни с одного зеркала CachyOS."

    info "Выбрано зеркало: $chosen_url ($keyring_file, $mirrorlist_file)"
    curl -fsSL "${chosen_url}/${keyring_file}" -o /tmp/cachyos-bootstrap/keyring.pkg.tar.zst
    curl -fsSL "${chosen_url}/${mirrorlist_file}" -o /tmp/cachyos-bootstrap/mirrorlist.pkg.tar.zst

    tar -xf /tmp/cachyos-bootstrap/keyring.pkg.tar.zst -C / usr/share/pacman/keyrings/ 2>/dev/null || true
    pacman-key --init 2>/dev/null || true
    pacman-key --populate archlinux cachyos 2>/dev/null || {
        pacman-key --add /usr/share/pacman/keyrings/cachyos.gpg 2>/dev/null || true
        pacman-key --lsign-key F3B607488DB35A47 2>/dev/null || true
    }

    tar -xf /tmp/cachyos-bootstrap/mirrorlist.pkg.tar.zst -C / etc/pacman.d/ 2>/dev/null || true
    sed -i '1i Server = https://mirror.cachyos.org/repo/$arch/$repo\nServer = https://mirror.cachy-arch.ru/repo/$arch/$repo\nServer = https://mirror.jura12.ru/repo/$arch/$repo' /etc/pacman.d/cachyos-mirrorlist 2>/dev/null || true

    if [[ "$HW_HAS_V3" -eq 1 && -n "$v3_file" ]]; then
        curl -fsSL "${chosen_url}/${v3_file}" -o /tmp/cachyos-bootstrap/v3-mirrorlist.pkg.tar.zst
        tar -xf /tmp/cachyos-bootstrap/v3-mirrorlist.pkg.tar.zst -C / etc/pacman.d/ 2>/dev/null || true
        sed -i '1i Server = https://mirror.cachyos.org/repo/$arch_v3/$repo\nServer = https://mirror.cachy-arch.ru/repo/$arch_v3/$repo' /etc/pacman.d/cachyos-v3-mirrorlist 2>/dev/null || true
    fi

    if ! grep -q "^\[cachyos\]" /etc/pacman.conf; then
        local repo_block="/tmp/cachyos-repos.conf"
        if [[ "$HW_HAS_V3" -eq 1 && -f /etc/pacman.d/cachyos-v3-mirrorlist ]]; then
            cat > "$repo_block" <<'EOF'
[cachyos-v3]
Include = /etc/pacman.d/cachyos-v3-mirrorlist

[cachyos-core-v3]
Include = /etc/pacman.d/cachyos-v3-mirrorlist

[cachyos-extra-v3]
Include = /etc/pacman.d/cachyos-v3-mirrorlist

[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist

EOF
            sed -i 's/^Architecture =.*/Architecture = auto x86_64_v3/' /etc/pacman.conf
        else
            cat > "$repo_block" <<'EOF'
[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist

EOF
        fi

        local first_repo
        first_repo="$(grep -n '^\[' /etc/pacman.conf | grep -v '\[options\]' | head -n 1 | cut -d: -f1)"
        if [[ -n "$first_repo" ]]; then
            head -n "$((first_repo - 1))" /etc/pacman.conf > /tmp/pacman.conf.new
            cat "$repo_block" >> /tmp/pacman.conf.new
            tail -n "+${first_repo}" /etc/pacman.conf >> /tmp/pacman.conf.new
            mv /tmp/pacman.conf.new /etc/pacman.conf
        else
            cat "$repo_block" >> /etc/pacman.conf
        fi
        rm -f "$repo_block"
    fi

    pacman -Sy --noconfirm
    pacman -Ssq | sort -u > /tmp/all_repo_pkgs.txt
    ok "Репозитории CachyOS подключены (ветка: $([[ "$HW_HAS_V3" -eq 1 ]] && echo 'x86-64-v3' || echo 'baseline x86-64'))."
}

# ────────────────────────────── УСТАНОВКА ПАКЕТОВ ─────────────────────────────
install_repo_group() {
    local mode="$1" # required | optional
    shift
    local avail=() missing=()
    for pkg in "$@"; do
        [[ -n "$pkg" ]] || continue
        if grep -qx "$pkg" /tmp/all_repo_pkgs.txt 2>/dev/null; then
            avail+=("$pkg")
        else
            missing+=("$pkg")
        fi
    done

    if [[ "${#missing[@]}" -gt 0 ]]; then
        if [[ "$mode" == "required" ]]; then
            die_with_msg "Обязательные пакеты отсутствуют в репозиториях: ${missing[*]}"
        else
            warn "Опциональные пакеты не найдены в репо (пропущены): ${missing[*]}"
        fi
    fi

    if [[ "${#avail[@]}" -gt 0 ]]; then
        local pkg_ok=0 attempt
        for attempt in 1 2 3; do
            ensure_resolv_conf
            if printf '\n' | pacman -S --noconfirm --needed "${avail[@]}"; then
                pkg_ok=1
                break
            fi
            warn "Сбой установки пакетов (попытка ${attempt}/3), меняем зеркало и обновляем базы..."
            rotate_mirror_and_refresh
            sleep 3
        done
        if [[ "$pkg_ok" -ne 1 ]]; then
            if [[ "$mode" == "required" ]]; then
                die_with_msg "Ошибка установки обязательных пакетов: ${avail[*]}"
            else
                warn "Ошибка установки группы опциональных пакетов: ${avail[*]}"
            fi
        fi
    fi
}

install_gpu_packages() {
    set_step "Установка графического стека под ${HW_GPU_STACK}"
    local gpu_pkgs=(mesa libva vulkan-icd-loader)

    case "$HW_GPU_STACK" in
        amd)
            gpu_pkgs+=(vulkan-radeon xf86-video-amdgpu)
            [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] && gpu_pkgs+=(lib32-vulkan-radeon lib32-mesa)
            ;;
        intel_modern)
            gpu_pkgs+=(vulkan-intel intel-media-driver libva-utils)
            [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] && gpu_pkgs+=(lib32-vulkan-intel lib32-mesa)
            ;;
        intel_legacy)
            gpu_pkgs+=(vulkan-intel libva-intel-driver xf86-video-intel)
            [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] && gpu_pkgs+=(lib32-vulkan-intel lib32-mesa)
            ;;
        nvidia_open)
            if grep -qx "linux-cachyos-bore-nvidia-open" /tmp/all_repo_pkgs.txt; then
                gpu_pkgs+=(linux-cachyos-bore-nvidia-open)
            else
                gpu_pkgs+=(nvidia-open-dkms)
            fi
            gpu_pkgs+=(nvidia-utils libva-nvidia-driver)
            [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] && gpu_pkgs+=(lib32-nvidia-utils lib32-mesa)
            ;;
        hybrid_intel_nvidia_open)
            gpu_pkgs+=(vulkan-intel intel-media-driver nvidia-utils libva-nvidia-driver)
            if grep -qx "linux-cachyos-bore-nvidia-open" /tmp/all_repo_pkgs.txt; then
                gpu_pkgs+=(linux-cachyos-bore-nvidia-open)
            else
                gpu_pkgs+=(nvidia-open-dkms)
            fi
            [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] && gpu_pkgs+=(lib32-vulkan-intel lib32-nvidia-utils lib32-mesa)
            ;;
        nvidia_legacy|hybrid_intel_nvidia_legacy)
            gpu_pkgs+=(vulkan-intel libva-intel-driver)
            [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] && gpu_pkgs+=(lib32-vulkan-intel lib32-mesa)
            ;;
        vm|generic)
            gpu_pkgs+=(vulkan-virtio)
            [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] && gpu_pkgs+=(lib32-mesa)
            ;;
    esac

    install_repo_group optional "${gpu_pkgs[@]}"
    ok "GPU драйверы (${HW_GPU_STACK}) установлены."
}

install_desktop_packages() {
    set_step "Установка чистого стека Niri + мультимедиа + утилит"

    # Критичные пакеты Niri/SDDM/сети/звука/уведомлений
    install_repo_group required \
        niri sddm xwayland-satellite networkmanager openssh \
        pipewire pipewire-pulse wireplumber \
        swaync foot nemo udisks2 udiskie \
        wl-clipboard grim rofi jq python

    # Основной рабочий стек пользователя
    local dm_comp=(xorg-server)
    [[ "$HW_SUPPORTS_WESTON" -eq 1 ]] && dm_comp+=(weston)

    install_repo_group optional \
        "${dm_comp[@]}" \
        bluez bluez-utils power-profiles-daemon pavucontrol \
        xdg-desktop-portal-gtk xdg-desktop-portal-gnome \
        cliphist awww mpvpaper swaybg swayidle wlsunset gammastep slurp \
        ntfs-3g dosfstools exfatprogs 7zip libnotify brightnessctl playerctl \
        imagemagick matugen aria2 unzip \
        fastfetch cava btop htop nvtop cmatrix genact tty-clock mpv ffmpeg \
        pkgconf gcc make nodejs npm lua-luv weston pipewire-jack \
        python-gobject python-cairo python-pillow python-numpy gtk4 gtk4-layer-shell \
        qt6-5compat qt6-multimedia qt6-positioning qt6-sensors qt6-virtualkeyboard qt6-declarative \
        kconfig kcoreaddons kdeclarative kiconthemes kirigami quickshell \
        gnu-free-fonts ttf-jetbrains-mono-nerd ttf-nerd-fonts-symbols-mono \
        noto-fonts noto-fonts-cjk noto-fonts-emoji \
        ayugram-desktop zen-browser-bin

    if [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]]; then
        install_repo_group optional steam libreoffice-fresh libreoffice-fresh-ru
    fi

    ok "Системные и графические пакеты установлены."
}

install_yay_helper() {
    set_step "Установка AUR-помощника yay"
    if command -v yay &>/dev/null; then
        ok "yay уже установлен."
        return 0
    fi
    ensure_resolv_conf
    if ! printf '\n' | pacman -S --noconfirm --needed yay 2>/dev/null; then
        info "Сборка yay из AUR..."
        su - "$USERNAME" -c "
            set -e
            rm -rf /tmp/yay
            git clone --depth=1 https://aur.archlinux.org/yay.git /tmp/yay
            cd /tmp/yay
            makepkg -si --noconfirm
            rm -rf /tmp/yay
        "
    fi
    command -v yay &>/dev/null || die_with_msg "Не удалось установить yay!"
    ok "yay готов."
}

install_aur_pkg() {
    local mode="$1" # required | optional
    shift
    local pkgs=("$@")
    local env_prefix="GIT_HTTP_LOW_SPEED_LIMIT=1024 GIT_HTTP_LOW_SPEED_TIME=60 "
    if [[ "${HW_RAM_MB:-8192}" -lt 6000 ]]; then
        env_prefix+="CARGO_BUILD_JOBS=1 "
    fi
    local cmd="${env_prefix}yay -S --noconfirm --needed --answerclean None --answerdiff None --answeredit None --answerupgrade None"
    local attempt
    for attempt in 1 2 3; do
        ensure_resolv_conf
        if su - "$USERNAME" -c "$cmd ${pkgs[*]}"; then
            return 0
        fi
        warn "Сбой/таймаут AUR (попытка ${attempt}/3) для: ${pkgs[*]} — обновляем зеркала и повторяем..."
        rotate_mirror_and_refresh
        sleep 3
    done
    if [[ "$mode" == "required" ]]; then
        die_with_msg "Не удалось установить обязательные AUR-пакеты: ${pkgs[*]}"
    else
        warn "Пропущены опциональные AUR-пакеты: ${pkgs[*]}"
        return 1
    fi
}

install_aur_stack() {
    set_step "Установка AUR-пакетов (vibepanel, pywal, темы, утилиты)"

    # Vibepanel: сначала быстрый -bin, при неудаче сборка -git
    if ! pacman -Q vibepanel-bin &>/dev/null && ! pacman -Q vibepanel-git &>/dev/null; then
        install_aur_pkg optional vibepanel-bin || install_aur_pkg required vibepanel-git
    fi

    # Zen Browser (если вдруг не нашёлся в CachyOS репо)
    pacman -Q zen-browser-bin &>/dev/null || install_aur_pkg optional zen-browser-bin || true
    # AyuGram (если не нашёлся в CachyOS репо)
    if ! pacman -Q ayugram-desktop &>/dev/null && ! pacman -Q ayugram-desktop-bin &>/dev/null; then
        install_aur_pkg optional ayugram-desktop-bin || true
    fi

    install_aur_pkg optional python-pywal swaylock-plugin sptlrx-bin waylyrics lavat pipes.sh unimatrix-git || true

    if [[ "${ENABLE_CIRCLE_SEARCH:-1}" -eq 1 ]]; then
        pacman -Q google-chrome &>/dev/null || install_aur_pkg optional google-chrome || warn "google-chrome не установлен — окно результатов Circle to Search не сможет открываться через Chrome --app."
    fi

    if [[ "${ENABLE_ZAPRET:-1}" -eq 1 ]]; then
        pacman -Q zapret-git &>/dev/null || pacman -Q zapret &>/dev/null || install_aur_pkg optional zapret-git || warn "zapret-git не установлен."
    fi

    if [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]]; then
        install_aur_pkg optional spicetify-cli || warn "spicetify-cli пропущен."
        install_aur_pkg optional spotify || warn "spotify пропущен."
    fi

    ok "AUR-стек установлен."
}

# ────────────────────────────── ЗАГРУЗЧИК И SDDM ──────────────────────────────
install_grub_and_theme() {
    set_step "Установка GRUB (${HW_BOOT_MODE}) и адаптивной темы Asuka"

    local extra_cmdline=""
    if [[ "$HW_GPU_STACK" == "nvidia_open" || "$HW_GPU_STACK" == "hybrid_intel_nvidia_open" ]]; then
        extra_cmdline=" nvidia-drm.modeset=1"
    fi

    if [[ "$HW_BOOT_MODE" == "uefi" ]]; then
        grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB --recheck --removable
        mkdir -p /boot/efi/EFI/GRUB /boot/efi/EFI/BOOT
        if [[ -f /boot/efi/EFI/BOOT/BOOTX64.EFI && ! -f /boot/efi/EFI/GRUB/grubx64.efi ]]; then
            cp /boot/efi/EFI/BOOT/BOOTX64.EFI /boot/efi/EFI/GRUB/grubx64.efi
        elif [[ -f /boot/efi/EFI/GRUB/grubx64.efi && ! -f /boot/efi/EFI/BOOT/BOOTX64.EFI ]]; then
            cp /boot/efi/EFI/GRUB/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI
        fi
        [[ -f /boot/efi/EFI/BOOT/BOOTX64.EFI ]] || die_with_msg "/boot/efi/EFI/BOOT/BOOTX64.EFI отсутствует после grub-install!"
    else
        grub-install --target=i386-pc --recheck "$TARGET_DISK"
    fi

    # Определяем: включать графическую тему Asuka или безопасный текст
    local use_asuka=0
    local src_theme="${DOTFILES_DIR}/themes/grub/asuka"
    local bios_vendor bios_ver bios_year grub_gfx_ok=1
    bios_vendor=$(cat /sys/class/dmi/id/bios_vendor 2>/dev/null || true)
    bios_ver=$(cat /sys/class/dmi/id/bios_version 2>/dev/null || true)
    bios_year=$(cat /sys/class/dmi/id/bios_date 2>/dev/null | awk -F/ '{print $NF}')
    if [[ "$bios_ver" == 78CN* ]] || { [[ "$bios_vendor" == *"Insyde"* || "$bios_vendor" == *"LENOVO"* ]] && [[ "$bios_year" =~ ^[0-9]{4}$ && "$bios_year" -lt 2015 ]]; }; then
        grub_gfx_ok=0
        warn "Обнаружен старый InsydeH2O UEFI (${bios_ver:-$bios_year}) с известным багом gfxterm — включаю текстовый GRUB."
    fi

    if [[ "$GRUB_THEME_MODE" == "asuka" ]]; then
        [[ -d "$src_theme" ]] && use_asuka=1
    elif [[ "$GRUB_THEME_MODE" == "auto" ]]; then
        if [[ -d "$src_theme" && "$HW_GPU_STACK" != "vm" && "$grub_gfx_ok" -eq 1 ]]; then
            use_asuka=1
        fi
    fi

    if [[ "$use_asuka" -eq 1 ]]; then
        local dst_theme="/boot/grub/themes/asuka"
        mkdir -p "$dst_theme" /boot/grub/fonts
        cp -a "$src_theme"/. "$dst_theme"/
        rm -f "$dst_theme/install-asuka.sh"
        [[ -f "$dst_theme/icons/archlinux.png" && ! -f "$dst_theme/icons/cachyos.png" ]] && cp "$dst_theme/icons/archlinux.png" "$dst_theme/icons/cachyos.png"

        # Динамическое масштабирование Asuka под любое разрешение + PNG24/PNG32 без colormap
        python3 - "$dst_theme" "$HW_PHYS_RES" <<'PY' || true
import os, sys, subprocess

dst = sys.argv[1]
w, h = map(int, sys.argv[2].split("x"))
scale = min(w / 1920.0, h / 1080.0)

has_magick = subprocess.run(["which", "magick"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
logo_w, logo_h = max(200, round(800 * scale)), max(80, round(314 * scale))
info_w, info_h = max(160, round(480 * scale)), max(16, round(42 * scale))
sel_h = max(20, round(36 * scale))

if has_magick:
    bg = os.path.join(dst, "background.png")
    if os.path.exists(bg):
        subprocess.run(["magick", bg, "-resize", f"{w}x{h}^", "-gravity", "center", "-extent", f"{w}x{h}", "-alpha", "off", f"PNG24:{bg}"], check=False)
    for name, tw, th in (("logo.png", logo_w, logo_h), ("info.png", info_w, info_h)):
        p = os.path.join(dst, name)
        if os.path.exists(p):
            subprocess.run(["magick", p, "-resize", f"{tw}x{th}!", f"PNG32:{p}"], check=False)
    for s in ("select_c.png", "select_e.png", "select_w.png"):
        sp = os.path.join(dst, s)
        if os.path.exists(sp):
            subprocess.run(["magick", sp, "-resize", f"x{sel_h}", f"PNG32:{sp}"], check=False)

info_off = max(40, round(80 * scale))
icon_sz = max(16, round(32 * scale))
item_sp = max(4, round(10 * scale))
icon_sp = max(8, round(20 * scale))
font_sz = 20 if h >= 1000 else 14

theme_txt = f"""# GRUB2 gfxmenu Linux theme (dynamic {w}x{h})
title-text: ""
desktop-image: "background.png"
desktop-color: "#1c1f24"
terminal-font: "JetBrains Mono Regular 14"
terminal-left: "0"
terminal-top: "0"
terminal-width: "100%"
terminal-height: "100%"
terminal-border: "0"

+ boot_menu {{
  left = 8%
  top = 30%
  width = 42%
  height = 42%
  item_font = "JetBrains Mono Regular {font_sz}"
  item_color = "#f61000"
  selected_item_color = "#b81004"
  icon_width = {icon_sz}
  icon_height = {icon_sz}
  item_icon_space = {icon_sp}
  item_height = {sel_h}
  item_padding = 4
  item_spacing = {item_sp}
  selected_item_pixmap_style = "select_*.png"
}}

+ image {{
  top = 0%
  left = 25%
  width = {logo_w}
  height = {logo_h}
  file = "logo.png"
}}

+ image {{
  top = 100%-{info_off}
  left = 30%
  width = {info_w}
  height = {info_h}
  file = "info.png"
}}

+ label {{
  top = 82%
  left = 10%
  width = 36%
  align = "center"
  id = "__timeout__"
  text = "Booting in %d seconds"
  color = "#f61000"
  font = "JetBrains Mono Regular 14"
}}
"""
with open(os.path.join(dst, "theme.txt"), "w") as f:
    f.write(theme_txt)
PY

        [[ -f /usr/share/grub/unicode.pf2 ]] && cp /usr/share/grub/unicode.pf2 /boot/grub/fonts/unicode.pf2
        if [[ "$HW_BOOT_MODE" == "uefi" ]]; then
            for esp_fonts in /boot/efi/EFI/BOOT/fonts /boot/efi/EFI/GRUB/fonts /boot/efi/grub/fonts; do
                mkdir -p "$esp_fonts" 2>/dev/null || true
                [[ -f /boot/grub/fonts/unicode.pf2 ]] && cp /boot/grub/fonts/unicode.pf2 "$esp_fonts/unicode.pf2" 2>/dev/null || true
                cp -a "$dst_theme"/*.pf2 "$esp_fonts/" 2>/dev/null || true
            done
        fi

        # Без all_video и без принудительного 1920x1080 на чужом экране
        cat > /etc/default/grub <<EOF
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="CachyOS"
GRUB_CMDLINE_LINUX_DEFAULT="loglevel=3${extra_cmdline}"
GRUB_CMDLINE_LINUX=""
GRUB_PRELOAD_MODULES="part_gpt part_msdos"
GRUB_TIMEOUT_STYLE=menu
GRUB_TERMINAL_OUTPUT=gfxterm
GRUB_GFXMODE="${HW_PHYS_RES}x32,${HW_PHYS_RES},auto"
GRUB_GFXPAYLOAD_LINUX=keep
GRUB_DISABLE_RECOVERY=true
GRUB_DISABLE_OS_PROBER=true
GRUB_FONT="/boot/grub/fonts/unicode.pf2"
GRUB_THEME="${dst_theme}/theme.txt"
EOF
    else
        info "GRUB настроен в безопасном текстовом режиме (fallback без графической темы)."
        cat > /etc/default/grub <<EOF
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="CachyOS"
GRUB_CMDLINE_LINUX_DEFAULT="loglevel=3${extra_cmdline}"
GRUB_CMDLINE_LINUX=""
GRUB_PRELOAD_MODULES="part_gpt part_msdos"
GRUB_TIMEOUT_STYLE=menu
GRUB_TERMINAL_OUTPUT=console
GRUB_DISABLE_RECOVERY=true
GRUB_DISABLE_OS_PROBER=true
EOF
    fi

    # Аварийный пункт меню nomodeset (на случай капризного видео на новом железе)
    local grub_boot_label="ROOT" grub_kprefix="/boot" grub_fs_mod="xfs"
    if [[ "$HW_BOOT_MODE" == "bios" ]]; then
        grub_boot_label="BOOT"
        grub_kprefix=""
        grub_fs_mod="ext2"
    fi
    cat > /etc/grub.d/40_custom <<EOF
#!/bin/sh
exec tail -n +3 \$0
menuentry "CachyOS Niri (Safe Graphics / nomodeset)" --class arch {
    insmod gzio
    insmod part_gpt
    insmod ${grub_fs_mod}
    search --no-floppy --label ${grub_boot_label} --set=root
    linux ${grub_kprefix}/vmlinuz-linux-cachyos-bore root=LABEL=ROOT rw loglevel=3 nomodeset
    initrd ${grub_kprefix}/initramfs-linux-cachyos-bore.img
}
EOF
    chmod +x /etc/grub.d/40_custom

    grub-mkconfig -o /boot/grub/grub.cfg
    [[ -f /boot/grub/grub.cfg ]] || die_with_msg "/boot/grub/grub.cfg не сгенерирован!"
    ok "GRUB настроен (режим темы: $([[ $use_asuka -eq 1 ]] && echo "Asuka ${HW_PHYS_RES}" || echo "safe console"))."
}

configure_sddm() {
    set_step "Настройка SDDM (тема silent + адаптация под GPU)"

    local sddm_src="${DOTFILES_DIR}/themes/sddm/silent"
    local sddm_dst="/usr/share/sddm/themes/silent"
    if [[ -d "$sddm_src" ]]; then
        mkdir -p "$sddm_dst"
        cp -a "$sddm_src"/. "$sddm_dst"/
        chmod -R 755 "$sddm_dst"
        if [[ -d "$sddm_dst/fonts" ]]; then
            mkdir -p /usr/share/fonts/silent-sddm
            cp -a "$sddm_dst/fonts"/. /usr/share/fonts/silent-sddm/ 2>/dev/null || true
            fc-cache -f /usr/share/fonts/silent-sddm 2>/dev/null || true
        fi
        # Адаптируем scale в configs/rei.conf под экран
        if [[ -f "$sddm_dst/configs/rei.conf" ]]; then
            sed -i -E "s/^scale\s*=.*/scale = ${HW_SCALE}/" "$sddm_dst/configs/rei.conf"
        fi
    else
        warn "SDDM тема silent не найдена в репозитории."
    fi

    # Копируем аватарку пользователя в системные пути SDDM (т.к. /home/chezok имеет права 700)
    local face_src="${DOTFILES_DIR}/dotfiles/face/.face.icon"
    [[ -f "/home/${USERNAME}/.face.icon" ]] && face_src="/home/${USERNAME}/.face.icon"
    if [[ -f "$face_src" ]]; then
        mkdir -p /usr/share/sddm/faces
        cp "$face_src" "/usr/share/sddm/faces/${USERNAME}.face.icon"
        chmod 644 "/usr/share/sddm/faces/${USERNAME}.face.icon"
        if [[ -d "$sddm_dst/backgrounds" ]]; then
            cp "$face_src" "$sddm_dst/backgrounds/avatar.png"
            chmod 644 "$sddm_dst/backgrounds/avatar.png"
        fi
    fi

    mkdir -p /var/lib/sddm /etc/sddm.conf.d
    cat > /var/lib/sddm/state.conf <<EOF
[Last]
Session=/usr/share/wayland-sessions/niri.desktop
User=${USERNAME}
EOF
    chmod 644 /var/lib/sddm/state.conf

    local display_srv="x11"
    if [[ "$HW_SUPPORTS_WESTON" -eq 1 ]] && command -v weston &>/dev/null; then
        display_srv="wayland"
    fi

    local greeter_env="QML2_IMPORT_PATH=/usr/share/sddm/themes/silent/components/,QT_IM_MODULE=qtvirtualkeyboard,QT_MEDIA_BACKEND=ffmpeg"
    case "$HW_GPU_STACK" in
        amd) greeter_env+=",LIBVA_DRIVER_NAME=radeonsi" ;;
        intel_modern|hybrid_intel_nvidia_open) greeter_env+=",LIBVA_DRIVER_NAME=iHD" ;;
        intel_legacy|hybrid_intel_nvidia_legacy) greeter_env+=",LIBVA_DRIVER_NAME=i965" ;;
    esac

    cat > /etc/sddm.conf.d/default.conf <<EOF
[Theme]
Current=silent
CursorTheme=Furina

[General]
DisplayServer=${display_srv}
InputMethod=qtvirtualkeyboard
GreeterEnvironment=${greeter_env}

[Wayland]
CompositorCommand=weston --shell=kiosk
SessionDir=/usr/share/wayland-sessions
EOF

    if [[ "${ENABLE_AUTOLOGIN:-1}" -eq 1 ]]; then
        cat >> /etc/sddm.conf.d/default.conf <<EOF

[Autologin]
Session=niri.desktop
User=${USERNAME}
EOF
    fi
    ok "SDDM настроен (DisplayServer=${display_srv}, Autologin=${ENABLE_AUTOLOGIN:-1})."
}

# ────────────────────────── ДЕПЛОЙ И АДАПТАЦИЯ КОНФИГОВ ───────────────────────
adapt_configs_for_hardware() {
    set_step "Динамическая адаптация всех конфигов под ${HW_GPU_STACK}, ${HW_DISPLAY_CONN} (${HW_PHYS_RES}) и ${USERNAME}"

    local thome="/home/${USERNAME}"
    local vibepanel_bin xway_bin
    vibepanel_bin="$(command -v vibepanel 2>/dev/null || echo "${thome}/.local/bin/vibepanel")"
    xway_bin="$(command -v xwayland-satellite 2>/dev/null || echo "/usr/bin/xwayland-satellite")"

    python3 - "$thome" "$USERNAME" "$vibepanel_bin" "$xway_bin" <<'PYEOF'
import os, re, sys, json, subprocess
from pathlib import Path

thome = Path(sys.argv[1])
username = sys.argv[2]
vibepanel_bin = sys.argv[3]
xway_bin = sys.argv[4]

gpu_stack = os.environ["HW_GPU_STACK"]
blur_ok = os.environ["HW_SUPPORTS_BLUR"] == "1"
vaapi_ok = os.environ["HW_SUPPORTS_VAAPI"] == "1"
vrr_ok = os.environ["HW_SUPPORTS_VRR"] == "1"
has_bt = os.environ["HW_HAS_BT"] == "1"
has_bat = os.environ["HW_HAS_BATTERY"] == "1"
conn = os.environ["HW_DISPLAY_CONN"]
phys_res = os.environ["HW_PHYS_RES"]
scale = os.environ["HW_SCALE"]
log_w = int(os.environ["HW_LOG_W"])
log_h = int(os.environ["HW_LOG_H"])

cfg = thome / ".config"

# 1. Replace any residual /home/chezok across text configs/scripts
if str(thome) != "/home/chezok":
    for base in (cfg, thome / ".local/bin", thome / ".local/share/applications"):
        if not base.exists():
            continue
        for p in base.rglob("*"):
            if p.is_file() and p.suffix not in (".png", ".jpg", ".mp4", ".gif", ".otf", ".ttf", ".pf2", ".wav", ".ogg", ".so", ".mo"):
                try:
                    txt = p.read_text(encoding="utf-8")
                except Exception:
                    continue
                if "/home/chezok" in txt:
                    p.write_text(txt.replace("/home/chezok", str(thome)), encoding="utf-8")

# 2. Adapt Niri config.kdl cleanly
niri_conf = cfg / "niri/config.kdl"
if niri_conf.exists():
    txt = niri_conf.read_text(encoding="utf-8")

    # Output block
    vrr_line = "\n    variable-refresh-rate on-demand=true" if vrr_ok else ""
    new_output = f'''output "{conn}" {{
    mode "{phys_res}"
    scale {scale}
    backdrop-color "#070D15"{vrr_line}

    hot-corners {{
        top-left
    }}
}}'''
    txt = re.sub(r'output\s+"[^"]+"\s*\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}', new_output, txt, count=1)

    # GPU environment lines inside Niri
    gpu_env_map = {
        "amd": [
            '    LIBVA_DRIVER_NAME "radeonsi"',
            '    VDPAU_DRIVER "radeonsi"',
            '    AMD_VULKAN_ICD "RADV"',
            '    RADV_PERFTEST "aco"',
        ],
        "intel_modern": [
            '    LIBVA_DRIVER_NAME "iHD"',
        ],
        "intel_legacy": [
            '    LIBVA_DRIVER_NAME "i965"',
        ],
        "nvidia_open": [
            '    LIBVA_DRIVER_NAME "nvidia"',
            '    __GLX_VENDOR_LIBRARY_NAME "nvidia"',
        ],
        "hybrid_intel_nvidia_open": [
            '    LIBVA_DRIVER_NAME "iHD"',
        ],
        "hybrid_intel_nvidia_legacy": [
            '    LIBVA_DRIVER_NAME "i965"',
        ],
    }
    txt = re.sub(r'^[ \t]*(LIBVA_DRIVER_NAME|VDPAU_DRIVER|AMD_VULKAN_ICD|RADV_PERFTEST|__GLX_VENDOR_LIBRARY_NAME)\s+"[^"]+"\n', '', txt, flags=re.M)
    extra_lines = "\n".join(gpu_env_map.get(gpu_stack, []))
    if extra_lines:
        txt = txt.replace('    MOZ_ENABLE_WAYLAND "1"', f'    MOZ_ENABLE_WAYLAND "1"\n{extra_lines}', 1)

    # Paths for vibepanel and xwayland-satellite
    txt = re.sub(r'spawn-at-startup\s+"[^"]*vibepanel"', f'spawn-at-startup "{vibepanel_bin}"', txt)
    txt = re.sub(r'(xwayland-satellite\s*\{\s*path\s+)"[^"]+"', rf'\1"{xway_bin}"', txt, flags=re.S)

    # Blur capability adaptation
    if not blur_ok:
        txt = re.sub(r'blur\s*\{\s*passes\s+\d+[^}]*\}', 'blur {\n    off\n}', txt, flags=re.S)
        txt = re.sub(r'blur\s+true', 'blur false', txt)
        txt = re.sub(r'^\s*opacity\s+0\.\d+\s*\n', '', txt, flags=re.M)

    # cavaunderbar width adaptation (only inside cavaunderbar block!)
    def patch_cava_block(m):
        blk = m.group(0)
        blk = re.sub(r'min-width\s+\d+', f'min-width {log_w}', blk)
        blk = re.sub(r'max-width\s+\d+', f'max-width {log_w}', blk)
        return blk
    txt = re.sub(r'window-rule\s*\{[^{}]*match\s+app-id="cavaunderbar"[^{}]*(?:\{[^{}]*\}[^{}]*)*\}', patch_cava_block, txt)

    niri_conf.write_text(txt, encoding="utf-8")

# 3. Adapt environment.d/10-performance.conf
perf_conf = cfg / "environment.d/10-performance.conf"
if perf_conf.exists():
    perf_gpu = {
        "amd": "LIBVA_DRIVER_NAME=radeonsi\nVDPAU_DRIVER=radeonsi\nAMD_VULKAN_ICD=RADV\nRADV_PERFTEST=aco\nmesa_glthread=true",
        "intel_modern": "LIBVA_DRIVER_NAME=iHD\nmesa_glthread=true",
        "intel_legacy": "LIBVA_DRIVER_NAME=i965",
        "nvidia_open": "LIBVA_DRIVER_NAME=nvidia\n__GLX_VENDOR_LIBRARY_NAME=nvidia",
        "hybrid_intel_nvidia_open": "LIBVA_DRIVER_NAME=iHD\nmesa_glthread=true",
        "hybrid_intel_nvidia_legacy": "LIBVA_DRIVER_NAME=i965",
        "vm": "",
        "generic": "",
    }.get(gpu_stack, "")
    perf_conf.write_text(
        f"# Generated dynamically for {gpu_stack}\n{perf_gpu}\nMESA_SHADER_CACHE_MAX_SIZE=2G\nMOZ_ENABLE_WAYLAND=1\nQT_QPA_PLATFORM=wayland\nELECTRON_OZONE_PLATFORM_HINT=auto\n",
        encoding="utf-8",
    )

# 4. Adapt vibepanel/config.toml (включая compositor = "niri" для vibepanel 0.18+)
vp_conf = cfg / "vibepanel/config.toml"
if vp_conf.exists():
    vtxt = vp_conf.read_text(encoding="utf-8")
    vtxt = re.sub(r'^blur\s*=\s*(true|false)', f'blur = {"true" if blur_ok else "false"}', vtxt, flags=re.M)
    vtxt = re.sub(r'^bluetooth\s*=\s*(true|false)', f'bluetooth = {"true" if has_bt else "false"}', vtxt, flags=re.M)
    if "compositor =" not in vtxt:
        vtxt = re.sub(r'^(\[advanced\]\s*\n)', r'\1compositor = "niri"\n', vtxt, flags=re.M)
    if not has_bat:
        vtxt = re.sub(r'^\s*"battery",\s*\n', '', vtxt, flags=re.M)
    if not has_bt:
        vtxt = re.sub(r'^\s*"custom-headset",\s*\n', '', vtxt, flags=re.M)
    vp_conf.write_text(vtxt, encoding="utf-8")

# 4b. Locale environment для foot / Wayland-демонов
env_dir = cfg / "environment.d"
env_dir.mkdir(parents=True, exist_ok=True)
(env_dir / "00-locale.conf").write_text("LANG=en_US.UTF-8\nLC_ALL=en_US.UTF-8\n", encoding="utf-8")

# 5. Adapt swaylock indicator center & video decode
sl_conf = cfg / "swaylock/config"
if sl_conf.exists():
    stxt = sl_conf.read_text(encoding="utf-8")
    stxt = re.sub(r'^indicator-x-position=.*', f'indicator-x-position={log_w // 2}', stxt, flags=re.M)
    stxt = re.sub(r'^indicator-y-position=.*', f'indicator-y-position={int(round(log_h * 0.66))}', stxt, flags=re.M)
    sl_conf.write_text(stxt, encoding="utf-8")

for vscr in (cfg / "swaylock/bg.sh", cfg / "niri/scripts/restore-wallpaper.sh", cfg / "niri/scripts/wallpaper-selector.sh"):
    if vscr.exists():
        t = vscr.read_text(encoding="utf-8")
        if not vaapi_ok:
            t = t.replace("hwdec=vaapi", "hwdec=no").replace("hwdec=auto", "hwdec=no")
        if gpu_stack == "intel_legacy":
            t = t.replace("mpvpaper -p -f -a MAX ", "mpvpaper -f ").replace("mpvpaper -p -a MAX ", "mpvpaper ")
        if vscr.name == "wallpaper-selector.sh":
            t = re.sub(r'TARGET_RES="\$\{TARGET_RES:-[^"]+\}"', f'TARGET_RES="${{TARGET_RES:-{log_w}x{log_h}}}"', t)
        if vscr.name in ("wallpaper-selector.sh", "restore-wallpaper.sh"):
            t = t.replace("echo 'eDP-1'", f"echo '{conn}'").replace(":-eDP-1", f":-{conn}")
        vscr.write_text(t, encoding="utf-8")

# 6. Adapt fastfetch path & dynamic sixel sizing on smaller screens (keep type=raw + ritsu.sixel)
ff_conf = cfg / "fastfetch/config.jsonc"
if ff_conf.exists():
    try:
        ff_data = json.loads(ff_conf.read_text(encoding="utf-8"))
        ritsu_jpg = cfg / "fastfetch/ritsu.jpg"
        ritsu_sixel = cfg / "fastfetch/ritsu.sixel"
        if int(os.environ.get("HW_PHYS_W", "1920")) < 1920 and ritsu_jpg.exists():
            rw = max(120, round(173 * log_w / 1366))
            rh = max(170, round(245 * log_h / 768))
            subprocess.run(["magick", str(ritsu_jpg), "-resize", f"{rw}x{rh}", f"sixel:{ritsu_sixel}"], check=False)
        if "logo" in ff_data and "source" in ff_data["logo"]:
            ff_data["logo"]["source"] = ff_data["logo"]["source"].replace("/home/chezok", str(thome))
        ff_conf.write_text(json.dumps(ff_data, indent=2) + "\n", encoding="utf-8")
    except Exception:
        ftxt = ff_conf.read_text(encoding="utf-8").replace("/home/chezok", str(thome))
        ff_conf.write_text(ftxt, encoding="utf-8")

# 7. Adapt circle_search_app.py interpreter if username != chezok
cs_app = cfg / "niri/scripts/circle_search_app.py"
if cs_app.exists() and str(thome) != "/home/chezok":
    ct = cs_app.read_text(encoding="utf-8").replace("/home/chezok", str(thome))
    cs_app.write_text(ct, encoding="utf-8")

# 8. Adapt spicetify/config-xpui.ini paths cleanly
sp_conf = cfg / "spicetify/config-xpui.ini"
if sp_conf.exists():
    st = sp_conf.read_text(encoding="utf-8")
    st = re.sub(r'^spotify_path\s*=.*$', 'spotify_path           = /opt/spotify/', st, flags=re.M)
    st = re.sub(r'^prefs_path\s*=.*$', f'prefs_path             = {thome}/.config/spotify/prefs', st, flags=re.M)
    sp_conf.write_text(st, encoding="utf-8")
PYEOF

    # Проверка синтаксиса Niri config прямо сейчас!
    if command -v niri &>/dev/null && [[ -f "${thome}/.config/niri/config.kdl" ]]; then
        env -u WAYLAND_DISPLAY -u DISPLAY niri validate -c "${thome}/.config/niri/config.kdl" \
            || die_with_msg "Сгенерированный niri/config.kdl не прошёл проверку 'niri validate'!"
    fi
    ok "Конфиги успешно адаптированы и проверены."
}

deploy_dotfiles_stack() {
    set_step "Копирование актуальных конфигов, тем, обоев, компиляция локальных модулей"

    local target_user="${USERNAME:-chezok}"
    local target_home="/home/${target_user}"
    local df="${DOTFILES_DIR}/dotfiles"
    local cfg="${target_home}/.config"
    local bin="${target_home}/.local/bin"

    mkdir -p "$cfg" "$bin" "${target_home}/.local/share" "${target_home}/.local/lib"

    local old_spice_ver="" old_spice_with=""
    if [[ -f "${cfg}/spicetify/config-xpui.ini" ]]; then
        old_spice_ver="$(awk -F= '/^version[[:space:]]*=/{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2}' "${cfg}/spicetify/config-xpui.ini" 2>/dev/null | head -n1 || true)"
        old_spice_with="$(awk -F= '/^with[[:space:]]*=/{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2}' "${cfg}/spicetify/config-xpui.ini" 2>/dev/null | head -n1 || true)"
    fi

    local d
    for d in niri vibepanel foot cava matugen swaync rofi gtk-3.0 gtk-4.0 fastfetch custom-sidebar swaylock environment.d sptlrx waylyrics quickshell fuzzel btop illogical-impulse wal spicetify; do
        if [[ -d "${df}/${d}" ]]; then
            rm -rf "${cfg:?}/${d}"
            cp -a "${df}/${d}" "${cfg}/${d}"
        fi
    done

    if [[ -n "$old_spice_ver" && -n "$old_spice_with" && -f "${cfg}/spicetify/config-xpui.ini" && ! -f /opt/spotify/Apps/xpui.spa ]]; then
        sed -i "s|^version[[:space:]]*=.*|version = ${old_spice_ver}|; s|^with[[:space:]]*=.*|with    = ${old_spice_with}|" "${cfg}/spicetify/config-xpui.ini" 2>/dev/null || true
    fi

    # Совместимость для старых скриптов, обращающихся к ~/.config/hypr/scripts
    mkdir -p "${cfg}/hypr"
    ln -sfn "${cfg}/niri/scripts" "${cfg}/hypr/scripts"

    # Systemd user units
    if [[ -d "${df}/systemd" ]]; then
        rm -rf "${cfg}/systemd/user"
        mkdir -p "${cfg}/systemd"
        cp -a "${df}/systemd" "${cfg}/systemd/user"
    fi

    # .bashrc
    [[ -f "${df}/bash/.bashrc" ]] && cp "${df}/bash/.bashrc" "${target_home}/.bashrc"

    # Скрипты в ~/.local/bin (только текстовые скрипты, без хост-бинарников!)
    if [[ -d "${df}/scripts" ]]; then
        cp -a "${df}/scripts"/. "${bin}/"
        chmod +x "${bin}/"* 2>/dev/null || true
    fi
    ln -sf "${bin}/yt-lyrics" "${bin}/sptlrx-yt" 2>/dev/null || true
    mkdir -p /usr/local/bin
    ln -sf "${bin}/cava_manager.sh" /usr/local/bin/cava-daemon 2>/dev/null || true

    # Компиляция libnemolocale.so и custom-sidebar нативно под целевой CPU!
    if [[ -f "${df}/lib/libnemolocale.c" ]]; then
        cp "${df}/lib/libnemolocale.c" "${target_home}/.local/lib/libnemolocale.c"
        if command -v gcc &>/dev/null; then
            gcc -O2 -shared -fPIC "${target_home}/.local/lib/libnemolocale.c" -o "${target_home}/.local/lib/libnemolocale.so" -ldl \
                || warn "Не удалось скомпилировать libnemolocale.so"
        fi
    fi

    if [[ -f "${cfg}/custom-sidebar/Makefile" ]] && pkg-config --exists gtk4 gtk4-layer-shell-0 2>/dev/null; then
        HOME="$target_home" make -C "${cfg}/custom-sidebar" clean all >/dev/null 2>&1 \
            || warn "custom-sidebar не скомпилировался (опционально)."
    fi

    # Обои ~/67
    if [[ -d "${df}/wallpapers" ]]; then
        mkdir -p "${target_home}/67"
        cp -a "${df}/wallpapers"/. "${target_home}/67/"
    fi

    # Иконки (уже разыменованные без битых симлинков), GTK темы, курсор Furina
    if [[ -d "${DOTFILES_DIR}/themes/icons" ]]; then
        mkdir -p "${target_home}/.local/share/icons" /usr/share/icons
        cp -a "${DOTFILES_DIR}/themes/icons"/. "${target_home}/.local/share/icons/"
        cp -a "${DOTFILES_DIR}/themes/icons"/. /usr/share/icons/ 2>/dev/null || true
        gtk-update-icon-cache "${target_home}/.local/share/icons/Tela-circle-wal" 2>/dev/null || true
    fi
    if [[ -d "${DOTFILES_DIR}/themes/cursors/Furina" ]]; then
        mkdir -p "${target_home}/.local/share/icons/Furina" "${target_home}/.icons/Furina" /usr/share/icons/Furina
        cp -a "${DOTFILES_DIR}/themes/cursors/Furina"/. "${target_home}/.local/share/icons/Furina/"
        cp -a "${DOTFILES_DIR}/themes/cursors/Furina"/. "${target_home}/.icons/Furina/" 2>/dev/null || true
        cp -a "${DOTFILES_DIR}/themes/cursors/Furina"/. /usr/share/icons/Furina/ 2>/dev/null || true
    fi
    if [[ -d "${DOTFILES_DIR}/themes/cursors/default" ]]; then
        mkdir -p "${target_home}/.icons/default" /usr/share/icons/default
        cp -a "${DOTFILES_DIR}/themes/cursors/default"/. "${target_home}/.icons/default/"
        cp -a "${DOTFILES_DIR}/themes/cursors/default"/. /usr/share/icons/default/ 2>/dev/null || true
    fi
    [[ -d "${DOTFILES_DIR}/themes/gtk" ]] && {
        mkdir -p "${target_home}/.local/share/themes"
        cp -a "${DOTFILES_DIR}/themes/gtk"/. "${target_home}/.local/share/themes/"
    }

    # Шрифты, локали, .desktop, звуки, nemo actions, face, mimeapps
    for sub in fonts locale applications sounds; do
        if [[ -d "${df}/${sub}" ]]; then
            mkdir -p "${target_home}/.local/share/${sub}"
            cp -a "${df}/${sub}"/. "${target_home}/.local/share/${sub}/"
        fi
    done
    [[ -d "${df}/fonts" ]] && fc-cache -f "${target_home}/.local/share/fonts" 2>/dev/null || true
    if [[ -d "${df}/nemo/actions" ]]; then
        mkdir -p "${target_home}/.local/share/nemo/actions"
        cp -a "${df}/nemo/actions"/. "${target_home}/.local/share/nemo/actions/"
    fi
    [[ -f "${df}/face/.face.icon" ]] && cp "${df}/face/.face.icon" "${target_home}/.face.icon"
    [[ -f "${df}/face/.face" ]] && cp "${df}/face/.face" "${target_home}/.face"
    [[ -f "${df}/mimeapps.list" ]] && cp "${df}/mimeapps.list" "${cfg}/mimeapps.list"
    [[ -f "${df}/user-dirs.dirs" ]] && cp "${df}/user-dirs.dirs" "${cfg}/user-dirs.dirs"

    # Zen Browser CSS (под *.Default (release) и *.Default*, плюс шаблон)
    if [[ -d "${df}/zen-css" ]]; then
        mkdir -p "${cfg}/zen/template/chrome"
        [[ -f "${df}/zen-css/userChrome.css" ]] && cp "${df}/zen-css/userChrome.css" "${cfg}/zen/template/chrome/"
        [[ -f "${df}/zen-css/userContent.css" ]] && cp "${df}/zen-css/userContent.css" "${cfg}/zen/template/chrome/"
        [[ -f "${df}/zen-css/user.js" ]] && cp "${df}/zen-css/user.js" "${cfg}/zen/template/"
        while IFS= read -r zprof; do
            mkdir -p "${zprof}/chrome"
            [[ -f "${df}/zen-css/userChrome.css" ]] && cp "${df}/zen-css/userChrome.css" "${zprof}/chrome/"
            [[ -f "${df}/zen-css/userContent.css" ]] && cp "${df}/zen-css/userContent.css" "${zprof}/chrome/"
            [[ -f "${df}/zen-css/user.js" ]] && cp "${df}/zen-css/user.js" "${zprof}/"
        done < <(find "${cfg}/zen" -maxdepth 1 -type d \( -name "*.Default (release)" -o -name "*.Default*" \) 2>/dev/null || true)
    fi

    # Системные переменные курсора
    touch /etc/environment
    sed -i '/XCURSOR_THEME/d;/XCURSOR_SIZE/d' /etc/environment 2>/dev/null || true
    printf 'XCURSOR_THEME=Furina\nXCURSOR_SIZE=32\n' >> /etc/environment

    # Адаптация конфигов и проверка Niri
    adapt_configs_for_hardware

    # Предварительная генерация превью и оптимизация видеообоев (чтобы работали сразу после входа)
    if [[ -x "${cfg}/niri/scripts/wallpaper-selector.sh" ]] && command -v ffmpeg &>/dev/null; then
        info "Предварительная оптимизация видеообоев и превью (~/67)..."
        chown -R "${target_user}:${target_user}" "${target_home}"
        su - "$target_user" -c "bash '${cfg}/niri/scripts/wallpaper-selector.sh' --sync-only" 2>/dev/null \
            || warn "Предварительная оптимизация видеообоев завершилась с предупреждением."
    fi

    # Первичная генерация темы pywal + синхронизация Vibepanel/Cava
    local first_wall=""
    first_wall="$(find "${target_home}/67" -maxdepth 1 -type f \( -iname '*.jpg' -o -iname '*.png' \) 2>/dev/null | head -n 1 || true)"
    if [[ -n "$first_wall" ]]; then
        chown -R "${target_user}:${target_user}" "${target_home}"
        su - "$target_user" -c "wal -n -i '$first_wall' --backend haishoku 2>/dev/null || wal -n -i '$first_wall' 2>/dev/null || true"
        if [[ -x "${cfg}/niri/scripts/sync_vibepanel_cava.py" ]]; then
            su - "$target_user" -c "python3 '${cfg}/niri/scripts/sync_vibepanel_cava.py' 2>/dev/null || true"
        fi
    fi

    # Перенос SSH authorized_keys с Live ISO (если присутствовал)
    if [[ -f /root/.ssh/authorized_keys ]]; then
        mkdir -p "${target_home}/.ssh"
        cp /root/.ssh/authorized_keys "${target_home}/.ssh/authorized_keys"
        chmod 700 "${target_home}/.ssh"
        chmod 600 "${target_home}/.ssh/authorized_keys"
    fi

    # Включение пользовательских systemd сокетов и таймеров
    mkdir -p "${cfg}/systemd/user/sockets.target.wants" "${cfg}/systemd/user/default.target.wants" "${cfg}/systemd/user/timers.target.wants"
    ln -sf /usr/lib/systemd/user/pipewire.socket "${cfg}/systemd/user/sockets.target.wants/pipewire.socket" 2>/dev/null || true
    ln -sf /usr/lib/systemd/user/pipewire-pulse.socket "${cfg}/systemd/user/sockets.target.wants/pipewire-pulse.socket" 2>/dev/null || true
    ln -sf /usr/lib/systemd/user/foot-server.socket "${cfg}/systemd/user/sockets.target.wants/foot-server.socket" 2>/dev/null || true
    [[ -f "${cfg}/systemd/user/udiskie.service" ]] && ln -sf "${cfg}/systemd/user/udiskie.service" "${cfg}/systemd/user/default.target.wants/udiskie.service" 2>/dev/null || true
    [[ -f "${cfg}/systemd/user/nightlight-on.timer" ]] && ln -sf "${cfg}/systemd/user/nightlight-on.timer" "${cfg}/systemd/user/timers.target.wants/nightlight-on.timer" 2>/dev/null || true
    [[ -f "${cfg}/systemd/user/nightlight-off.timer" ]] && ln -sf "${cfg}/systemd/user/nightlight-off.timer" "${cfg}/systemd/user/timers.target.wants/nightlight-off.timer" 2>/dev/null || true

    # gsettings
    su - "$target_user" -c "
        dbus-run-session -- bash -c '
            gsettings set org.gnome.desktop.interface gtk-theme \"Mint-Y-Dark\" || true
            gsettings set org.gnome.desktop.interface icon-theme \"Tela-circle-wal\" || true
            gsettings set org.gnome.desktop.interface cursor-theme \"Furina\" || true
            gsettings set org.gnome.desktop.interface color-scheme \"prefer-dark\" || true
            gsettings set org.gnome.desktop.interface font-name \"Adwaita Sans 11\" || true
        ' 2>/dev/null || true
    "

    chown -R "${target_user}:${target_user}" "${target_home}"
    ok "Все конфиги разложены и адаптированы."
}

setup_circle_to_search() {
    [[ "${ENABLE_CIRCLE_SEARCH:-1}" -eq 1 ]] || return 0
    set_step "Настройка Circle to Search (venv, Chrome профиль, Whisper при поддержке)"

    local thome="/home/${USERNAME}"
    local venv="${thome}/.local/share/circle-search-venv"
    local chrome_dir="${thome}/.local/share/circle-search-chrome/Default"

    if [[ ! -d "$venv" ]]; then
        su - "$USERNAME" -c "python3 -m venv --system-site-packages '$venv'"
    fi

    ensure_resolv_conf
    if ! su - "$USERNAME" -c "'$venv/bin/pip' install -q --no-input 'git+https://github.com/bropines/chrome-lens-py.git' shazamio pillow protobuf httpx"; then
        warn "Часть зависимостей Circle to Search не скачалась с первого раза — проверь сеть или pip позже."
    fi

    if [[ "$HW_SUPPORTS_WHISPER" -eq 1 ]]; then
        info "CPU с AVX2 и >=3GB RAM: устанавливаем faster-whisper для голосового ввода..."
        su - "$USERNAME" -c "'$venv/bin/pip' install -q --no-input faster-whisper" \
            || warn "faster-whisper не установился (текстовый и музыкальный поиск продолжат работать)."
    else
        warn "CPU без AVX2 или <3GB RAM: faster-whisper пропущен (чтобы не тормозить/не падать по SIGILL)."
    fi

    mkdir -p "$chrome_dir"
    cat > "${chrome_dir}/Preferences" <<'PREFS_EOF'
{"intl":{"accept_languages":"ru-RU,ru,en-US,en","selected_languages":"ru-RU,ru,en-US,en"},"translate":{"enabled":false},"translate_blocked_languages":["ru","en"],"browser":{"has_seen_welcome_page":true}}
PREFS_EOF
    chown -R "${USERNAME}:${USERNAME}" "${thome}/.local/share/circle-search-venv" "${thome}/.local/share/circle-search-chrome" 2>/dev/null || true
    ok "Circle to Search подготовлен."
}

setup_zapret_service() {
    [[ "${ENABLE_ZAPRET:-1}" -eq 1 ]] || return 0
    set_step "Настройка zapret"
    local zconf="${DOTFILES_DIR}/dotfiles/zapret/config"
    if [[ -d /opt/zapret && -f "$zconf" ]]; then
        cp "$zconf" /opt/zapret/config
        systemctl enable zapret 2>/dev/null || true
        ok "Конфиг zapret применён и служба включена."
    elif systemctl list-unit-files | grep -q "^zapret\.service"; then
        systemctl enable zapret 2>/dev/null || true
        ok "Служба zapret включена."
    else
        warn "zapret не найден в /opt/zapret — пропущено."
    fi
}

setup_spicetify_mod() {
    [[ "${INSTALL_EXTRAS:-1}" -eq 1 ]] || return 0
    command -v spicetify &>/dev/null || return 0
    [[ -d /opt/spotify ]] || { warn "Spotify не найден в /opt/spotify — Spicetify пропущен."; return 0; }

    set_step "Применение мода Spicetify (Marketplace + конфиг)"
    local thome="/home/${USERNAME}"
    mkdir -p "${thome}/.config/spotify"
    [[ -f "${thome}/.config/spotify/prefs" ]] || touch "${thome}/.config/spotify/prefs"
    chown -R "${USERNAME}:${USERNAME}" "${thome}/.config/spotify" "${thome}/.config/spicetify" 2>/dev/null || true

    # Spicetify требует права записи в /opt/spotify и /opt/spotify/Apps от имени пользователя
    chmod a+wr /opt/spotify 2>/dev/null || true
    [[ -d /opt/spotify/Apps ]] && chmod -R a+wrX /opt/spotify/Apps 2>/dev/null || true

    if [[ -f /opt/spotify/Apps/xpui.spa ]]; then
        # Свежий непатченный Spotify — чистим [Backup] и выполняем backup + apply
        if [[ -f "${thome}/.config/spicetify/config-xpui.ini" ]]; then
            sed -i 's|^version[[:space:]]*=.*|version =|; s|^with[[:space:]]*=.*|with    =|' "${thome}/.config/spicetify/config-xpui.ini" 2>/dev/null || true
        fi
        su - "$USERNAME" -c "spicetify --no-restart backup apply" \
            || warn "Не удалось автоматически применить Spicetify (выполни вручную после первого запуска Spotify: spicetify backup apply)."
    else
        # Spotify уже распакован/патчен — обновляем кастомизацию аккуратно
        su - "$USERNAME" -c "spicetify --no-restart apply" \
            || warn "spicetify apply вернул предупреждение (проверь spicetify backup apply после входа в Spotify)."
    fi
    ok "Spicetify настроен."
}

verify_installed_system() {
    set_step "Самопроверка установленной системы перед перезагрузкой"
    local errs=0
    local checks=(
        "test -f /boot/grub/grub.cfg|GRUB конфигурация"
        "test -f /boot/vmlinuz-linux-cachyos-bore|Ядро linux-cachyos-bore"
        "test -f /boot/initramfs-linux-cachyos-bore.img|Initramfs"
        "id ${USERNAME}|Пользователь ${USERNAME}"
        "command -v niri|Niri compositor"
        "command -v foot|Терминал foot"
        "command -v nemo|Файловый менеджер nemo"
        "systemctl is-enabled NetworkManager|Служба NetworkManager"
        "systemctl is-enabled sddm|Служба SDDM"
        "grep -q nameserver /etc/resolv.conf|DNS /etc/resolv.conf"
    )
    [[ "$HW_BOOT_MODE" == "uefi" ]] && checks+=("test -f /boot/efi/EFI/BOOT/BOOTX64.EFI|UEFI BOOTX64.EFI")

    for item in "${checks[@]}"; do
        local cmd="${item%%|*}"
        local label="${item##*|}"
        if eval "$cmd" >/dev/null 2>&1; then
            ok "✓ ${label}"
        else
            echo -e "${RED}[FAIL]${NC} ✗ ${label}" >&2
            errs=$((errs + 1))
        fi
    done

    if [[ "${#INSTALL_WARNINGS[@]}" -gt 0 ]]; then
        echo ""
        warn "Предупреждения/авто-фоллбеки во время установки (${#INSTALL_WARNINGS[@]} шт.):"
        for w in "${INSTALL_WARNINGS[@]}"; do
            echo -e "  ${YELLOW}-${NC} $w"
        done
    fi

    [[ "$errs" -eq 0 ]] || die_with_msg "Самопроверка выявила критические сбои (${errs})."
    ok "Все критические проверки пройдены (0 ошибок)."
}

# ────────────────────────────── ФАЗА 2: CHROOT ────────────────────────────────
phase_chroot() {
    CURRENT_PHASE="PHASE_2_CHROOT"
    enable_logging
    header "CHEZOK ARCH / CACHYOS REPLICATOR — ФАЗА 2 (CHROOT)"

    [[ -f /install-vars.env ]] && source /install-vars.env
    AUTORUN="${AUTORUN:-0}"
    [[ -n "${ROOT_PASS:-}" ]] || ROOT_PASS="root"
    [[ -n "${USER_PASS:-}" ]] || USER_PASS="chezok"

    ensure_resolv_conf
    configure_pacman_conf /etc/pacman.conf
    configure_makepkg_timeouts /etc/makepkg.conf

    probe_hardware
    save_hw_profile

    if [[ "${HW_RAM_MB:-8192}" -lt 6000 ]] && [[ -z "$(swapon --show 2>/dev/null || true)" ]]; then
        set_step "Мало ОЗУ (${HW_RAM_MB}MB): подключение временного swap-файла 4G для сборки пакетов"
        if (fallocate -l 4G /.installer-swapfile 2>/dev/null || dd if=/dev/zero of=/.installer-swapfile bs=1M count=4096 status=none) &&
           chmod 600 /.installer-swapfile && mkswap /.installer-swapfile >/dev/null && swapon /.installer-swapfile; then
            ok "Временный swap 4G активирован."
        else
            rm -f /.installer-swapfile
            warn "Не удалось подключить временный swap-файл."
        fi
    fi

    setup_cachyos_repos

    set_step "Установка ядра CachyOS Bore и системных оптимизаций"
    local zram_mb=$(( HW_RAM_MB > 4096 ? 4096 : HW_RAM_MB ))
    install_repo_group required mkinitcpio linux-cachyos-bore linux-cachyos-bore-headers linux-firmware
    install_repo_group optional cachyos-settings scx-scheds ananicy-cpp cachyos-ananicy-rules zram-generator ${HW_UCODE_PKG:+"$HW_UCODE_PKG"}

    cat > /etc/systemd/zram-generator.conf <<EOF
[zram0]
zram-size = ${zram_mb}
compression-algorithm = zstd
EOF

    if [[ -f /etc/mkinitcpio.conf ]]; then
        sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont block filesystems fsck)/' /etc/mkinitcpio.conf
    fi
    mkinitcpio -P

    set_step "Время, локали, hostname и создание пользователя ${USERNAME}"
    ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
    hwclock --systohc
    sed -i "s/^#${LOCALE_LANG}/${LOCALE_LANG}/" /etc/locale.gen
    sed -i "s/^#${LOCALE_RU}/${LOCALE_RU}/" /etc/locale.gen
    locale-gen
    echo "LANG=${LOCALE_LANG}" > /etc/locale.conf
    echo "KEYMAP=${KEYMAP}" > /etc/vconsole.conf
    echo "FONT=cyr-sun16" >> /etc/vconsole.conf

    echo "${HOSTNAME}" > /etc/hostname
    cat > /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
EOF

    echo "root:${ROOT_PASS}" | chpasswd
    id -u "$USERNAME" >/dev/null 2>&1 || useradd -m -G wheel,audio,video,storage,optical,network,power -s /bin/bash "$USERNAME"
    echo "${USERNAME}:${USER_PASS}" | chpasswd
    sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

    mkdir -p /etc/sudoers.d
    cat > /etc/sudoers.d/99-installer-nopasswd <<EOF
${USERNAME} ALL=(ALL) NOPASSWD: ALL
nobody ALL=(ALL) NOPASSWD: ALL
EOF
    chmod 0440 /etc/sudoers.d/99-installer-nopasswd

    install_gpu_packages
    install_desktop_packages
    install_yay_helper
    install_aur_stack

    set_step "Клонирование репозитория dotfiles с GitHub (${DOTFILES_REPO})"
    DOTFILES_DIR="/home/${USERNAME}/dotfiles"
    if [[ "${USE_LOCAL_DOTFILES:-0}" == "1" && -d /dotfiles ]]; then
        rm -rf "$DOTFILES_DIR"
        cp -a /dotfiles "$DOTFILES_DIR"
        chown -R "${USERNAME}:${USERNAME}" "$DOTFILES_DIR"
    else
        rm -rf "$DOTFILES_DIR"
        local clone_ok=0 attempt
        for attempt in 1 2 3; do
            ensure_resolv_conf
            if su - "$USERNAME" -c "GIT_HTTP_LOW_SPEED_LIMIT=1024 GIT_HTTP_LOW_SPEED_TIME=60 git clone '$DOTFILES_REPO' '$DOTFILES_DIR'"; then
                clone_ok=1
                break
            fi
            warn "Не удалось клонировать dotfiles (попытка ${attempt}/3), повтор через 5 сек..."
            rm -rf "$DOTFILES_DIR"
            sleep 5
        done
        [[ "$clone_ok" -eq 1 ]] || die_with_msg "Не удалось скачать ${DOTFILES_REPO} с GitHub!"
    fi

    install_grub_and_theme
    configure_sddm
    deploy_dotfiles_stack
    setup_circle_to_search
    setup_zapret_service
    setup_spicetify_mod

    set_step "Включение системных служб и Polkit"
    systemctl enable NetworkManager sshd sddm udisks2 power-profiles-daemon 2>/dev/null || true
    systemctl enable scx ananicy-cpp 2>/dev/null || true
    if [[ "$HW_HAS_BT" -eq 1 ]]; then
        systemctl enable bluetooth 2>/dev/null || true
        mkdir -p /etc/modules-load.d
        printf 'bluetooth\nhci_vhci\n' > /etc/modules-load.d/bluetooth.conf
    else
        info "Bluetooth-адаптер не обнаружен — службу bluetooth не включаем."
    fi

    mkdir -p /etc/polkit-1/rules.d
    cat > /etc/polkit-1/rules.d/50-networkmanager.rules <<EOF
polkit.addRule(function(action, subject) {
    if (action.id.indexOf("org.freedesktop.NetworkManager.") === 0 && subject.user === "${USERNAME}") {
        return polkit.Result.YES;
    }
});
EOF
    cat > /etc/polkit-1/rules.d/50-udisks2.rules <<EOF
polkit.addRule(function(action, subject) {
    if (action.id.indexOf("org.freedesktop.udisks2.") === 0 && subject.user === "${USERNAME}") {
        return polkit.Result.YES;
    }
});
EOF

    verify_installed_system

    if [[ "${KEEP_INSTALLER_SUDO:-0}" != "1" ]]; then
        rm -f /etc/sudoers.d/99-installer-nopasswd
        echo "${USERNAME} ALL=(ALL:ALL) ALL" > "/etc/sudoers.d/${USERNAME}"
        chmod 0440 "/etc/sudoers.d/${USERNAME}"
    fi
    rm -rf /dotfiles /tmp/cachyos-bootstrap /tmp/all_repo_pkgs.txt
    if [[ -f /.installer-swapfile ]]; then
        swapoff /.installer-swapfile 2>/dev/null || true
        rm -f /.installer-swapfile
    fi
    rm -f /install-vars.env /install-arch.sh
}

# ────────────────────────────── РЕЖИМ ПОВТОРНОГО ДЕПЛОЯ ───────────────────────
phase_apply_dotfiles() {
    CURRENT_PHASE="APPLY_DOTFILES"
    enable_logging
    header "CHEZOK REPLICATOR — АДАПТАЦИЯ КОНФИГОВ НА ЖИВОЙ СИСТЕМЕ"

    [[ "$EUID" -eq 0 ]] || die_with_msg "Запусти через sudo: sudo USERNAME=\$USER bash install-arch.sh --apply-dotfiles"
    if [[ -n "${SUDO_USER:-}" && "${USERNAME}" == "chezok" ]]; then
        USERNAME="$SUDO_USER"
    fi
    DOTFILES_DIR="/home/${USERNAME}/dotfiles"
    [[ -d "${DOTFILES_DIR}/dotfiles" ]] || die_with_msg "Не найден каталог ${DOTFILES_DIR}/dotfiles"

    probe_hardware
    save_hw_profile
    deploy_dotfiles_stack
    setup_spicetify_mod
    ok "Конфиги передеплоены и адаптированы под текущее железо!"
}

# ────────────────────────────── ЭКСПОРТ НА GITHUB ─────────────────────────────
phase_github() {
    CURRENT_PHASE="GITHUB_SYNC"
    header "СИНХРОНИЗАЦИЯ И ОТПРАВКА В GITHUB (${DOTFILES_REPO})"
    [[ "$EUID" -ne 0 ]] || die_with_msg "Запускай --github от обычного пользователя!"

    local repo_dir="$HOME/dotfiles"
    [[ -d "$repo_dir/.git" ]] || die_with_msg "Репозиторий $repo_dir не инициализирован."

    cd "$repo_dir"
    cp "$SCRIPT_SELF" "$repo_dir/install-arch.sh" 2>/dev/null || true
    cp "$repo_dir/install-arch.sh" "$repo_dir/install.sh"
    chmod +x "$repo_dir/install-arch.sh" "$repo_dir/install.sh"

    git status --short
    git add -A
    git commit -m "feat(installer): universal hardware-adaptive replicator ($(date +%Y-%m-%d))" || info "Новых изменений для коммита нет."
    git push -u origin main
    ok "Отправлено на GitHub!"
}

main() {
    case "${1:-}" in
        --chroot)         phase_chroot ;;
        --apply-dotfiles) phase_apply_dotfiles ;;
        --github)         phase_github ;;
        "")               phase_install ;;
        *)
            echo "Использование: $0 [--chroot|--apply-dotfiles|--github]"
            echo ""
            echo "  (без флага)       — Полная установка с Live ISO (спросит всё один раз в начале)"
            echo "  --chroot          — Внутренняя фаза в chroot"
            echo "  --apply-dotfiles  — Передеплоить и адаптировать дотфайлы на текущей системе (через sudo)"
            echo "  --github          — Сделать коммит и push в GitHub"
            exit 1
            ;;
    esac
}

main "$@"
