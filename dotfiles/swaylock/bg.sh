#!/usr/bin/env bash
exec mpvpaper \
    -o "no-audio loop hwdec=auto script=/home/chezok/.config/swaylock/clock.lua" \
    "*" \
    "/home/chezok/67/lockscreen_video/lockscreen.mp4"
