#!/usr/bin/env bash
# Restore active wallpaper on startup:
# If static: launch awww/swaybg and ensure video daemons are NOT running.
# If video: launch mpvpaper with ultra-light 720p VA-API settings.

TARGET_FILE="$HOME/.cache/hypr/current_wallpaper_target"
WAL_FILE="$HOME/.cache/wal/wal"
DEFAULT_WALL="$HOME/67/. 74.jpg"

MPV_OPT_FLAGS="no-config hwdec=vaapi profile=fast gpu-dumb-mode=yes scale=bilinear dscale=bilinear cscale=bilinear panscan=1.0 no-audio no-sub no-osc no-osd-bar term-status-msg= cache=no demuxer-max-bytes=4MiB demuxer-max-back-bytes=1MiB vd-lavc-threads=1 loop-file=inf"

wall="$DEFAULT_WALL"
if [[ -f "$TARGET_FILE" ]] && [[ -s "$TARGET_FILE" ]]; then
    candidate="$(cat "$TARGET_FILE" 2>/dev/null | tr -d '\r\n')"
    [[ -f "$candidate" ]] && wall="$candidate"
elif [[ -f "$WAL_FILE" ]] && [[ -s "$WAL_FILE" ]]; then
    candidate="$(cat "$WAL_FILE" 2>/dev/null | tr -d '\r\n')"
    [[ -f "$candidate" ]] && wall="$candidate"
fi

ext="${wall##*.}"
ext="${ext,,}"

case "$ext" in
    gif)
        pkill -x swaybg 2>/dev/null || true
        pkill -9 -f mpvpaper 2>/dev/null || true
        pkill -9 -f linux-wallpaperengine 2>/dev/null || true
        if ! pgrep -x awww-daemon >/dev/null 2>&1; then
            awww-daemon >/dev/null 2>&1 &
            sleep 0.2
        fi
        awww img "$wall" >/dev/null 2>&1 &
        ;;
    mp4|webm|mkv|mov|avi|m4v|flv|wmv|ts|m2ts|mts|ogv|3gp|mpg|mpeg|vob|rmvb|asf)
        pkill -x swaybg 2>/dev/null || true
        pkill -9 -f awww-daemon 2>/dev/null || true
        pkill -9 -f linux-wallpaperengine 2>/dev/null || true
        pkill -9 -f mpvpaper 2>/dev/null || true
        if command -v mpvpaper >/dev/null 2>&1; then
            DISPLAY_NAME="$(niri msg --json outputs 2>/dev/null | jq -r 'keys[0] // empty' 2>/dev/null || echo 'eDP-1')"
            DISPLAY_NAME="${DISPLAY_NAME:-eDP-1}"
            setsid mpvpaper -f -p -a MAX -o "$MPV_OPT_FLAGS" "$DISPLAY_NAME" "$wall" >/dev/null 2>&1 &
        fi
        ;;
    *)
        pkill -9 -f mpvpaper 2>/dev/null || true
        pkill -9 -f linux-wallpaperengine 2>/dev/null || true
        if command -v awww >/dev/null 2>&1; then
            pkill -x swaybg 2>/dev/null || true
            if ! pgrep -x awww-daemon >/dev/null 2>&1; then
                awww-daemon >/dev/null 2>&1 &
                sleep 0.3
            fi
            awww img "$wall" --transition-type fade --transition-duration 0.5 >/dev/null 2>&1 &
        elif command -v swaybg >/dev/null 2>&1; then
            pkill -9 -f awww-daemon 2>/dev/null || true
            pkill -x swaybg 2>/dev/null || true
            swaybg -i "$wall" -m fill >/dev/null 2>&1 &
        elif [[ -x "$HOME/.local/bin/swaybg" ]]; then
            pkill -9 -f awww-daemon 2>/dev/null || true
            pkill -x swaybg 2>/dev/null || true
            "$HOME/.local/bin/swaybg" -i "$wall" -m fill >/dev/null 2>&1 &
        fi
        ;;
esac
