# CachyOS / Niri Universal Replicator — chezok

Универсальный установщик-репликатор, разворачивающий точную копию живой системы **Arch Linux / CachyOS + Niri** на любое железо (современное и старое, UEFI и Legacy BIOS, AMD / Intel / NVIDIA / VM) в один автономный заход.

## Основные возможности

- **Опрос один раз в начале** (диск с защитой от флешки Live ISO, пароли, пользователь, опции) → дальше полностью автономная установка до `reboot`.
- **Динамический детект железа (`probe_hardware`)**:
  - CPU & микрокод (`intel-ucode` / `amd-ucode`), автоматический выбор ветки **CachyOS `x86-64-v3`** (если поддерживается AVX2 + v3) или **baseline `x86-64`** для старых процессоров.
  - GPU & возможности (`amd`, `intel_modern`, `intel_legacy` / Ivy Bridge, `nvidia_open`, `nvidia_legacy` / nouveau, `vm`): автоматически настраивает драйверы, `environment.d`, переменные Niri, отключает `blur` / `VRR` / `VA-API` и `weston`-greeter на слабом/несовместимом железе.
  - Монитор & масштаб: определяет подключённый DRM-порт, разрешение, вычисляет `scale`, обновляет `niri/config.kdl`, ширину `cavaunderbar`, центр `swaylock` и масштаб темы SDDM.
  - Автоопределение Bluetooth, батареи, AVX2 для `faster-whisper`.
- **UEFI и Legacy BIOS**:
  - UEFI: GPT (`1G FAT32 /boot/efi` + `XFS /`), `grub-install --removable` (`BOOTX64.EFI` + NVRAM).
  - Legacy BIOS: GPT + `2M ef02` + `1G ext4 /boot` + `XFS /`, `grub-install i386-pc`.
  - Безопасный откат GRUB-темы Asuka + резервный пункт загрузки `Safe Graphics / nomodeset`.
- **Встроенная диагностика и отчёт для DeepSeek**:
  - На любом сбое сохраняет подробный отчёт `/root/chezok-install-report.txt` (`/var/log/chezok-install-report.txt`) и выводит на экран готовый блок для отправки нейросети.

## Использование

### 1. Установка с Arch / CachyOS Live ISO
```bash
curl -L https://raw.githubusercontent.com/CHEZ0K/dotfiles/main/install-arch.sh -o install-arch.sh
bash install-arch.sh
```

Автоматический режим:
```bash
AUTORUN=1 TARGET_DISK=/dev/nvme0n1 ROOT_PASS=root USER_PASS=chezok bash install-arch.sh
```

### 2. Передеплой и адаптация дотфайлов на уже установленной системе
```bash
sudo bash ~/dotfiles/install-arch.sh --apply-dotfiles
```
