#!/usr/bin/env bash
set -euo pipefail

# Безопасная запись готового Arch Linux Auto-SSH ISO на USB-флешку (UEFI + BIOS isohybrid)

if [[ "$EUID" -ne 0 ]]; then
    echo "Запусти через sudo: sudo bash $0" >&2
    exit 1
fi

REAL_USER="${SUDO_USER:-chezok}"
REAL_HOME="$(eval echo "~${REAL_USER}")"
ISO="${1:-${REAL_HOME}/backup_iso/archlinux-2026.11.01-ssh-x86_64.iso}"
USB_DEV="${2:-}"

[[ -f "$ISO" ]] || { echo "Не найден образ: $ISO" >&2; exit 1; }
iso_bytes="$(stat -c%s "$ISO")"
[[ "$iso_bytes" -ge 900000000 ]] || { echo "Подозрительно маленький образ ($iso_bytes байт)" >&2; exit 1; }

if [[ -z "$USB_DEV" ]]; then
    mapfile -t usb_list < <(lsblk -dpno NAME,TRAN,SIZE,MODEL | awk '$2=="usb"{print $1}')
    if [[ "${#usb_list[@]}" -eq 0 ]]; then
        echo "USB-флешка не найдена в lsblk!" >&2
        exit 1
    elif [[ "${#usb_list[@]}" -gt 1 ]]; then
        echo "Найдено несколько USB-дисков, передай нужный вторым аргументом:" >&2
        lsblk -dpno NAME,TRAN,SIZE,MODEL | awk '$2=="usb"'
        exit 1
    fi
    USB_DEV="${usb_list[0]}"
fi

[[ -b "$USB_DEV" ]] || { echo "Не блочное устройство: $USB_DEV" >&2; exit 1; }
tran="$(lsblk -dno TRAN "$USB_DEV" 2>/dev/null || true)"
[[ "$tran" == "usb" ]] || { echo "ОТМЕНА: $USB_DEV не является USB-диском (TRAN=$tran)!" >&2; exit 1; }

disk_bytes="$(blockdev --getsize64 "$USB_DEV")"
(( disk_bytes > iso_bytes )) || { echo "Флешка меньше образа ($disk_bytes <= $iso_bytes)!" >&2; exit 1; }

echo "Образ: $ISO ($(numfmt --to=iec "$iso_bytes"))"
echo "Цель:  $USB_DEV ($(lsblk -dno SIZE,MODEL "$USB_DEV"))"

# Отмонтируем все разделы флешки
while IFS= read -r part; do
    [[ -n "$part" ]] || continue
    umount -lf "$part" 2>/dev/null || true
done < <(lsblk -lno PATH "$USB_DEV" | tail -n +2)

echo "[1/3] Очистка старой таблицы разделов ($USB_DEV)..."
wipefs -af "$USB_DEV" >/dev/null 2>&1 || true

echo "[2/3] Запись ISO на $USB_DEV..."
dd if="$ISO" of="$USB_DEV" bs=4M status=progress conv=fsync
sync

echo "[3/3] Проверка записанных данных на флешке (сверка байт)..."
partprobe "$USB_DEV" 2>/dev/null || true
cmp -n "$iso_bytes" "$ISO" "$USB_DEV"
sync

echo "ГОТОВО! Флешка $USB_DEV прошита, проверена побайтово и готова к загрузке (UEFI + BIOS)."
