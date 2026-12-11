#!/usr/bin/env bash
set -euo pipefail

# Сборщик кастомного Arch Linux Live ISO на базе свежего официального образа:
#   - Автоматическое подключение к текущей Wi-Fi сети (через iwd)
#   - Автозапуск sshd + SSH-ключ пользователя (~/.ssh/id_ed25519.pub) в /root/.ssh/authorized_keys
#   - Встроенная копия ~/dotfiles в /root/dotfiles для оффлайн/быстрого старта install-arch.sh
#   - Баннер с полученным IP-адресом на tty1
#   - Полное сохранение BIOS/UEFI загрузчика оригинала для работы под Ventoy

if [[ "$EUID" -ne 0 ]]; then
    echo "Запусти через sudo: sudo bash $0" >&2
    exit 1
fi

REAL_USER="${SUDO_USER:-chezok}"
REAL_HOME="$(eval echo "~${REAL_USER}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SRC_ISO="${SRC_ISO:-${REAL_HOME}/backup_iso/archlinux-2026.11.01-x86_64.iso}"
OUT_ISO="${OUT_ISO:-${REAL_HOME}/backup_iso/archlinux-2026.11.01-ssh-x86_64.iso}"
VENTOY_DIR="${VENTOY_DIR:-/run/media/${REAL_USER}/Ventoy}"
WORK_DIR="$(mktemp -d /var/tmp/arch_iso_remaster_XXXXXX)"

cleanup() {
    rm -rf "$WORK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

echo "[1/7] Проверка зависимостей (squashfs-tools, libisoburn)..."
if ! command -v unsquashfs &>/dev/null || ! command -v mksquashfs &>/dev/null || ! command -v xorriso &>/dev/null; then
    pacman -S --needed --noconfirm squashfs-tools libisoburn
fi

[[ -f "$SRC_ISO" ]] || { echo "Не найден исходный ISO: $SRC_ISO" >&2; exit 1; }

# 1. Получаем SSH публичный ключ
PUBKEY_FILE=""
for cand in "${REAL_HOME}/.ssh/id_ed25519.pub" "${REAL_HOME}/.ssh/id_rsa.pub"; do
    if [[ -f "$cand" ]]; then
        PUBKEY_FILE="$cand"
        break
    fi
done
[[ -n "$PUBKEY_FILE" ]] || { echo "Не найден публичный SSH-ключ в ${REAL_HOME}/.ssh/" >&2; exit 1; }
echo "[2/7] SSH ключ: $PUBKEY_FILE"

# 2. Получаем Wi-Fi SSID и пароль из активного подключения NetworkManager
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PSK="${WIFI_PSK:-}"
if [[ -z "$WIFI_SSID" ]]; then
    active_uuid="$(nmcli -t -f UUID,TYPE connection show --active 2>/dev/null | awk -F: '$2=="802-11-wireless"{print $1; exit}' || true)"
    [[ -n "$active_uuid" ]] || { echo "Не найдено активное Wi-Fi подключение! Передай WIFI_SSID=... WIFI_PSK=..." >&2; exit 1; }
    WIFI_SSID="$(nmcli -s -g 802-11-wireless.ssid connection show uuid "$active_uuid")"
    WIFI_PSK="$(nmcli -s -g 802-11-wireless-security.psk connection show uuid "$active_uuid" || true)"
fi
[[ -n "$WIFI_SSID" ]] || { echo "Пустой WIFI_SSID!" >&2; exit 1; }
echo "[3/7] Wi-Fi SSID: '${WIFI_SSID}' (PSK длина: ${#WIFI_PSK})"

# 3. Извлекаем airootfs.sfs из официального ISO
echo "[4/7] Извлечение и распаковка airootfs.sfs..."
mkdir -p "${WORK_DIR}/iso_patch/arch/x86_64"
bsdtar -xf "$SRC_ISO" -C "${WORK_DIR}/iso_patch" arch/x86_64/airootfs.sfs
unsquashfs -d "${WORK_DIR}/squashfs-root" "${WORK_DIR}/iso_patch/arch/x86_64/airootfs.sfs" >/dev/null

ROOT="${WORK_DIR}/squashfs-root"

# 4. Вшиваем Wi-Fi профиль iwd + гарантируем DHCP через iwd/systemd-networkd
mkdir -p "${ROOT}/var/lib/iwd" "${ROOT}/etc/systemd/network"
chmod 700 "${ROOT}/var/lib/iwd"

if [[ "$WIFI_SSID" =~ ^[A-Za-z0-9._\ -]+$ ]]; then
    iwd_name="${WIFI_SSID}.psk"
else
    hex_ssid="$(printf '%s' "$WIFI_SSID" | od -An -tx1 | tr -d ' \n')"
    iwd_name="=${hex_ssid}.psk"
fi

if [[ -n "$WIFI_PSK" ]]; then
    cat > "${ROOT}/var/lib/iwd/${iwd_name}" <<EOF
[Settings]
AutoConnect=true

[Security]
Passphrase=${WIFI_PSK}
EOF
else
    open_name="${iwd_name%.psk}.open"
    cat > "${ROOT}/var/lib/iwd/${open_name}" <<EOF
[Settings]
AutoConnect=true
EOF
fi
chmod 600 "${ROOT}/var/lib/iwd/"*

# На случай, если в airootfs отсутствует wildcard DHCP для wlan
if [[ ! -f "${ROOT}/etc/systemd/network/20-wlan.network" && ! -f "${ROOT}/etc/systemd/network/25-wireless.network" ]]; then
    cat > "${ROOT}/etc/systemd/network/25-wireless.network" <<'EOF'
[Match]
Type=wlan

[Network]
DHCP=yes
IgnoreCarrierLoss=3s

[DHCPv4]
RouteMetric=600

[IPv6AcceptRA]
RouteMetric=600
EOF
fi

# 5. Включаем sshd + ключ пользователя
echo "[5/7] Настройка sshd, SSH-ключа, баннера tty1 и копии dotfiles..."
mkdir -p "${ROOT}/root/.ssh" "${ROOT}/etc/ssh/sshd_config.d" "${ROOT}/etc/systemd/system/multi-user.target.wants"
chmod 700 "${ROOT}/root/.ssh"
cat "$PUBKEY_FILE" > "${ROOT}/root/.ssh/authorized_keys"
chmod 600 "${ROOT}/root/.ssh/authorized_keys"

cat > "${ROOT}/etc/ssh/sshd_config.d/99-autosh.conf" <<'EOF'
PermitRootLogin prohibit-password
PubkeyAuthentication yes
PasswordAuthentication no
EOF

ln -sf /usr/lib/systemd/system/sshd.service "${ROOT}/etc/systemd/system/multi-user.target.wants/sshd.service"
ln -sf /usr/lib/systemd/system/iwd.service "${ROOT}/etc/systemd/system/multi-user.target.wants/iwd.service"

# Включаем кириллицу в TTY-консоли Live ISO с самого старта
cat > "${ROOT}/etc/vconsole.conf" <<'EOF'
KEYMAP=us
FONT=cyr-sun16
EOF

# Сервис баннера на tty1 + отключение power_save на Wi-Fi
mkdir -p "${ROOT}/usr/local/bin" "${ROOT}/etc/issue.d"
cat > "${ROOT}/usr/local/bin/live-ssh-ready" <<EOF
#!/usr/bin/env bash
for net in /sys/class/net/*; do
    dev="\${net##*/}"
    [[ "\$dev" == "lo" ]] && continue
    iw dev "\$dev" set power_save off 2>/dev/null || true
done

for _ in \$(seq 1 40); do
    ip4="\$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR==1{sub(/\/.*/,"",\$4); print \$4}')"
    [[ -n "\$ip4" ]] && break
    sleep 1
done

mkdir -p /etc/issue.d
if [[ -n "\${ip4:-}" ]]; then
    cat > /etc/issue.d/99-autosh.issue <<ISSUE
  ============================================================
  Wi-Fi (${WIFI_SSID}) + SSH ГОТОВЫ!
  IP этого ноутбука: \${ip4}
  Подключение с основного ПК: ssh root@\${ip4}
  Репозиторий установщика:    /root/dotfiles
  ============================================================
ISSUE
else
    cat > /etc/issue.d/99-autosh.issue <<ISSUE
  ============================================================
  ОЖИДАНИЕ IP НА WI-FI (${WIFI_SSID}) — проверь iwctl station list
  ============================================================
ISSUE
fi
kill -HUP \$(pgrep -x agetty) 2>/dev/null || true
EOF
chmod 755 "${ROOT}/usr/local/bin/live-ssh-ready"

cat > "${ROOT}/etc/systemd/system/live-ssh-ready.service" <<'EOF'
[Unit]
Description=Display Wi-Fi IP and SSH readiness on tty1
After=iwd.service systemd-networkd.service sshd.service

[Service]
Type=simple
ExecStart=/usr/local/bin/live-ssh-ready

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/live-ssh-ready.service "${ROOT}/etc/systemd/system/multi-user.target.wants/live-ssh-ready.service"

# Кладём только лёгкий загрузчик установщика (сами dotfiles скачаются с GitHub при установке)
mkdir -p "${ROOT}/root/dotfiles"
for item in install-arch.sh install.sh README.md; do
    if [[ -e "${SCRIPT_DIR}/${item}" ]]; then
        cp -a "${SCRIPT_DIR}/${item}" "${ROOT}/root/dotfiles/"
    fi
done
ln -sf /root/dotfiles/install-arch.sh "${ROOT}/root/install-arch.sh"
grep -q "KEEP_INSTALLER_SUDO" "${ROOT}/root/.bash_profile" 2>/dev/null || echo "export KEEP_INSTALLER_SUDO=1" >> "${ROOT}/root/.bash_profile"
chown -R root:root "${ROOT}/root/dotfiles" 2>/dev/null || true

# 6. Пересобираем airootfs.sfs и ISO с сохранением всех загрузочных структур
echo "[6/7] Сборка нового airootfs.sfs и гибридного ISO..."
rm -f "${WORK_DIR}/iso_patch/arch/x86_64/airootfs.sfs"
mksquashfs "$ROOT" "${WORK_DIR}/iso_patch/arch/x86_64/airootfs.sfs" -comp zstd -Xcompression-level 12 -noappend -no-progress
(
    cd "${WORK_DIR}/iso_patch/arch/x86_64"
    sha512sum airootfs.sfs > airootfs.sha512
)

rm -f "$OUT_ISO"
xorriso -indev "$SRC_ISO" \
    -outdev "$OUT_ISO" \
    -boot_image any replay \
    -rm /arch/x86_64/airootfs.sfs.cms.sig -- \
    -map "${WORK_DIR}/iso_patch/arch/x86_64/airootfs.sfs" /arch/x86_64/airootfs.sfs -- \
    -map "${WORK_DIR}/iso_patch/arch/x86_64/airootfs.sha512" /arch/x86_64/airootfs.sha512 -- \
    -commit

bsdtar -tf "$OUT_ISO" arch/x86_64/airootfs.sfs >/dev/null
iso_bytes="$(stat -c%s "$OUT_ISO")"
[[ "$iso_bytes" -ge 900000000 ]] || { echo "ОШИБКА: подозрительно маленький ISO (${iso_bytes} байт)!" >&2; exit 1; }
chown "${REAL_USER}:${REAL_USER}" "$OUT_ISO"
ls -lh "$OUT_ISO"

# 7. Копируем на флешку Ventoy, если она смонтирована
if [[ -d "$VENTOY_DIR" ]] && mountpoint -q "$VENTOY_DIR"; then
    echo "[7/7] Копирование образа на флешку Ventoy (${VENTOY_DIR})..."
    rm -f "${VENTOY_DIR}"/archlinux-*-x86_64.iso "${VENTOY_DIR}"/.tmp-arch.iso
    cp --no-preserve=ownership,mode "$OUT_ISO" "${VENTOY_DIR}/.tmp-arch.iso"
    mv "${VENTOY_DIR}/.tmp-arch.iso" "${VENTOY_DIR}/$(basename "$OUT_ISO")"
    sync
    ls -lh "$VENTOY_DIR"
    echo "ГОТОВО! Образ записан на флешку Ventoy и готов к загрузке второго ноутбука."
else
    echo "[7/7] Ventoy не смонтирован в ${VENTOY_DIR}. Скопируй вручную: $OUT_ISO"
fi
