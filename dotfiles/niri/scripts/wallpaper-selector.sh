#!/usr/bin/env bash
# Unified wallpaper selector for Niri – Serpantinum Coverflow UI, Images & Optimized 720p30 Video Wallpapers

set -u

export G_MESSAGES_DEBUG=none
export G_MESSAGES_PREFIXED=none

WALLPAPER_DIR="${WALLPAPER_DIR:-$HOME/67}"
CACHE_ROOT="${CACHE_ROOT:-$HOME/.cache/hypr}"
PREVIEW_DIR="${PREVIEW_DIR:-$CACHE_ROOT/wallpaper_previews}"
VIDEO_CACHE_DIR="${VIDEO_CACHE_DIR:-$CACHE_ROOT/video_wallpapers}"
VIDEO_MAP_FILE="${VIDEO_MAP_FILE:-$CACHE_ROOT/video_map.tsv}"
CURRENT_TARGET_FILE="${CURRENT_TARGET_FILE:-$CACHE_ROOT/current_wallpaper_target}"
LOCK_FILE="${LOCK_FILE:-$CACHE_ROOT/wallpaper_selector.lock}"
INDEX_FILE="${INDEX_FILE:-$HOME/.wallpaper_index}"

DISPLAY_NAME="${DISPLAY_NAME:-$(niri msg --json outputs 2>/dev/null | jq -r 'keys[0] // empty' 2>/dev/null || echo 'eDP-1')}"
DISPLAY_NAME="${DISPLAY_NAME:-eDP-1}"
TARGET_RES="${TARGET_RES:-1280x720}"
TARGET_FPS="${TARGET_FPS:-60}"
MAX_JOBS="${MAX_JOBS:-4}"
DONE_FLAG="$PREVIEW_DIR/.done"
PICKER_DIR="$HOME/.config/niri/scripts/wallpaper-picker"
WAL_JSON="$HOME/.cache/wal/colors.json"
WAYBAR_CSS="$HOME/.cache/wal/colors-waybar.css"
HYPR_CONF="$HOME/.config/hypr/hyprland.conf"

MPV_OPT_FLAGS="no-config hwdec=vaapi profile=fast gpu-dumb-mode=yes scale=bilinear dscale=bilinear cscale=bilinear panscan=1.0 no-audio no-sub no-osc no-osd-bar term-status-msg= cache=no demuxer-max-bytes=4MiB demuxer-max-back-bytes=1MiB vd-lavc-threads=1 loop-file=inf"

mkdir -p "$PREVIEW_DIR" "$VIDEO_CACHE_DIR" "$PREVIEW_DIR/colors_markers"

log() { printf '%s\n' "$*"; }
warn() { printf '⚠ %s\n' "$*" >&2; }
err() { printf '❌ %s\n' "$*" >&2; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { err "Missing required command: $1"; exit 1; }
}

is_video_ext() {
  case "${1,,}" in
    mp4|webm|mkv|mov|avi|m4v|flv|wmv|ts|m2ts|mts|ogv|3gp|mpg|mpeg|vob|rmvb|asf) return 0 ;;
    *) return 1 ;;
  esac
}

get_file_list() {
  find "$WALLPAPER_DIR" -type f \( \
    -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o \
    -iname '*.webp' -o -iname '*.gif' -o \
    -iname '*.mp4' -o -iname '*.webm' -o -iname '*.mkv' -o \
    -iname '*.mov' -o -iname '*.avi' -o -iname '*.m4v' -o \
    -iname '*.flv' -o -iname '*.wmv' -o -iname '*.ts' -o \
    -iname '*.m2ts' -o -iname '*.mts' -o -iname '*.ogv' -o \
    -iname '*.3gp' -o -iname '*.mpg' -o -iname '*.mpeg' -o \
    -iname '*.vob' -o -iname '*.rmvb' -o -iname '*.asf' \
  \) | sort
}

video_safe_key() {
  local file="$1"
  local rel="${file#"$WALLPAPER_DIR"/}"
  printf '%s' "${rel//\//__}"
}

cleanup_legacy_wpe() {
  rm -f "$CACHE_ROOT/wpe_map.txt" 2>/dev/null || true
  rm -f "$PREVIEW_DIR"/WPE_*.jpg 2>/dev/null || true
  rm -f "$PREVIEW_DIR/colors_markers"/WPE_* 2>/dev/null || true
  # Remove broken legacy non-jpg video previews (e.g. 000_lockscreen.mp4)
  find "$PREVIEW_DIR" -maxdepth 1 -type f -name '000_*' ! -name '*.jpg' -delete 2>/dev/null || true
}

extract_color_marker() {
  local preview="$1"
  local marker_key="$2"
  local color_dir="$PREVIEW_DIR/colors_markers"
  [[ -f "$preview" ]] || return 0

  local existing
  existing="$(compgen -G "$color_dir/${marker_key}_HEX_*" | head -n 1 || true)"
  if [[ -z "$existing" || "$preview" -nt "$existing" ]]; then
    rm -f "$color_dir/${marker_key}_HEX_"* 2>/dev/null || true
    local hex=""
    if command -v magick >/dev/null 2>&1; then
      hex="$(magick "$preview" -modulate 100,200 -resize "1x1^" -gravity center -extent 1x1 -depth 8 -format "%[hex:p{0,0}]" info:- 2>/dev/null | grep -oE '[0-9A-Fa-f]{6}' | head -n 1 || true)"
    elif command -v convert >/dev/null 2>&1; then
      hex="$(convert "$preview" -modulate 100,200 -resize "1x1^" -gravity center -extent 1x1 -depth 8 -format "%[hex:p{0,0}]" info:- 2>/dev/null | grep -oE '[0-9A-Fa-f]{6}' | head -n 1 || true)"
    fi
    if [[ -n "$hex" ]]; then
      touch "$color_dir/${marker_key}_HEX_${hex}" 2>/dev/null || true
    fi
  fi
}

optimize_video() {
  local src="$1"
  local dst="$2"
  local tmp_dst="${dst}.tmp.mp4"

  local probe w h r_fps fps_val=30
  probe="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height,r_frame_rate -of csv=p=0:s='|' "$src" 2>/dev/null | head -n 1 || true)"
  IFS='|' read -r w h r_fps <<< "$probe"
  w="${w:-0}"
  h="${h:-0}"

  if [[ -n "${r_fps:-}" ]]; then
    fps_val="$(awk -F'/' '{ if ($2+0 > 0) printf "%.2f", $1/$2; else print $1+0 }' <<< "$r_fps" 2>/dev/null || echo 30)"
  fi

  local scale_vf
  if (( w > 0 && h > 0 )); then
    if (( h > w )); then
      if (( h > 720 )); then
        scale_vf="scale=-2:720:flags=lanczos"
      else
        scale_vf="scale=trunc(iw/2)*2:trunc(ih/2)*2"
      fi
    else
      if (( w > 1280 || h > 720 )); then
        scale_vf="scale=1280:720:force_original_aspect_ratio=increase:flags=lanczos,crop=1280:720"
      else
        scale_vf="scale=trunc(iw/2)*2:trunc(ih/2)*2"
      fi
    fi
  else
    scale_vf="scale=1280:720:force_original_aspect_ratio=increase:flags=lanczos,crop=1280:720"
  fi

  local vf="$scale_vf"
  if awk -v f="$fps_val" 'BEGIN { exit !(f > 30.5 || f <= 0) }'; then
    vf="${vf},fps=30"
  fi

  rm -f "$tmp_dst" 2>/dev/null || true
  if nice -n 10 ffmpeg -y -nostdin -loglevel error \
    -i "$src" -map 0:v:0 -an -sn -dn \
    -vf "$vf" \
    -c:v libx264 -pix_fmt yuv420p -profile:v high -level:v 4.0 \
    -refs 2 -g 60 -crf 23 -preset fast -movflags +faststart \
    "$tmp_dst"; then
    mv -f "$tmp_dst" "$dst"
    return 0
  else
    rm -f "$tmp_dst" 2>/dev/null || true
    return 1
  fi
}

create_video_assets() {
  local file="$1"
  local safe_key="$2"
  local opt_video="$VIDEO_CACHE_DIR/${safe_key}.opt.mp4"
  local preview="$PREVIEW_DIR/000_${safe_key}.jpg"
  local preview_base="000_${safe_key}.jpg"

  if [[ ! -f "$opt_video" || "$file" -nt "$opt_video" ]]; then
    log "▶ Optimizing video to 720p<=30fps cache: $(basename "$file")"
    optimize_video "$file" "$opt_video" || return 1
  fi

  if [[ ! -f "$preview" || "$opt_video" -nt "$preview" ]]; then
    if ! ffmpeg -y -nostdin -loglevel error -ss 2 -i "$opt_video" -frames:v 1 -q:v 2 \
      -vf 'scale=-2:720:flags=lanczos' "$preview" 2>/dev/null || [[ ! -s "$preview" ]]; then
      ffmpeg -y -nostdin -loglevel error -ss 0 -i "$opt_video" -frames:v 1 -q:v 2 \
        -vf 'scale=-2:720:flags=lanczos' "$preview" || return 1
    fi
  fi

  extract_color_marker "$preview" "$preview_base"
}

create_image_preview() {
  local file="$1"
  local base preview
  base="$(basename "$file")"
  preview="$PREVIEW_DIR/${base}"

  if [[ ! -f "$preview" || "$file" -nt "$preview" ]]; then
    if command -v magick >/dev/null 2>&1; then
      magick "${file}[0]" -quiet -filter Lanczos -resize x720 -quality 95 "$preview" || return 1
    elif command -v convert >/dev/null 2>&1; then
      convert "${file}[0]" -quiet -filter Lanczos -resize x720 -quality 95 "$preview" || return 1
    fi
  fi

  extract_color_marker "$preview" "$base"
}

generate_previews() {
  exec 9>"$LOCK_FILE"
  flock 9

  cleanup_legacy_wpe
  mapfile -t files < <(get_file_list)

  local map_tmp
  map_tmp="$(mktemp "${VIDEO_MAP_FILE}.tmp.XXXXXX")"

  local videos_to_process=()
  local images_to_process=()
  declare -A active_video_previews=()
  declare -A active_opt_videos=()

  for f in "${files[@]}"; do
    local base ext
    base="$(basename "$f")"
    ext="${base##*.}"
    if is_video_ext "$ext"; then
      local safe_key opt_video prev prev_base
      safe_key="$(video_safe_key "$f")"
      opt_video="$VIDEO_CACHE_DIR/${safe_key}.opt.mp4"
      prev_base="000_${safe_key}.jpg"
      prev="$PREVIEW_DIR/$prev_base"

      active_video_previews["$prev_base"]=1
      active_opt_videos["${safe_key}.opt.mp4"]=1
      printf '%s\t%s\t%s\t%s\n' "$prev_base" "$f" "$opt_video" "$prev" >> "$map_tmp"

      if [[ ! -f "$opt_video" || "$f" -nt "$opt_video" || ! -f "$prev" || "$opt_video" -nt "$prev" ]]; then
        videos_to_process+=("${f}|${safe_key}")
      else
        extract_color_marker "$prev" "$prev_base"
      fi
    else
      local prev="$PREVIEW_DIR/${base}"
      if [[ ! -f "$prev" || "$f" -nt "$prev" ]]; then
        images_to_process+=("$f")
      fi
    fi
  done

  mv -f "$map_tmp" "$VIDEO_MAP_FILE"

  # Prune cached videos & previews whose source videos were removed from WALLPAPER_DIR
  for p in "$PREVIEW_DIR"/000_*.jpg; do
    [[ -e "$p" ]] || continue
    local pbase
    pbase="$(basename "$p")"
    if [[ -z "${active_video_previews[$pbase]+x}" ]]; then
      rm -f "$p" "$PREVIEW_DIR/colors_markers/${pbase}_HEX_"* 2>/dev/null || true
    fi
  done
  for v in "$VIDEO_CACHE_DIR"/*.opt.mp4; do
    [[ -e "$v" ]] || continue
    local vbase
    vbase="$(basename "$v")"
    if [[ -z "${active_opt_videos[$vbase]+x}" ]]; then
      rm -f "$v" 2>/dev/null || true
    fi
  done

  if (( ${#videos_to_process[@]} > 0 )); then
    if command -v notify-send >/dev/null 2>&1; then
      notify-send -a "Wallpapers" -t 4000 "Оптимизация видеообоев" "Конвертация в 720p H.264 (${#videos_to_process[@]} шт.)..." >/dev/null 2>&1 || true
    fi
    for item in "${videos_to_process[@]}"; do
      local vf_file="${item%|*}"
      local vf_key="${item##*|}"
      create_video_assets "$vf_file" "$vf_key" || warn "Failed to optimize video: $vf_file"
    done
  fi

  if (( ${#images_to_process[@]} > 0 )); then
    log "▶ Generating image previews & color markers (${#images_to_process[@]} new/updated)..."
    local running=0
    for f in "${images_to_process[@]}"; do
      create_image_preview "$f" &
      ((running+=1))
      if (( running >= MAX_JOBS )); then
        wait -n || true
        ((running-=1))
      fi
    done
    wait || true
  fi

  touch "$DONE_FLAG"
  flock -u 9
  exec 9>&-
  log "✓ Preview & video cache ready"
}

stop_video_wallpapers() {
  pkill -9 -f 'linux-wallpaperengine' 2>/dev/null || true
  pkill -9 -f 'mpvpaper' 2>/dev/null || true
  sleep 0.15
}

ensure_awww_daemon() {
  local sock="/run/user/${UID:-1000}/${WAYLAND_DISPLAY:-wayland-1}-awww-daemon.sock"
  if [[ ! -S "$sock" ]] || ! pgrep -f 'awww-daemon' >/dev/null 2>&1; then
    pkill -9 -f 'awww-daemon' 2>/dev/null || true
    rm -f "$sock" 2>/dev/null || true
    nohup awww-daemon >/dev/null 2>&1 &
    local i=0
    while [[ ! -S "$sock" && $i -lt 30 ]]; do
      sleep 0.05
      ((i++))
    done
  fi
}

ensure_dbus() {
  if ! dbus-send --session --dest=org.freedesktop.DBus --type=method_call --print-reply /org/freedesktop/DBus org.freedesktop.DBus.ListNames >/dev/null 2>&1; then
    dbus-daemon --session --fork --address="unix:path=/run/user/${UID:-1000}/bus" 2>/dev/null || true
  fi
}

set_image_wallpaper() {
  local image="$1"
  stop_video_wallpapers
  pkill -x swaybg 2>/dev/null || true
  require_cmd awww
  ensure_awww_daemon

  printf '%s\n' "$image" > "$CURRENT_TARGET_FILE"

  local ext="${image##*.}"
  if [[ "${ext,,}" == "gif" ]]; then
    awww img "$image" --transition-type fade --transition-duration 0.4 --transition-fps "$TARGET_FPS"
    log "✓ Animated GIF wallpaper applied: $(basename "$image")"
  else
    awww img "$image" \
      --transition-type grow \
      --transition-pos center \
      --transition-duration 1.2 \
      --transition-fps "$TARGET_FPS" \
      --transition-bezier .4,0,.2,1
    log "✓ Static wallpaper applied with circular wave transition: $(basename "$image")"
  fi
}

set_video_wallpaper() {
  local opt_video="$1"
  local preview_img="$2"

  require_cmd mpvpaper
  stop_video_wallpapers
  pkill -x swaybg 2>/dev/null || true
  pkill -9 -f 'awww-daemon' 2>/dev/null || true

  printf '%s\n' "$opt_video" > "$CURRENT_TARGET_FILE"
  if [[ -f "$preview_img" ]]; then
    ln -sf "$preview_img" "$HOME/.cache/current_wallpaper.jpg"
  fi

  setsid mpvpaper -f -p -a MAX -o "$MPV_OPT_FLAGS" "$DISPLAY_NAME" "$opt_video" >/dev/null 2>&1 &
  sleep 0.2
  log "✓ Optimized 720p VA-API video wallpaper applied: $(basename "$opt_video")"
}

update_niri_colors() {
  [[ -f "$WAL_JSON" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local niri_conf="$HOME/.config/niri/config.kdl"
  [[ -f "$niri_conf" ]] || return 0

  local bg c1 c2
  bg="$(jq -r '.special.background // empty' "$WAL_JSON")"
  c1="$(jq -r '.colors.color2 // empty' "$WAL_JSON")"
  c2="$(jq -r '.colors.color4 // empty' "$WAL_JSON")"

  if [[ -n "$bg" ]]; then
    sed -i -E "s/backdrop-color \"#[0-9a-fA-F]+\"/backdrop-color \"$bg\"/" "$niri_conf"
  fi
  if [[ -n "$c1" && -n "$c2" ]]; then
    sed -i -E "s/active-gradient from=\"#[0-9a-fA-F]+\" to=\"#[0-9a-fA-F]+\"/active-gradient from=\"${c1}ee\" to=\"${c2}ee\"/" "$niri_conf"
  fi

  command -v niri >/dev/null 2>&1 && niri msg action load-config-file >/dev/null 2>&1 || true
}

generate_waybar_css() {
  [[ -f "$WAL_JSON" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  jq -r '
  .colors | {
    background: .color0,
    foreground: .color7,
    color1: .color1,
    color2: .color2,
    color3: .color3,
    color4: .color4,
    color5: .color5,
    color6: .color6,
    color7: .color7
  } | to_entries[] | "@define-color \(.key) \(.value);"
  ' "$WAL_JSON" > "$WAYBAR_CSS"
}

generate_foot_colors() {
  [[ -f "$WAL_JSON" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -c "
import json
with open('$WAL_JSON') as f: data = json.load(f)
c, sp = data['colors'], data['special']
ini = f'''# Generated by pywal for foot
[colors-dark]
alpha=0.40
blur=yes
background={sp['background'].lstrip('#')}
foreground={sp['foreground'].lstrip('#')}
regular0={c['color0'].lstrip('#')}
regular1={c['color1'].lstrip('#')}
regular2={c['color2'].lstrip('#')}
regular3={c['color3'].lstrip('#')}
regular4={c['color4'].lstrip('#')}
regular5={c['color5'].lstrip('#')}
regular6={c['color6'].lstrip('#')}
regular7={c['color7'].lstrip('#')}
bright0={c['color8'].lstrip('#')}
bright1={c['color9'].lstrip('#')}
bright2={c['color10'].lstrip('#')}
bright3={c['color11'].lstrip('#')}
bright4={c['color12'].lstrip('#')}
bright5={c['color13'].lstrip('#')}
bright6={c['color14'].lstrip('#')}
bright7={c['color15'].lstrip('#')}
'''
with open('$HOME/.cache/wal/colors-foot.ini', 'w') as f: f.write(ini)
" 2>/dev/null || true
}

apply_pywal_and_refresh() {
  local file="$1"
  if command -v wal >/dev/null 2>&1 && [[ -f "$file" ]]; then
    wal -i "$file" -t -n -q || warn "wal failed"

    # Immediately trigger live-reload in parallel
    if [[ -x "$HOME/.local/bin/reload-gtk-colors" ]]; then
      "$HOME/.local/bin/reload-gtk-colors" >/dev/null 2>&1 &
    fi

    update_niri_colors
    generate_waybar_css
    generate_foot_colors

    if [[ -x "$HOME/.config/niri/scripts/sync_vibepanel_cava.py" ]]; then
      "$HOME/.config/niri/scripts/sync_vibepanel_cava.py" >/dev/null 2>&1 &
    fi

    # Live-reload colors in open terminals (Foot, etc.) via OSC sequences
    if [[ -f "$HOME/.cache/wal/sequences" ]]; then
      for term in /dev/pts/[0-9]*; do
        [[ -w "$term" ]] && cat "$HOME/.cache/wal/sequences" > "$term" 2>/dev/null || true
      done
    fi

    if command -v matugen >/dev/null 2>&1; then
      matugen -t scheme-content --source-color-index 0 -m dark image "$file" >/dev/null 2>&1 || matugen --source-color-index 0 image "$file" >/dev/null 2>&1
    fi


    if [[ -f "$HOME/.config/illogical-impulse/config.json" ]] && command -v jq >/dev/null 2>&1; then
      jq --arg path "$file" '.background.wallpaperPath = $path' "$HOME/.config/illogical-impulse/config.json" > "$HOME/.config/illogical-impulse/config.json.tmp" && mv "$HOME/.config/illogical-impulse/config.json.tmp" "$HOME/.config/illogical-impulse/config.json"
    fi

    if pgrep waybar >/dev/null 2>&1; then
      pkill waybar || true
      nohup waybar >/dev/null 2>&1 &
    fi

    if pgrep kitty >/dev/null 2>&1; then
      killall -SIGUSR1 kitty 2>/dev/null || true
    fi
  fi
}

choose_wallpaper() {
  local sel_file="/tmp/qs_selected_wallpaper"
  rm -f "$sel_file"

  export WALLPAPER_DIR
  export PREVIEW_DIR
  export QS_CACHE_WALLPAPER_PICKER="$CACHE_ROOT/wallpaper_picker"

  if ! command -v quickshell >/dev/null 2>&1; then
    err "quickshell is required for the preview UI. Please install with: sudo pacman -S quickshell"
    return 1
  fi

  # Launch Serpantinum Quickshell wallpaper picker
  quickshell -p "$PICKER_DIR/Shell.qml" >/dev/null 2>&1 || true

  # Wait up to 0.5s for file flush if needed
  local i=0
  while [[ ! -s "$sel_file" && $i -lt 10 ]]; do
    sleep 0.05
    ((i++))
  done

  if [[ ! -f "$sel_file" ]]; then
    return 2 # Cancelled by user (Esc or backdrop click)
  fi

  local selected
  selected="$(head -n 1 "$sel_file" 2>/dev/null | tr -d '\r\n')"
  rm -f "$sel_file"

  if [[ -n "$selected" ]]; then
    printf '%s\n' "$selected"
    return 0
  fi

  err "No wallpaper selected"
  return 1
}

main() {
  require_cmd ffmpeg
  require_cmd ffprobe

  generate_previews
  if [[ "${1:-}" == "--sync-only" ]]; then
    return 0
  fi

  local selected
  selected="$(choose_wallpaper)" || {
    code=$?
    [[ $code -eq 2 ]] && exit 0
    exit "$code"
  }

  if [[ "$selected" =~ ^VIDEO:(.*) ]]; then
    local video_thumb="${BASH_REMATCH[1]}"
    local opt_video="" prev_img=""
    if [[ -f "$VIDEO_MAP_FILE" ]]; then
      local map_line
      map_line="$(awk -F'\t' -v k="$video_thumb" '$1 == k { print $3 "\t" $4; exit }' "$VIDEO_MAP_FILE")"
      IFS=$'\t' read -r opt_video prev_img <<< "$map_line"
    fi
    if [[ -n "$opt_video" && -f "$opt_video" ]]; then
      set_video_wallpaper "$opt_video" "$prev_img"
      apply_pywal_and_refresh "$prev_img"
      log "🎉 Done: $(basename "$opt_video")"
      exit 0
    fi
    err "Cached video missing for: $video_thumb"
    exit 1
  fi

  [[ -f "$selected" ]] || { err "Selected file missing: $selected"; exit 1; }

  local file_ext="${selected##*.}"
  if is_video_ext "$file_ext"; then
    local safe_key opt_video prev_img
    safe_key="$(video_safe_key "$selected")"
    opt_video="$VIDEO_CACHE_DIR/${safe_key}.opt.mp4"
    prev_img="$PREVIEW_DIR/000_${safe_key}.jpg"
    if [[ ! -f "$opt_video" || ! -f "$prev_img" ]]; then
      create_video_assets "$selected" "$safe_key" || exit 1
    fi
    set_video_wallpaper "$opt_video" "$prev_img"
    apply_pywal_and_refresh "$prev_img"
  else
    case "${file_ext,,}" in
      jpg|jpeg|png|webp|gif)
        set_image_wallpaper "$selected"
        apply_pywal_and_refresh "$selected"
        ;;
      *)
        err "Unsupported type: $file_ext"
        exit 1
        ;;
    esac
  fi

  log "🎉 Done: $(basename "$selected")"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
