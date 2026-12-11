#!/bin/bash
set -e

THEME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST_DIR="/boot/grub/themes/asuka"

# Проверка поддержки графического gfxterm (InsydeH2O BIOS до 2015 года / Lenovo 78CN* дают чёрный экран в gfxterm)
check_grub_gfx_support() {
    local vendor ver year
    vendor=$(cat /sys/class/dmi/id/bios_vendor 2>/dev/null || true)
    ver=$(cat /sys/class/dmi/id/bios_version 2>/dev/null || true)
    year=$(cat /sys/class/dmi/id/bios_date 2>/dev/null | awk -F/ '{print $NF}')
    if [[ "$ver" == 78CN* ]] || { [[ "$vendor" == *"Insyde"* || "$vendor" == *"LENOVO"* ]] && [[ "$year" =~ ^[0-9]{4}$ && "$year" -lt 2015 ]]; }; then
        return 1
    fi
    return 0
}

detect_resolution() {
    local res="${1:-}"
    if [[ -z "$res" && -r /sys/class/graphics/fb0/virtual_size ]]; then
        res=$(tr ',' 'x' < /sys/class/graphics/fb0/virtual_size 2>/dev/null || true)
    fi
    if [[ -z "$res" && -n "${DISPLAY:-}" ]] && command -v xrandr &>/dev/null; then
        res=$(xrandr 2>/dev/null | awk '/\*/{print $1; exit}')
    fi
    [[ "$res" =~ ^[0-9]+x[0-9]+$ ]] || res="1920x1080"
    echo "$res"
}

if [[ "${1:-}" != "--force" ]] && ! check_grub_gfx_support; then
    echo "[WARN] Обнаружен старый InsydeH2O UEFI с известным багом gfxterm (чёрный экран)."
    echo "[WARN] Включаю безопасный текстовый GRUB (console). Для принудительной установки темы запусти с --force."
    sudo sed -i -E \
        -e 's|^#?GRUB_TERMINAL_OUTPUT=.*|GRUB_TERMINAL_OUTPUT=console|' \
        -e 's|^GRUB_THEME=|#GRUB_THEME=|' \
        /etc/default/grub
    sudo grub-mkconfig -o /boot/grub/grub.cfg
    exit 0
fi

RES=$(detect_resolution "${1:-}")
[[ "$RES" == "--force" ]] && RES=$(detect_resolution "")
echo "[1/4] Разрешение для темы Asuka: ${RES}"

echo "[2/4] Копирую тему Asuka в $DEST_DIR..."
sudo mkdir -p "$DEST_DIR" /boot/grub/fonts
sudo cp -r "$THEME_DIR"/* "$DEST_DIR/"
sudo rm -f "$DEST_DIR/install-asuka.sh"
if [[ -f "$DEST_DIR/icons/archlinux.png" && ! -f "$DEST_DIR/icons/cachyos.png" ]]; then
    sudo cp "$DEST_DIR/icons/archlinux.png" "$DEST_DIR/icons/cachyos.png"
fi

echo "[3/4] Динамическое масштабирование PNG (PNG24/PNG32) и theme.txt под ${RES}..."
sudo python3 - "$DEST_DIR" "$RES" <<'PY'
import os, sys, subprocess

dst = sys.argv[1]
w, h = map(int, sys.argv[2].split("x"))
scale = min(w / 1920.0, h / 1080.0)

def has_magick():
    return subprocess.run(["which", "magick"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

if has_magick():
    bg = os.path.join(dst, "background.png")
    if os.path.exists(bg):
        subprocess.run(["magick", bg, "-resize", f"{w}x{h}^", "-gravity", "center", "-extent", f"{w}x{h}", "-alpha", "off", f"PNG24:{bg}"], check=False)

    logo_w, logo_h = max(200, round(800 * scale)), max(80, round(314 * scale))
    info_w, info_h = max(160, round(480 * scale)), max(16, round(42 * scale))
    sel_h = max(20, round(36 * scale))

    for name, tw, th in (("logo.png", logo_w, logo_h), ("info.png", info_w, info_h)):
        p = os.path.join(dst, name)
        if os.path.exists(p):
            subprocess.run(["magick", p, "-resize", f"{tw}x{th}!", f"PNG32:{p}"], check=False)

    for s in ("select_c.png", "select_e.png", "select_w.png"):
        sp = os.path.join(dst, s)
        if os.path.exists(sp):
            subprocess.run(["magick", sp, "-resize", f"x{sel_h}", f"PNG32:{sp}"], check=False)
else:
    logo_w, logo_h = max(200, round(800 * scale)), max(80, round(314 * scale))
    info_w, info_h = max(160, round(480 * scale)), max(16, round(42 * scale))
    sel_h = max(20, round(36 * scale))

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

echo "[4/4] Настраиваю /etc/default/grub и пересобираю grub.cfg..."
[[ -f /usr/share/grub/unicode.pf2 ]] && sudo cp /usr/share/grub/unicode.pf2 /boot/grub/fonts/unicode.pf2
for esp_fonts in /boot/efi/EFI/BOOT/fonts /boot/efi/EFI/GRUB/fonts /boot/efi/grub/fonts; do
    if [[ -d "$(dirname "$esp_fonts")" ]]; then
        sudo mkdir -p "$esp_fonts"
        [[ -f /boot/grub/fonts/unicode.pf2 ]] && sudo cp /boot/grub/fonts/unicode.pf2 "$esp_fonts/unicode.pf2" 2>/dev/null || true
        sudo cp -a "$DEST_DIR"/*.pf2 "$esp_fonts/" 2>/dev/null || true
    fi
done

sudo sed -i -E \
    -e "s|^#?GRUB_PRELOAD_MODULES=.*|GRUB_PRELOAD_MODULES=\"part_gpt part_msdos\"|" \
    -e "s|^#?GRUB_TERMINAL_OUTPUT=.*|GRUB_TERMINAL_OUTPUT=gfxterm|" \
    -e "s|^#?GRUB_GFXMODE=.*|GRUB_GFXMODE=\"${RES}x32,${RES},auto\"|" \
    -e "s|^#?GRUB_GFXPAYLOAD_LINUX=.*|GRUB_GFXPAYLOAD_LINUX=keep|" \
    -e "s|^#?GRUB_THEME=.*|GRUB_THEME=\"$DEST_DIR/theme.txt\"|" \
    /etc/default/grub

grep -q "^GRUB_THEME=" /etc/default/grub || echo "GRUB_THEME=\"$DEST_DIR/theme.txt\"" | sudo tee -a /etc/default/grub >/dev/null
grep -q "^GRUB_TERMINAL_OUTPUT=" /etc/default/grub || echo "GRUB_TERMINAL_OUTPUT=gfxterm" | sudo tee -a /etc/default/grub >/dev/null

sudo grub-mkconfig -o /boot/grub/grub.cfg
echo "Готово! Тема Asuka настроена под ${RES}."
