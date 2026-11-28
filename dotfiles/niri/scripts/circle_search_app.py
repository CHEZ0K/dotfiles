#!/home/chezok/.local/share/circle-search-venv/bin/python3
"""
Google Lens Circle-to-Search Overlay for Niri / Wayland (GTK4 + Gtk4LayerShell)
- Overlaps grim screenshot capture (`grim -l 0`) with module imports for fast Win+S startup
- Preloads libgtk4-layer-shell for native Wayland OVERLAY + crisp 1:1 HiDPI rendering
- Bottom pill dock: circular Senko icon (full-screen Lens search), "Задайте вопрос" + Voice Search
  (faster-whisper tiny int8 + PipeWire VAD), Music recognition (Shazam), Translate (文A)
- Split Lens pipeline: shows OCR word selection ASAP (~400ms earlier) while rendering translation
  overlay via direct RGBA Gdk.MemoryTexture in parallel
- Parallel Chrome `--app` launcher via local redirect server to cut window open latency in half
- Region draw crops exact physical pixels locally so Google Lens searches ONLY the circled zone
"""

import os
import sys
import signal
import tempfile
import subprocess

PID_FILE = "/tmp/circle_search_app.pid"


def toggle_existing_instance():
    if not os.path.exists(PID_FILE):
        return False
    try:
        with open(PID_FILE, "r") as f:
            old_pid = int(f.read().strip())
        if old_pid != os.getpid():
            os.kill(old_pid, signal.SIGTERM)
            return True
    except (ValueError, ProcessLookupError, OSError):
        pass
    return False


if __name__ == "__main__" and toggle_existing_instance():
    sys.exit(0)

# Grab uncompressed PNG immediately BEFORE heavy GTK/PIL imports so screen capture takes ~44ms overlapped
_EARLY_SCREENSHOT_PATH = None
_EARLY_GRIM_PROC = None
if __name__ == "__main__":
    with open(PID_FILE, "w") as _f:
        _f.write(str(os.getpid()))
    _EARLY_SCREENSHOT_PATH = tempfile.NamedTemporaryFile(
        prefix="cts_screen_", suffix=".png", delete=False
    ).name
    _EARLY_GRIM_PROC = subprocess.Popen(
        ["grim", "-l", "0", _EARLY_SCREENSHOT_PATH],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

import ctypes
# Must load gtk4-layer-shell before libwayland-client via gi
ctypes.CDLL("/usr/lib/libgtk4-layer-shell.so", mode=ctypes.RTLD_GLOBAL)

import json
import math
import time
import shutil
import asyncio
import threading
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
gi.require_version("GdkPixbuf", "2.0")
gi.require_version("Gsk", "4.0")
gi.require_version("Graphene", "1.0")
gi.require_version("Gtk4LayerShell", "1.0")
gi.require_version("GLibUnix", "2.0")
from gi.repository import Gtk, Gdk, GdkPixbuf, Gsk, Gio, GLib, GLibUnix, Graphene, Gtk4LayerShell
import cairo
import numpy as np
from PIL import Image

SCRIPT_DIR = Path(__file__).resolve().parent
SENKO_BADGE_PATH = SCRIPT_DIR / "senko_badge.png"
FONT_PATH = "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf"
CHROME_PROFILE_DIR = Path.home() / ".local/share/circle-search-chrome"
MUSIC_CAPTURE_SECONDS = 5.5

_WHISPER_MODEL = None
_WHISPER_LOCK = threading.Lock()
_CHROME_PROFILE_READY = False

SVG_GOOGLE_G = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48">
  <defs>
    <clipPath id="g-clip">
      <path d="M46.5 24.5c0-1.6-.14-3.15-.41-4.63H24v8.76h12.64c-.54 2.93-2.2 5.42-4.68 7.08v5.88h7.58c4.43-4.08 6.96-10.1 6.96-17.09z"/>
      <path d="M24 47.5c6.32 0 11.63-2.1 15.54-5.68l-7.58-5.88c-2.1 1.41-4.79 2.25-7.96 2.25-6.11 0-11.29-4.13-13.14-9.68H3.03v6.07C6.91 42.29 14.84 47.5 24 47.5z"/>
      <path d="M10.86 28.51a14.4 14.4 0 0 1 0-9.02v-6.07H3.03a23.5 23.5 0 0 0 0 21.16l7.83-6.07z"/>
      <path d="M24 9.81c3.44 0 6.53 1.18 8.96 3.5l6.72-6.72C35.62 2.81 30.31.5 24 .5 14.84.5 6.91 5.71 3.03 13.42l7.83 6.07C12.71 13.94 17.89 9.81 24 9.81z"/>
    </clipPath>
    <linearGradient id="g-grad-left" x1="24" y1="1" x2="10" y2="28" gradientUnits="userSpaceOnUse">
      <stop offset="0" stop-color="#EA4335"/>
      <stop offset="0.55" stop-color="#FBBC05"/>
      <stop offset="1" stop-color="#34A853"/>
    </linearGradient>
    <linearGradient id="g-grad-bot" x1="10" y1="36" x2="44" y2="24" gradientUnits="userSpaceOnUse">
      <stop offset="0" stop-color="#34A853"/>
      <stop offset="0.55" stop-color="#4285F4"/>
      <stop offset="1" stop-color="#4285F4"/>
    </linearGradient>
  </defs>
  <g clip-path="url(#g-clip)">
    <path d="M0 0h48v48H0z" fill="#4285F4"/>
    <path d="M24 9.81c3.44 0 6.53 1.18 8.96 3.5l6.72-6.72C35.62 2.81 30.31.5 24 .5 14.84.5 6.91 5.71 3.03 13.42l7.83 6.07C12.71 13.94 17.89 9.81 24 9.81z" fill="#EA4335"/>
    <ellipse cx="8" cy="24" rx="16" ry="16" fill="url(#g-grad-left)" opacity="0.92"/>
    <ellipse cx="24" cy="44" rx="22" ry="14" fill="url(#g-grad-bot)" opacity="0.95"/>
  </g>
</svg>"""

SVG_MIC_TEMPLATE = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="{color}">
  <path d="M12 14c1.66 0 3-1.34 3-3V5c0-1.66-1.34-3-3-3S9 3.34 9 5v6c0 1.66 1.34 3 3 3zm5.91-3c-.49 0-.9.36-.98.85C16.52 14.2 14.47 16 12 16s-4.52-1.8-4.93-4.15c-.08-.49-.49-.85-.98-.85-.61 0-1.09.54-1 1.14.49 3 2.89 5.35 5.91 5.78V20c0 .55.45 1 1 1s1-.45 1-1v-2.08c3.02-.43 5.42-2.78 5.91-5.78.1-.6-.39-1.14-1-1.14z"/>
</svg>"""

SVG_MUSIC_TEMPLATE = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="{color}">
  <path d="M12 3v10.55c-.59-.34-1.27-.55-2-.55-2.21 0-4 1.79-4 4s1.79 4 4 4 4-1.79 4-4V7h4V3h-6z"/>
</svg>"""

SVG_TRANS_TEMPLATE = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="{color}">
  <path d="M12.87 15.07l-2.54-2.51.03-.03c1.74-1.94 2.98-4.17 3.71-6.53H17V4h-7V2H8v2H1v1.99h11.17C11.5 7.92 10.44 9.75 9 11.35 8.07 10.32 7.3 9.19 6.69 8h-2c.73 1.63 1.73 3.17 2.98 4.56l-5.09 5.02L4 19l5-5 3.11 3.11.76-2.04zM18.5 10h-2L12 22h2l1.12-3h4.75L21 22h2l-4.5-12zm-2.62 7l1.62-4.33L19.12 17h-3.24z"/>
</svg>"""

CSS_STYLES = """
window,
window.transparent-layer-win,
window.transparent-layer-win.background,
window.transparent-layer-win.csd {
    background: none;
    background-color: transparent;
    background-image: none;
    border: none;
    box-shadow: none;
    outline: none;
}

.outer-wrap {
    background: transparent;
    padding: 12px;
}

.google-dock {
    background-color: rgba(0, 0, 0, 0.96);
    border-radius: 999px;
    padding: 6px;
    box-shadow: 0 4px 14px rgba(0, 0, 0, 0.45);
}

.search-bar-pill {
    background-color: #212225;
    border-radius: 999px;
    border: 1px solid transparent;
    min-height: 44px;
    padding: 0 8px 0 9px;
    transition: border-color 150ms ease, background-color 150ms ease;
}

.search-bar-pill-listening {
    border: 1px solid rgba(138, 180, 248, 0.65);
    background-color: #242934;
}

.senko-badge-btn {
    background: transparent;
    border-radius: 999px;
    min-width: 34px;
    min-height: 34px;
    padding: 0;
    border: none;
    box-shadow: none;
    transition: background-color 150ms ease;
}

.senko-badge-btn:hover {
    background-color: rgba(255, 255, 255, 0.10);
}

entry.google-search-entry {
    background: transparent;
    background-color: transparent;
    border: none;
    box-shadow: none;
    outline: none;
    color: #e8eaed;
    caret-color: #8ab4f8;
    font-size: 15px;
    font-weight: 400;
    min-height: 0;
    min-width: 245px;
    padding: 0 6px;
}

entry.google-search-entry:focus-within {
    background: transparent;
    border: none;
    box-shadow: none;
    outline: none;
}

entry.google-search-entry > text > placeholder {
    color: #9aa0a6;
    opacity: 1;
}

.bar-icon-btn {
    background: transparent;
    border-radius: 999px;
    min-width: 36px;
    min-height: 36px;
    padding: 0;
    border: none;
    box-shadow: none;
    transition: background-color 150ms ease;
}

.bar-icon-btn:hover {
    background-color: rgba(255, 255, 255, 0.10);
}

.bar-icon-btn-listening {
    background-color: #8ab4f8;
}

.bar-icon-btn-listening:hover {
    background-color: #aecbfa;
}

.circle-action-btn {
    background-color: #212225;
    border-radius: 999px;
    min-width: 46px;
    min-height: 46px;
    padding: 0;
    border: none;
    box-shadow: none;
    transition: background-color 150ms ease;
}

.circle-action-btn:hover {
    background-color: #303136;
}

.circle-action-btn-pending {
    background-color: #354764;
}

.circle-action-btn-active {
    background-color: #8ab4f8;
}

.circle-action-btn-active:hover {
    background-color: #aecbfa;
}

.music-pill {
    background-color: #212225;
    border-radius: 999px;
    min-height: 46px;
    padding: 0 8px 0 10px;
}

.music-badge {
    background-color: rgba(138, 180, 248, 0.16);
    border-radius: 999px;
    min-width: 32px;
    min-height: 32px;
}

.music-status-label {
    color: #e8eaed;
    font-size: 14px;
    font-weight: 500;
    min-width: 240px;
    padding: 0 6px;
}

.close-mini-btn {
    background: transparent;
    color: rgba(232, 234, 237, 0.72);
    border-radius: 999px;
    min-width: 34px;
    min-height: 34px;
    padding: 0;
    font-size: 13px;
    font-weight: bold;
    border: none;
    box-shadow: none;
    transition: all 150ms ease;
}

.close-mini-btn:hover {
    background-color: rgba(255, 255, 255, 0.12);
    color: #ffffff;
}

.context-pill {
    background-color: rgba(26, 27, 38, 0.96);
    border-radius: 20px;
    border: 1px solid rgba(138, 180, 248, 0.48);
    padding: 2px 4px;
    box-shadow: 0 6px 20px rgba(0, 0, 0, 0.55);
}

.context-search-btn {
    background: transparent;
    color: #f0f4f8;
    border-radius: 16px;
    padding: 5px 14px;
    font-size: 13px;
    font-weight: 600;
    border: none;
    box-shadow: none;
}

.context-search-btn:hover {
    background-color: #8ab4f8;
    color: #11111b;
}
"""


def svg_to_texture(svg_str, render_size=48):
    loader = GdkPixbuf.PixbufLoader.new_with_type("svg")
    loader.set_size(render_size, render_size)
    loader.write(svg_str.encode("utf-8"))
    loader.close()
    pb = loader.get_pixbuf()
    fmt = Gdk.MemoryFormat.R8G8B8A8 if pb.get_has_alpha() else Gdk.MemoryFormat.R8G8B8
    return Gdk.MemoryTexture.new(
        pb.get_width(),
        pb.get_height(),
        fmt,
        GLib.Bytes.new(pb.get_pixels()),
        pb.get_rowstride(),
    )


def make_svg_image(svg_str, pixel_size=22, render_size=48):
    img = Gtk.Image.new_from_paintable(svg_to_texture(svg_str, render_size=render_size))
    img.set_pixel_size(pixel_size)
    return img


def pil_rgba_to_texture(pil_img):
    rgba = pil_img.convert("RGBA") if pil_img.mode != "RGBA" else pil_img
    return Gdk.MemoryTexture.new(
        rgba.width,
        rgba.height,
        Gdk.MemoryFormat.R8G8B8A8,
        GLib.Bytes.new(rgba.tobytes()),
        rgba.width * 4,
    )


def load_badge_image(pixel_size=30):
    if SENKO_BADGE_PATH.exists():
        tex = Gdk.Texture.new_from_filename(str(SENKO_BADGE_PATH))
        img = Gtk.Image.new_from_paintable(tex)
        img.set_pixel_size(pixel_size)
        return img
    return make_svg_image(SVG_GOOGLE_G, pixel_size=22)


def notify_user(title, body, icon="dialog-information"):
    subprocess.Popen(
        ["notify-send", "-t", "3000", "-i", icon, title, body],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def rounded_rect(cr, x, y, w, h, r):
    r = min(r, w / 2.0, h / 2.0)
    if r <= 0:
        cr.rectangle(x, y, w, h)
        return
    cr.new_sub_path()
    cr.arc(x + w - r, y + r, r, -math.pi / 2.0, 0.0)
    cr.arc(x + w - r, y + h - r, r, 0.0, math.pi / 2.0)
    cr.arc(x + r, y + h - r, r, math.pi / 2.0, math.pi)
    cr.arc(x + r, y + r, r, math.pi, 3.0 * math.pi / 2.0)
    cr.close_path()


def slice_utf16(text, start, end):
    u16 = text.encode("utf-16-le")
    return u16[start * 2 : end * 2].decode("utf-16-le", errors="ignore")


def geom_to_logical(geom, screen_w, screen_h):
    cx = float(geom["center_x"]) * screen_w
    cy = float(geom["center_y"]) * screen_h
    w = max(2.0, float(geom["width"]) * screen_w)
    h = max(2.0, float(geom["height"]) * screen_h)
    return (cx - w * 0.5, cy - h * 0.5, w, h)


def parse_lens_ocr(detailed_blocks, translation_render_data, screen_w, screen_h):
    """Convert Google Lens detailed_blocks + translation_render_data into selectable word/line models."""
    orig_words = []
    orig_lines = []

    for block in detailed_blocks or []:
        for line in block.get("lines", []):
            l_geom = line.get("geometry")
            if not l_geom:
                continue
            lx, ly, lw, lh = geom_to_logical(l_geom, screen_w, screen_h)
            line_idx = len(orig_lines)
            line_words = []

            for w in line.get("words", []):
                txt = (w.get("text") or "").strip()
                w_geom = w.get("geometry")
                if not txt or not w_geom:
                    continue
                wx, wy, ww, wh = geom_to_logical(w_geom, screen_w, screen_h)
                word_obj = {
                    "idx": len(orig_words),
                    "line_idx": line_idx,
                    "text": txt,
                    "sep": w.get("separator", " "),
                    "x": wx,
                    "y": wy,
                    "w": ww,
                    "h": wh,
                }
                orig_words.append(word_obj)
                line_words.append(word_obj)

            if line_words:
                orig_lines.append({
                    "line_idx": line_idx,
                    "x": lx,
                    "y": ly,
                    "w": lw,
                    "h": lh,
                    "text": (line.get("text") or "").strip(),
                    "words": line_words,
                })

    tr_words = []
    tr_lines = []
    translated_regions = []

    for block in translation_render_data or []:
        full_tr = block.get("translation") or ""
        src_lang = block.get("source_language") or ""
        if not full_tr or src_lang == "ru":
            continue
        for line in block.get("lines", []):
            l_geom = line.get("geometry")
            if not l_geom:
                continue
            lx, ly, lw, lh = geom_to_logical(l_geom, screen_w, screen_h)
            translated_regions.append((lx, ly, lx + lw, ly + lh))
            start, end = line.get("range", (0, 0))
            line_tr = slice_utf16(full_tr, start, end).strip()
            if not line_tr:
                continue

            line_idx = len(tr_lines)
            word_spans = line.get("words") or []
            line_words = []
            if word_spans:
                pieces = [slice_utf16(full_tr, ws, we).strip() for ws, we in word_spans]
                pieces = [p for p in pieces if p]
                total_chars = sum(len(p) for p in pieces) or 1
                cur_x = lx
                for p in pieces:
                    pw = lw * (len(p) / float(total_chars))
                    word_obj = {
                        "idx": len(tr_words),
                        "line_idx": line_idx,
                        "text": p,
                        "sep": " ",
                        "x": cur_x,
                        "y": ly,
                        "w": max(4.0, pw),
                        "h": lh,
                    }
                    tr_words.append(word_obj)
                    line_words.append(word_obj)
                    cur_x += pw
            else:
                word_obj = {
                    "idx": len(tr_words),
                    "line_idx": line_idx,
                    "text": line_tr,
                    "sep": " ",
                    "x": lx,
                    "y": ly,
                    "w": lw,
                    "h": lh,
                }
                tr_words.append(word_obj)
                line_words.append(word_obj)

            tr_lines.append({
                "line_idx": line_idx,
                "x": lx,
                "y": ly,
                "w": lw,
                "h": lh,
                "text": line_tr,
                "words": line_words,
            })

    for ol in orig_lines:
        ocx = ol["x"] + ol["w"] * 0.5
        ocy = ol["y"] + ol["h"] * 0.5
        covered = any(rx1 <= ocx <= rx2 and ry1 <= ocy <= ry2 for rx1, ry1, rx2, ry2 in translated_regions)
        if not covered:
            line_idx = len(tr_lines)
            copied_words = []
            for ow in ol["words"]:
                w_copy = dict(ow)
                w_copy["idx"] = len(tr_words)
                w_copy["line_idx"] = line_idx
                tr_words.append(w_copy)
                copied_words.append(w_copy)
            tr_lines.append({
                "line_idx": line_idx,
                "x": ol["x"],
                "y": ol["y"],
                "w": ol["w"],
                "h": ol["h"],
                "text": ol["text"],
                "words": copied_words,
            })

    return orig_words, orig_lines, tr_words, tr_lines


def ensure_clean_chrome_profile():
    """Ensure an isolated Chrome profile without unsupported flags or auto-translate popups."""
    global _CHROME_PROFILE_READY
    if _CHROME_PROFILE_READY:
        return
    default_dir = CHROME_PROFILE_DIR / "Default"
    default_dir.mkdir(parents=True, exist_ok=True)
    prefs_path = default_dir / "Preferences"

    prefs = {}
    if prefs_path.exists():
        try:
            prefs = json.loads(prefs_path.read_text(encoding="utf-8"))
        except Exception:
            prefs = {}

    prefs["intl"] = {
        "accept_languages": "ru-RU,ru,en-US,en",
        "selected_languages": "ru-RU,ru,en-US,en",
    }
    prefs["translate"] = {"enabled": False}
    prefs["translate_blocked_languages"] = ["ru", "en"]
    prefs.setdefault("browser", {})["has_seen_welcome_page"] = True
    prefs_path.write_text(json.dumps(prefs, ensure_ascii=False), encoding="utf-8")

    # Seed cookies once from main Chrome profile if present
    dst_cookies = default_dir / "Cookies"
    src_cookies = Path.home() / ".config/google-chrome/Default/Cookies"
    if not dst_cookies.exists() and src_cookies.exists():
        try:
            shutil.copy2(src_cookies, dst_cookies)
        except OSError:
            pass
    _CHROME_PROFILE_READY = True


def _chrome_app_cmd(url):
    return [
        "google-chrome-stable",
        f"--user-data-dir={CHROME_PROFILE_DIR}",
        "--disable-features=Translate",
        "--disable-sync",
        "--disable-extensions",
        "--disable-component-update",
        "--disable-background-networking",
        "--disable-default-apps",
        "--no-pings",
        "--ozone-platform-hint=auto",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-background-mode",
        f"--app={url}",
    ]


def open_search_window(url):
    """Open URL immediately in an isolated Chrome --app window."""
    ensure_clean_chrome_profile()
    subprocess.Popen(
        _chrome_app_cmd(url),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


class ParallelBrowserLaunch:
    """Boots Chrome `--app` in parallel with Lens network requests via a tiny localhost redirector."""

    _WAIT_HTML = (
        "<!doctype html><html><head><meta charset='utf-8'><title>Google Lens</title>"
        "<style>html,body{height:100%;margin:0;background:#1f1f1f;color:#e8eaed;"
        "font:500 15px/1.4 system-ui,sans-serif;display:grid;place-items:center}</style>"
        "</head><body><div>Открываю поиск…</div>"
        "<script>fetch('/url').then(r=>r.text()).then(u=>{if(u)location.replace(u);else window.close();});</script>"
        "</body></html>"
    ).encode("utf-8")

    def __init__(self):
        ensure_clean_chrome_profile()
        self._ready = threading.Event()
        self._dispatched = threading.Event()
        self._url = ""
        self._aborted = False
        parent = self

        class _Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/url":
                    parent._ready.wait(timeout=25.0)
                    body = ("" if parent._aborted else parent._url).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    parent._dispatched.set()
                    return

                if parent._ready.is_set() and parent._url and not parent._aborted:
                    self.send_response(302)
                    self.send_header("Location", parent._url)
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    parent._dispatched.set()
                    return

                if parent._ready.is_set() and parent._aborted:
                    body = b"<!doctype html><html><script>window.close()</script></html>"
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    parent._dispatched.set()
                    return

                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(parent._WAIT_HTML)))
                self.end_headers()
                self.wfile.write(parent._WAIT_HTML)

            def log_message(self, *_args):
                pass

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        self._server.daemon_threads = True
        port = self._server.server_address[1]
        threading.Thread(target=self._server.serve_forever, daemon=True).start()

        subprocess.Popen(
            _chrome_app_cmd(f"http://127.0.0.1:{port}/"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )

    def set_url(self, url):
        self._url = url
        self._ready.set()

    def abort(self):
        self._aborted = True
        self._ready.set()

    def wait_and_close(self, timeout=6.0):
        self._dispatched.wait(timeout=timeout)
        time.sleep(0.15)
        try:
            self._server.shutdown()
            self._server.server_close()
        except Exception:
            pass


def get_whisper_model():
    global _WHISPER_MODEL
    with _WHISPER_LOCK:
        if _WHISPER_MODEL is None:
            from faster_whisper import WhisperModel
            _WHISPER_MODEL = WhisperModel(
                "tiny",
                device="cpu",
                compute_type="int8",
                cpu_threads=4,
                local_files_only=True,
            )
        return _WHISPER_MODEL


def copy_text_to_clipboard(text):
    proc = subprocess.Popen(
        ["wl-copy"],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    proc.stdin.write(text.encode("utf-8"))
    proc.stdin.close()


class MusicListeningWindow(Gtk.Window):
    """Compact bottom-anchored Google-style pill shown while capturing & identifying system audio."""

    def __init__(self, gtk_app, on_cancel):
        super().__init__(application=gtk_app)
        self._on_cancel = on_cancel
        self._base_text = "Слушаю музыку с устройства"
        self._dot_phase = 1
        self._closed = False

        self.add_css_class("transparent-layer-win")
        Gtk4LayerShell.init_for_window(self)
        Gtk4LayerShell.set_layer(self, Gtk4LayerShell.Layer.OVERLAY)
        Gtk4LayerShell.set_anchor(self, Gtk4LayerShell.Edge.BOTTOM, True)
        Gtk4LayerShell.set_margin(self, Gtk4LayerShell.Edge.BOTTOM, 12)
        Gtk4LayerShell.set_keyboard_mode(self, Gtk4LayerShell.KeyboardMode.NONE)

        wrap = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=0)
        wrap.add_css_class("outer-wrap")

        dock = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=0)
        dock.add_css_class("google-dock")
        wrap.append(dock)

        pill = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        pill.add_css_class("music-pill")
        dock.append(pill)

        badge = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=0)
        badge.add_css_class("music-badge")
        badge.set_size_request(32, 32)
        badge.set_halign(Gtk.Align.CENTER)
        badge.set_valign(Gtk.Align.CENTER)
        badge.set_overflow(Gtk.Overflow.HIDDEN)
        music_icon = make_svg_image(SVG_MUSIC_TEMPLATE.format(color="#8ab4f8"), pixel_size=18)
        music_icon.set_halign(Gtk.Align.CENTER)
        music_icon.set_valign(Gtk.Align.CENTER)
        music_icon.set_hexpand(True)
        badge.append(music_icon)
        pill.append(badge)

        self.status_label = Gtk.Label(label=f"{self._base_text}.")
        self.status_label.add_css_class("music-status-label")
        self.status_label.set_xalign(0.0)
        pill.append(self.status_label)

        btn_cancel = Gtk.Button(label="✕")
        btn_cancel.add_css_class("close-mini-btn")
        btn_cancel.set_valign(Gtk.Align.CENTER)
        btn_cancel.set_cursor(Gdk.Cursor.new_from_name("pointer", None))
        btn_cancel.connect("clicked", lambda _b: self._on_cancel())
        pill.append(btn_cancel)

        self.set_child(wrap)
        self.present()
        self._anim_id = GLib.timeout_add(420, self._tick_dots)

    def _tick_dots(self):
        if self._closed:
            return False
        self._dot_phase = (self._dot_phase % 3) + 1
        self.status_label.set_text(f"{self._base_text}{'.' * self._dot_phase}")
        return True

    def set_status_text(self, text):
        if self._closed:
            return
        self._base_text = text
        self._dot_phase = 1
        self.status_label.set_text(f"{self._base_text}.")

    def close_pill(self):
        if self._closed:
            return
        self._closed = True
        self.close()


class OverlayCanvas(Gtk.Widget):
    """Hardware-accelerated GPU texture + crisp vector overlay surface."""

    def __init__(self, app_ref):
        super().__init__()
        self.app_ref = app_ref
        self.set_hexpand(True)
        self.set_vexpand(True)

    def do_snapshot(self, snapshot):
        self.app_ref.render_snapshot(self, snapshot)


class CircleToSearchWindow(Gtk.Window):
    def __init__(self, gtk_app, screenshot_path):
        super().__init__(application=gtk_app)
        self.gtk_app = gtk_app
        self.screenshot_path = screenshot_path
        self.add_css_class("transparent-layer-win")

        with Image.open(screenshot_path) as img:
            self.phys_w, self.phys_h = img.size

        # Layer-shell configuration (GTK4 native fractional scale -> crisp 1:1 1920x1080)
        Gtk4LayerShell.init_for_window(self)
        Gtk4LayerShell.set_layer(self, Gtk4LayerShell.Layer.OVERLAY)
        Gtk4LayerShell.set_exclusive_zone(self, -1)
        Gtk4LayerShell.set_anchor(self, Gtk4LayerShell.Edge.TOP, True)
        Gtk4LayerShell.set_anchor(self, Gtk4LayerShell.Edge.BOTTOM, True)
        Gtk4LayerShell.set_anchor(self, Gtk4LayerShell.Edge.LEFT, True)
        Gtk4LayerShell.set_anchor(self, Gtk4LayerShell.Edge.RIGHT, True)
        Gtk4LayerShell.set_keyboard_mode(self, Gtk4LayerShell.KeyboardMode.EXCLUSIVE)

        display = Gdk.Display.get_default()
        monitor = display.get_monitors().get_item(0)
        geom = monitor.get_geometry()
        self.screen_w = geom.width
        self.screen_h = geom.height

        # Direct GPU texture from full screenshot (zero double-resampling blur)
        self.bg_texture = Gdk.Texture.new_from_filename(self.screenshot_path)
        self.translated_texture = None

        # Cached icon textures
        self._tex_trans_white = svg_to_texture(SVG_TRANS_TEMPLATE.format(color="#e8eaed"))
        self._tex_trans_dark = svg_to_texture(SVG_TRANS_TEMPLATE.format(color="#11111b"))
        self._tex_mic_white = svg_to_texture(SVG_MIC_TEMPLATE.format(color="#e8eaed"))
        self._tex_mic_dark = svg_to_texture(SVG_MIC_TEMPLATE.format(color="#11111b"))

        # Cursors
        self.cursor_crosshair = Gdk.Cursor.new_from_name("crosshair", None)
        self.cursor_text = Gdk.Cursor.new_from_name("xterm", None)
        self.cursor_pointer = Gdk.Cursor.new_from_name("pointer", None)
        self.current_cursor_type = None

        # OCR & Translation models
        self.lens_ready = False
        self.ocr_alpha = 0.0
        self.orig_words = []
        self.orig_lines = []
        self.tr_words = []
        self.tr_lines = []

        self.hovered_word_idx = None
        self.mode = None  # None, "TEXT_SELECT", "REGION_DRAW"
        self.drag_start = (0.0, 0.0)
        self.selected_word_indices = set()
        self.stroke_points = []
        self.snapped_bbox = None
        self._double_click_ts = 0.0

        self.translated_mode = False
        self.pending_translate = False
        self.overlay_dismissed = False
        self.closing = False
        self._exited = False

        # Music recognition state
        self._music_win = None
        self._music_cancel = threading.Event()
        self._pw_proc = None
        self._music_wav_path = None

        # Voice dictation state
        self._voice_active = False
        self._voice_stop_event = threading.Event()
        self._voice_cancel_event = threading.Event()
        self._voice_proc = None

        # Background asyncio loop (imports chrome_lens_py off UI thread while window renders!)
        self._loop = asyncio.new_event_loop()
        self._api = None
        self._Selection = None
        self._text_search_url = None
        self._render_translation_overlay = None
        self._search_session = None
        self._search_future = None
        self._search_prewarmed = False
        self._ocr_future = None
        self._async_thread = threading.Thread(target=self._run_async_loop, daemon=True)
        self._async_thread.start()

        # CSS (USER priority beats ~/.config/gtk-4.0/gtk.css window.background rules)
        css_provider = Gtk.CssProvider()
        css_provider.load_from_string(CSS_STYLES)
        Gtk.StyleContext.add_provider_for_display(
            display,
            css_provider,
            Gtk.STYLE_PROVIDER_PRIORITY_USER,
        )

        # Layout
        self.overlay = Gtk.Overlay()
        self.set_child(self.overlay)

        self.canvas = OverlayCanvas(self)
        self.canvas.set_cursor(self.cursor_crosshair)
        self.overlay.set_child(self.canvas)

        # Keyboard controller
        key_ctrl = Gtk.EventControllerKey.new()
        key_ctrl.connect("key-pressed", self.on_key_pressed)
        self.add_controller(key_ctrl)

        # Hover motion controller
        self.motion_ctrl = Gtk.EventControllerMotion.new()
        self.motion_ctrl.connect("motion", self.on_hover_motion)
        self.canvas.add_controller(self.motion_ctrl)

        # Left-button double-click controller
        lclick_ctrl = Gtk.GestureClick.new()
        lclick_ctrl.set_button(1)
        lclick_ctrl.connect("pressed", self.on_left_pressed)
        self.canvas.add_controller(lclick_ctrl)

        # Left-button drag controller (text selection or freehand region draw)
        self.drag_ctrl = Gtk.GestureDrag.new()
        self.drag_ctrl.set_button(1)
        self.drag_ctrl.connect("drag-begin", self.on_drag_begin)
        self.drag_ctrl.connect("drag-update", self.on_drag_update)
        self.drag_ctrl.connect("drag-end", self.on_drag_end)
        self.canvas.add_controller(self.drag_ctrl)

        # Right-button click controller (Search popup or cancel)
        rclick_ctrl = Gtk.GestureClick.new()
        rclick_ctrl.set_button(3)
        rclick_ctrl.connect("pressed", self.on_right_pressed)
        self.canvas.add_controller(rclick_ctrl)

        # Google-style bottom floating dock pill
        self.bottom_pill = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        self.bottom_pill.add_css_class("google-dock")
        self.bottom_pill.set_halign(Gtk.Align.CENTER)
        self.bottom_pill.set_valign(Gtk.Align.END)
        self.bottom_pill.set_margin_bottom(24)

        self.search_bar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        self.search_bar.add_css_class("search-bar-pill")

        self.btn_senko = Gtk.Button()
        self.btn_senko.add_css_class("senko-badge-btn")
        self.btn_senko.set_valign(Gtk.Align.CENTER)
        self.btn_senko.set_cursor(self.cursor_pointer)
        self.btn_senko.set_tooltip_text("Поиск по всему экрану (или Enter в пустом поле)")
        self.btn_senko.set_child(load_badge_image(pixel_size=30))
        self.btn_senko.connect("clicked", lambda _b: self._submit_full_visual())
        self.search_bar.append(self.btn_senko)

        self.search_entry = Gtk.Entry()
        self.search_entry.add_css_class("google-search-entry")
        self.search_entry.set_placeholder_text("Задайте вопрос")
        self.search_entry.set_hexpand(True)
        self.search_entry.connect("activate", self.on_query_submit)
        self.search_entry.connect("changed", self._on_entry_active)

        entry_focus_ctrl = Gtk.EventControllerFocus.new()
        entry_focus_ctrl.connect("enter", lambda _c: self._prewarm_full_search())
        self.search_entry.add_controller(entry_focus_ctrl)
        self.search_bar.append(self.search_entry)

        self.btn_mic = Gtk.Button()
        self.btn_mic.add_css_class("bar-icon-btn")
        self.btn_mic.set_valign(Gtk.Align.CENTER)
        self.btn_mic.set_cursor(self.cursor_pointer)
        self.btn_mic.set_tooltip_text("Голосовой вопрос по экрану")
        self.mic_icon = Gtk.Image.new_from_paintable(self._tex_mic_white)
        self.mic_icon.set_pixel_size(20)
        self.btn_mic.set_child(self.mic_icon)
        self.btn_mic.connect("clicked", self.on_mic_clicked)
        self.search_bar.append(self.btn_mic)

        self.bottom_pill.append(self.search_bar)

        self.btn_music = Gtk.Button()
        self.btn_music.add_css_class("circle-action-btn")
        self.btn_music.set_valign(Gtk.Align.CENTER)
        self.btn_music.set_cursor(self.cursor_pointer)
        self.btn_music.set_tooltip_text("Найти музыку")
        self.btn_music.set_child(
            make_svg_image(SVG_MUSIC_TEMPLATE.format(color="#e8eaed"), pixel_size=21)
        )
        self.btn_music.connect("clicked", self.on_music_search_clicked)
        self.bottom_pill.append(self.btn_music)

        self.btn_translate = Gtk.Button()
        self.btn_translate.add_css_class("circle-action-btn")
        self.btn_translate.set_valign(Gtk.Align.CENTER)
        self.btn_translate.set_cursor(self.cursor_pointer)
        self.btn_translate.set_tooltip_text("Перевести текст")
        self.trans_icon = Gtk.Image.new_from_paintable(self._tex_trans_white)
        self.trans_icon.set_pixel_size(22)
        self.btn_translate.set_child(self.trans_icon)
        self.btn_translate.connect("clicked", self.on_translate_clicked)
        self.bottom_pill.append(self.btn_translate)

        self.overlay.add_overlay(self.bottom_pill)

        # Right-click Search popup above cursor
        self.search_popup = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=0)
        self.search_popup.add_css_class("context-pill")
        self.search_popup.set_halign(Gtk.Align.START)
        self.search_popup.set_valign(Gtk.Align.START)
        self.search_popup.set_visible(False)

        btn_ctx_search = Gtk.Button(label="🔍 Поиск")
        btn_ctx_search.add_css_class("context-search-btn")
        btn_ctx_search.set_cursor(self.cursor_pointer)
        btn_ctx_search.connect("clicked", self.on_context_search_clicked)
        self.search_popup.append(btn_ctx_search)
        self.overlay.add_overlay(self.search_popup)

        self.present()
        self.set_focus(None)

    def _entry_has_focus(self):
        focus = self.get_focus()
        if focus is None:
            return False
        return focus is self.search_entry or focus.is_ancestor(self.search_entry)

    def _active_words(self):
        return self.tr_words if (self.translated_mode and self.tr_words) else self.orig_words

    def _active_lines(self):
        return self.tr_lines if (self.translated_mode and self.tr_lines) else self.orig_lines

    def _release_pid_lock(self):
        if os.path.exists(PID_FILE):
            try:
                with open(PID_FILE, "r") as f:
                    if f.read().strip() == str(os.getpid()):
                        os.remove(PID_FILE)
            except OSError:
                pass

    def _run_async_loop(self):
        asyncio.set_event_loop(self._loop)
        self._loop.run_until_complete(self._async_bootstrap())
        self._loop.run_forever()

    async def _async_bootstrap(self):
        import chrome_lens_py.core.image_processor as _lens_ip
        from chrome_lens_py import LensAPI
        from chrome_lens_py.core.search import Selection, text_search_url
        from chrome_lens_py.core.text_renderer import render_translation_overlay

        # Send full physical resolution (1920x1080) without downscaling
        _lens_ip.DEFAULT_IMAGE_MAX_AREA = 9000000
        _lens_ip.DEFAULT_IMAGE_MAX_WIDTH = 3840
        _lens_ip.DEFAULT_IMAGE_MAX_HEIGHT = 2160

        self._Selection = Selection
        self._text_search_url = text_search_url
        self._render_translation_overlay = render_translation_overlay

        font_arg = FONT_PATH if os.path.exists(FONT_PATH) else None
        self._api = LensAPI(
            client_region="RU",
            client_time_zone="Europe/Moscow",
            font_path=font_arg,
            timeout=25,
        )
        self._ocr_future = asyncio.ensure_future(self._fetch_ocr_and_translation())

    def _prewarm_full_search(self):
        if self._search_prewarmed or self.overlay_dismissed or self.closing:
            return
        self._search_prewarmed = True

        def schedule():
            if self._api is not None and self._search_future is None and not self.closing:
                self._search_future = asyncio.ensure_future(self._init_search_session())

        if self._loop.is_running():
            self._loop.call_soon_threadsafe(schedule)

    def _on_entry_active(self, _entry):
        self._prewarm_full_search()

    async def _init_search_session(self):
        try:
            self._search_session = await self._api.open_image_search(self.screenshot_path)
        except Exception:
            self._search_session = None

    async def _fetch_ocr_and_translation(self):
        try:
            # Stage 1: fetch OCR + raw response WITHOUT blocking on CPU overlay painting
            res = await self._api.process_image(
                self.screenshot_path,
                output_format="detailed",
                target_translation_language="ru",
                return_overlay=False,
                include_raw_response=True,
            )
            orig_words, orig_lines, tr_words, tr_lines = parse_lens_ocr(
                res.get("detailed_blocks"),
                res.get("translation_render_data"),
                self.screen_w,
                self.screen_h,
            )
            has_translation = bool(res.get("translated_text") and res.get("raw_response_objects"))
            GLib.idle_add(self._on_lens_ocr_ready, orig_words, orig_lines, tr_words, tr_lines, has_translation)

            # Stage 2: render translated texture in thread directly to RGBA bytes (zero WebP roundtrip)
            if has_translation and not (self.overlay_dismissed or self.closing):
                raw_objects = res["raw_response_objects"]
                font_arg = FONT_PATH if os.path.exists(FONT_PATH) else None

                def render_rgba():
                    with Image.open(self.screenshot_path) as base_img:
                        base_img.load()
                        ov = self._render_translation_overlay(base_img, raw_objects, font_path=font_arg)
                    rgba = ov.convert("RGBA") if ov.mode != "RGBA" else ov
                    return rgba.tobytes(), rgba.width, rgba.height

                rgba_bytes, rw, rh = await asyncio.to_thread(render_rgba)
                if not (self.overlay_dismissed or self.closing):
                    GLib.idle_add(self._on_translation_texture_ready, rgba_bytes, rw, rh)
        except Exception:
            GLib.idle_add(self._on_lens_ocr_failed)

    def _set_translate_visual_state(self, active=False, pending=False):
        self.btn_translate.remove_css_class("circle-action-btn-pending")
        self.btn_translate.remove_css_class("circle-action-btn-active")
        if active:
            self.btn_translate.add_css_class("circle-action-btn-active")
            self.trans_icon.set_from_paintable(self._tex_trans_dark)
            self.btn_translate.set_tooltip_text("Показать оригинал")
            if not self._voice_active:
                self.search_entry.set_placeholder_text("Задайте вопрос")
        elif pending:
            self.btn_translate.add_css_class("circle-action-btn-pending")
            self.trans_icon.set_from_paintable(self._tex_trans_white)
            self.btn_translate.set_tooltip_text("Перевожу…")
            if not self._voice_active:
                self.search_entry.set_placeholder_text("Перевожу экран…")
        else:
            self.trans_icon.set_from_paintable(self._tex_trans_white)
            self.btn_translate.set_tooltip_text("Перевести текст")
            if not self._voice_active:
                self.search_entry.set_placeholder_text("Задайте вопрос")

    def _on_lens_ocr_ready(self, orig_words, orig_lines, tr_words, tr_lines, has_translation):
        if self.overlay_dismissed or self.closing:
            return False
        self.orig_words = orig_words
        self.orig_lines = orig_lines
        self.tr_words = tr_words
        self.tr_lines = tr_lines
        self.lens_ready = True

        if self.pending_translate and not has_translation:
            self.pending_translate = False
            self._set_translate_visual_state(active=False)
            notify_user("Перевод", "Текст для перевода не найден")

        self.ocr_alpha = 0.0
        GLib.timeout_add(16, self._animate_ocr_fade)
        return False

    def _on_translation_texture_ready(self, rgba_bytes, width, height):
        if self.overlay_dismissed or self.closing:
            return False
        try:
            self.translated_texture = Gdk.MemoryTexture.new(
                width,
                height,
                Gdk.MemoryFormat.R8G8B8A8,
                GLib.Bytes.new(rgba_bytes),
                width * 4,
            )
        except Exception:
            self.translated_texture = None

        if self.pending_translate:
            self.pending_translate = False
            if self.translated_texture is not None:
                self.translated_mode = True
                self.selected_word_indices = set()
                self.hovered_word_idx = None
                self._set_translate_visual_state(active=True)
                self.canvas.queue_draw()
            else:
                self._set_translate_visual_state(active=False)
                notify_user("Перевод", "Не удалось подготовить перевод")
        return False

    def _on_lens_ocr_failed(self):
        if self.overlay_dismissed or self.closing:
            return False
        self.lens_ready = True
        was_pending = self.pending_translate
        self.pending_translate = False
        self._set_translate_visual_state(active=False)
        if was_pending:
            notify_user("Перевод", "Не удалось перевести экран", icon="dialog-error")
        return False

    def _animate_ocr_fade(self):
        if self.overlay_dismissed or self.closing:
            return False
        self.ocr_alpha = min(1.0, self.ocr_alpha + 0.18)
        self.canvas.queue_draw()
        return self.ocr_alpha < 1.0

    def set_cursor_type(self, ctype):
        if ctype == self.current_cursor_type:
            return
        cursor = self.cursor_text if ctype == "text" else self.cursor_crosshair
        if cursor:
            self.canvas.set_cursor(cursor)
            self.current_cursor_type = ctype

    def find_word_at(self, x, y, pad=4.0):
        words = self._active_words()
        lines = self._active_lines()
        for w in words:
            if (w["x"] - pad <= x <= w["x"] + w["w"] + pad) and (w["y"] - pad <= y <= w["y"] + w["h"] + pad):
                return w["idx"]
        for line in lines:
            if (line["x"] - 2.0 <= x <= line["x"] + line["w"] + 2.0) and (
                line["y"] - 2.0 <= y <= line["y"] + line["h"] + 2.0
            ):
                best = min(line["words"], key=lambda w: abs((w["x"] + w["w"] * 0.5) - x))
                return best["idx"]
        return None

    def get_selected_text(self):
        if not self.selected_word_indices:
            return ""
        words = self._active_words()
        by_line = {}
        for idx in sorted(self.selected_word_indices):
            if 0 <= idx < len(words):
                w = words[idx]
                by_line.setdefault(w["line_idx"], []).append(w)

        line_strings = []
        for lid in sorted(by_line):
            parts = [w["text"] + w.get("sep", " ") for w in by_line[lid]]
            line_strings.append("".join(parts).strip())
        return "\n".join(s for s in line_strings if s).strip()

    def on_key_pressed(self, _ctrl, keyval, keycode, state):
        if keyval == Gdk.KEY_Escape:
            if self._voice_active:
                self._cancel_voice_search()
                return True
            self.exit_app()
            return True

        ctrl_held = bool(state & Gdk.ModifierType.CONTROL_MASK)
        if ctrl_held and keyval in (Gdk.KEY_Return, Gdk.KEY_KP_Enter):
            text = self.search_entry.get_text().strip()
            if text:
                self._submit_ai_query(text)
            else:
                self._submit_full_visual()
            return True

        if self._entry_has_focus():
            return False

        if keyval in (Gdk.KEY_q, Gdk.KEY_Cyrillic_shorti):
            self.exit_app()
            return True

        is_c_key = (
            keyval in (Gdk.KEY_c, Gdk.KEY_C, Gdk.KEY_Cyrillic_es, Gdk.KEY_Cyrillic_ES)
            or keycode == 54
        )
        if ctrl_held and is_c_key:
            text = self.get_selected_text()
            if text:
                # Copy silently WITHOUT closing the overlay window
                copy_text_to_clipboard(text)
            return True
        return False

    def on_left_pressed(self, _ctrl, n_press, x, y):
        if self._entry_has_focus():
            self.set_focus(None)

        if self.search_popup.get_visible():
            self.search_popup.set_visible(False)

        if n_press == 2:
            state = self.motion_ctrl.get_current_event_state()
            shift_held = bool(state & Gdk.ModifierType.SHIFT_MASK)
            word_idx = None if shift_held else self.find_word_at(x, y)
            if word_idx is not None:
                self._double_click_ts = time.monotonic()
                words = self._active_words()
                lines = self._active_lines()
                lid = words[word_idx]["line_idx"]
                self.selected_word_indices = {w["idx"] for w in lines[lid]["words"]}
                self.canvas.queue_draw()

    def on_drag_begin(self, ctrl, start_x, start_y):
        if self._entry_has_focus():
            self.set_focus(None)

        if self.search_popup.get_visible():
            self.search_popup.set_visible(False)

        if (time.monotonic() - self._double_click_ts) < 0.2:
            self.mode = "TEXT_SELECT"
            self.drag_start = (start_x, start_y)
            return

        state = ctrl.get_current_event_state()
        shift_held = bool(state & Gdk.ModifierType.SHIFT_MASK)
        word_idx = None if shift_held else self.find_word_at(start_x, start_y)

        if word_idx is not None:
            self.mode = "TEXT_SELECT"
            self.drag_start = (start_x, start_y)
            self.stroke_points = []
            self.snapped_bbox = None
            self.selected_word_indices = {word_idx}
            self.canvas.queue_draw()
        else:
            self.mode = "REGION_DRAW"
            self.selected_word_indices = set()
            self.snapped_bbox = None
            self.drag_start = (start_x, start_y)
            self.stroke_points = [(start_x, start_y)]
            self.set_cursor_type("crosshair")
            self.canvas.queue_draw()

    def on_drag_update(self, _ctrl, offset_x, offset_y):
        curr_x = self.drag_start[0] + offset_x
        curr_y = self.drag_start[1] + offset_y

        if self.mode == "TEXT_SELECT":
            x1 = min(self.drag_start[0], curr_x)
            y1 = min(self.drag_start[1], curr_y)
            x2 = max(self.drag_start[0], curr_x)
            y2 = max(self.drag_start[1], curr_y)
            if (x2 - x1) > 4 or (y2 - y1) > 4:
                new_sel = set()
                for w in self._active_words():
                    wx1, wy1 = w["x"], w["y"]
                    wx2, wy2 = wx1 + w["w"], wy1 + w["h"]
                    if wx2 >= x1 and wx1 <= x2 and wy2 >= y1 and wy1 <= y2:
                        new_sel.add(w["idx"])
                if new_sel:
                    self.selected_word_indices = new_sel
            self.canvas.queue_draw()

        elif self.mode == "REGION_DRAW":
            self.stroke_points.append((curr_x, curr_y))
            self.canvas.queue_draw()

    def on_drag_end(self, _ctrl, offset_x, offset_y):
        if self.mode == "TEXT_SELECT":
            self.mode = None
            return

        if self.mode == "REGION_DRAW":
            self.mode = None
            curr_x = self.drag_start[0] + offset_x
            curr_y = self.drag_start[1] + offset_y
            self.stroke_points.append((curr_x, curr_y))

            xs = [p[0] for p in self.stroke_points]
            ys = [p[1] for p in self.stroke_points]
            x1 = max(0, int(min(xs) - 4))
            y1 = max(0, int(min(ys) - 4))
            x2 = min(self.screen_w, int(max(xs) + 4))
            y2 = min(self.screen_h, int(max(ys) + 4))

            self.stroke_points = []
            if (x2 - x1) < 16 or (y2 - y1) < 16:
                self.snapped_bbox = None
                self.canvas.queue_draw()
                return

            self.snapped_bbox = (x1, y1, x2, y2)
            self.bottom_pill.set_visible(False)
            self.canvas.queue_draw()
            GLib.timeout_add(110, self._launch_lens_from_snap)

    def on_hover_motion(self, ctrl, x, y):
        if self.mode is not None:
            return
        state = ctrl.get_current_event_state()
        shift_held = bool(state & Gdk.ModifierType.SHIFT_MASK)
        hovered = None if shift_held else self.find_word_at(x, y)
        if hovered != self.hovered_word_idx:
            self.hovered_word_idx = hovered
            self.set_cursor_type("text" if hovered is not None else "crosshair")
            self.canvas.queue_draw()
        else:
            self.set_cursor_type("text" if hovered is not None else "crosshair")

    def on_right_pressed(self, _ctrl, _n_press, x, y):
        if self._entry_has_focus():
            self.set_focus(None)

        if not self.selected_word_indices:
            word_idx = self.find_word_at(x, y)
            if word_idx is not None:
                self.selected_word_indices = {word_idx}
                self.canvas.queue_draw()

        if self.selected_word_indices:
            self._show_search_popup_at(x, y)
            return

        self.exit_app()

    def _show_search_popup_at(self, x, y):
        popup_w = 112
        popup_h = 38
        px = int(max(12, min(x - popup_w * 0.5, self.screen_w - popup_w - 12)))
        py = int(y - popup_h - 10)
        if py < 10:
            py = int(y + 16)
        self.search_popup.set_margin_start(px)
        self.search_popup.set_margin_top(py)
        self.search_popup.set_visible(True)

    def on_context_search_clicked(self, _btn):
        text = self.get_selected_text()
        self.search_popup.set_visible(False)
        if text:
            self.overlay_dismissed = True
            self.set_visible(False)
            self._release_pid_lock()
            if self._text_search_url is not None:
                url = self._text_search_url(text, ui_language="ru", dark=True)
            else:
                from chrome_lens_py.core.search import text_search_url
                url = text_search_url(text, ui_language="ru", dark=True)
            open_search_window(url)
            GLib.timeout_add(60, self.exit_app)

    async def _wait_for_api(self):
        while self._api is None and not self.closing:
            await asyncio.sleep(0.01)

    def _run_parallel_lens_search(self, search_coro_factory):
        """Hide overlay immediately, release PID lock, and boot Chrome in parallel with Lens."""
        self.overlay_dismissed = True
        self._cancel_voice_processes()
        self.set_visible(False)
        self._release_pid_lock()
        browser_launch = ParallelBrowserLaunch()

        async def driver():
            try:
                await self._wait_for_api()
                url = await search_coro_factory()
                browser_launch.set_url(url)
                await asyncio.to_thread(browser_launch.wait_and_close, 6.0)
            except Exception as e:
                browser_launch.abort()
                notify_user("Google Lens", f"Ошибка поиска: {e}", icon="dialog-error")
            finally:
                GLib.idle_add(self.exit_app)

        asyncio.run_coroutine_threadsafe(driver(), self._loop)

    def on_query_submit(self, _entry):
        text = self.search_entry.get_text().strip()
        if text:
            self._submit_ai_query(text)
        else:
            self._submit_full_visual()

    def _submit_ai_query(self, text):
        async def do_ai():
            if self._search_future is not None:
                await self._search_future
            if self._search_session is not None:
                return await self._search_session.search(
                    self._Selection(),
                    mode="ai",
                    query=text,
                    ui_language="ru",
                    dark=True,
                )
            res = await self._api.search_image(
                self.screenshot_path,
                mode="ai",
                query=text,
                ui_language="ru",
                dark=True,
            )
            return res["url"]

        self._run_parallel_lens_search(do_ai)

    def _submit_full_visual(self):
        async def do_full():
            if self._search_future is not None:
                await self._search_future
            if self._search_session is not None:
                return await self._search_session.search(
                    self._Selection(),
                    mode="visual",
                    ui_language="ru",
                    dark=True,
                )
            res = await self._api.search_image(
                self.screenshot_path,
                mode="visual",
                ui_language="ru",
                dark=True,
            )
            return res["url"]

        self._run_parallel_lens_search(do_full)

    def _launch_lens_from_snap(self):
        if not self.snapped_bbox:
            self.exit_app()
            return False

        x1, y1, x2, y2 = self.snapped_bbox
        cw = max(1.0, float(self.canvas.get_width() or self.screen_w))
        ch = max(1.0, float(self.canvas.get_height() or self.screen_h))
        px1 = max(0, min(self.phys_w - 1, int(round(x1 * self.phys_w / cw))))
        py1 = max(0, min(self.phys_h - 1, int(round(y1 * self.phys_h / ch))))
        px2 = max(px1 + 1, min(self.phys_w, int(round(x2 * self.phys_w / cw))))
        py2 = max(py1 + 1, min(self.phys_h, int(round(y2 * self.phys_h / ch))))

        with Image.open(self.screenshot_path) as full_img:
            cropped_img = full_img.crop((px1, py1, px2, py2)).copy()

        extra_query = self.search_entry.get_text().strip() or None

        async def do_crop_search():
            res = await self._api.search_image(
                cropped_img,
                mode="visual",
                query=extra_query,
                ui_language="ru",
                dark=True,
            )
            return res["url"]

        self._run_parallel_lens_search(do_crop_search)
        return False

    # ------------------------------------------------------------------ Voice Search

    def _set_voice_ui(self, listening=False, placeholder="Задайте вопрос"):
        if listening:
            self.search_bar.add_css_class("search-bar-pill-listening")
            self.btn_mic.add_css_class("bar-icon-btn-listening")
            self.mic_icon.set_from_paintable(self._tex_mic_dark)
            self.btn_mic.set_tooltip_text("Остановить и отправить")
        else:
            self.search_bar.remove_css_class("search-bar-pill-listening")
            self.btn_mic.remove_css_class("bar-icon-btn-listening")
            self.mic_icon.set_from_paintable(self._tex_mic_white)
            self.btn_mic.set_tooltip_text("Голосовой вопрос по экрану")
        self.search_entry.set_placeholder_text(placeholder)

    def _cancel_voice_processes(self):
        self._voice_cancel_event.set()
        self._voice_stop_event.set()
        proc = self._voice_proc
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass
        self._voice_active = False

    def _cancel_voice_search(self):
        self._cancel_voice_processes()
        self._set_voice_ui(listening=False, placeholder="Задайте вопрос")

    def on_mic_clicked(self, _btn):
        if self._voice_active:
            # Second click finishes recording right away and transcribes
            self._voice_stop_event.set()
            proc = self._voice_proc
            if proc is not None and proc.poll() is None:
                try:
                    proc.terminate()
                except OSError:
                    pass
            return

        self._voice_active = True
        self._voice_stop_event.clear()
        self._voice_cancel_event.clear()
        self._prewarm_full_search()
        self.search_entry.set_text("")
        self.set_focus(None)
        self._set_voice_ui(listening=True, placeholder="Слушаю… говорите")
        threading.Thread(target=self._voice_worker, daemon=True).start()

    def _voice_worker(self):
        # Load cached faster-whisper tiny model concurrently while user starts speaking
        model_holder = {}

        def load_model_async():
            try:
                model_holder["model"] = get_whisper_model()
            except Exception as e:
                model_holder["error"] = e

        loader_thread = threading.Thread(target=load_model_async, daemon=True)
        loader_thread.start()

        try:
            proc = subprocess.Popen(
                [
                    "pw-record",
                    "-a",
                    "--latency=30ms",
                    "--format=s16",
                    "--rate=16000",
                    "--channels=1",
                    "-",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            )
            self._voice_proc = proc
        except Exception as e:
            GLib.idle_add(self._on_voice_finished, None, f"Не удалось открыть микрофон: {e}")
            return

        chunk_bytes = 960  # 30ms @ 16kHz * 2 bytes
        chunks = []
        chunk_rms = []
        speech_started = False
        silence_chunks = 0
        max_chunks = int(12.0 / 0.03)
        initial_timeout_chunks = int(4.5 / 0.03)
        end_silence_chunks = int(0.95 / 0.03)
        speech_thresh = 0.012

        try:
            for idx in range(max_chunks):
                if self._voice_cancel_event.is_set() or self._voice_stop_event.is_set() or self.closing:
                    break
                data = proc.stdout.read(chunk_bytes)
                if not data:
                    break
                usable = len(data) - (len(data) % 2)
                if usable <= 0:
                    continue
                if usable != len(data):
                    data = data[:usable]

                samples = np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768.0
                rms = float(np.sqrt(np.mean(samples * samples)))
                chunks.append(samples)
                chunk_rms.append(rms)

                if rms >= speech_thresh:
                    if not speech_started:
                        speech_started = True
                        GLib.idle_add(
                            lambda: self._set_voice_ui(
                                listening=True, placeholder="Говорите… (пауза = отправка)"
                            ) or False
                        )
                    silence_chunks = 0
                elif speech_started:
                    silence_chunks += 1
                    if silence_chunks >= end_silence_chunks:
                        break
                elif idx >= initial_timeout_chunks:
                    break
        finally:
            if proc.poll() is None:
                try:
                    proc.terminate()
                    proc.wait(timeout=1.5)
                except Exception:
                    proc.kill()
            self._voice_proc = None

        if self._voice_cancel_event.is_set() or self.closing:
            return

        if not chunks:
            GLib.idle_add(self._on_voice_finished, None, "Микрофон не передал аудио")
            return

        audio_all = np.concatenate(chunks)
        peak = float(np.max(np.abs(audio_all)))
        if not speech_started and peak < 0.006:
            GLib.idle_add(self._on_voice_finished, None, "Микрофон выключен или речь не слышна")
            return

        # Trim leading & trailing silence with +-150ms margin
        active_idx = [i for i, r in enumerate(chunk_rms) if r >= speech_thresh * 0.75]
        if active_idx:
            pad_chunks = 5  # 150ms
            start_i = max(0, active_idx[0] - pad_chunks)
            end_i = min(len(chunks), active_idx[-1] + pad_chunks + 1)
            audio_trimmed = np.concatenate(chunks[start_i:end_i])
        else:
            audio_trimmed = audio_all

        GLib.idle_add(
            lambda: self._set_voice_ui(listening=True, placeholder="Распознаю…") or False
        )

        loader_thread.join(timeout=8.0)
        if "error" in model_holder or "model" not in model_holder:
            err = model_holder.get("error", "Не удалось загрузить модель речи")
            GLib.idle_add(self._on_voice_finished, None, f"Ошибка распознавания: {err}")
            return

        try:
            segs, _ = model_holder["model"].transcribe(
                audio_trimmed,
                language="ru",
                beam_size=1,
                best_of=1,
                temperature=0.0,
                without_timestamps=True,
                condition_on_previous_text=False,
                no_speech_threshold=0.6,
            )
            text = " ".join(s.text.strip() for s in segs).strip()
        except Exception as e:
            GLib.idle_add(self._on_voice_finished, None, f"Ошибка Whisper: {e}")
            return

        if self._voice_cancel_event.is_set() or self.closing:
            return

        if not text:
            GLib.idle_add(self._on_voice_finished, None, "Речь не распознана")
            return

        GLib.idle_add(self._on_voice_finished, text, None)

    def _on_voice_finished(self, recognized_text, err_msg):
        self._voice_active = False
        self._set_voice_ui(listening=False, placeholder="Задайте вопрос")
        if self.overlay_dismissed or self.closing:
            return False
        if err_msg:
            notify_user("Голосовой поиск", err_msg, icon="audio-input-microphone")
            return False
        if recognized_text:
            self.search_entry.set_text(recognized_text)
            self._submit_ai_query(recognized_text)
        return False

    # ------------------------------------------------------------------ Music Recognition

    def on_music_search_clicked(self, _btn):
        if self.overlay_dismissed or self._music_win is not None:
            return
        self.overlay_dismissed = True
        self._cancel_voice_processes()
        self.set_visible(False)
        self._music_win = MusicListeningWindow(self.gtk_app, self._cancel_music_search)
        threading.Thread(target=self._record_and_identify_music, daemon=True).start()

    def _cancel_music_search(self):
        self._music_cancel.set()
        proc = self._pw_proc
        if proc is not None and proc.poll() is None:
            try:
                proc.send_signal(signal.SIGINT)
            except OSError:
                pass
        self.exit_app()

    def _record_and_identify_music(self):
        wav_path = tempfile.NamedTemporaryFile(prefix="cts_music_", suffix=".wav", delete=False).name
        self._music_wav_path = wav_path

        try:
            proc = subprocess.Popen(
                [
                    "pw-record",
                    "-P",
                    "{ stream.capture.sink=true }",
                    "--rate=44100",
                    "--channels=1",
                    wav_path,
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self._pw_proc = proc
        except Exception as e:
            notify_user("Поиск музыки", f"Не удалось записать звук: {e}", icon="dialog-error")
            GLib.idle_add(self.exit_app)
            return

        # Lazy-import shazamio while pw-record captures system audio
        t0 = time.monotonic()
        try:
            from shazamio import Shazam
        except Exception as e:
            try:
                proc.send_signal(signal.SIGINT)
                proc.wait(timeout=2)
            except Exception:
                pass
            notify_user("Поиск музыки", f"Ошибка Shazam: {e}", icon="dialog-error")
            GLib.idle_add(self.exit_app)
            return

        remaining = max(0.0, MUSIC_CAPTURE_SECONDS - (time.monotonic() - t0))
        if self._music_cancel.wait(remaining):
            try:
                if proc.poll() is None:
                    proc.send_signal(signal.SIGINT)
                    proc.wait(timeout=2)
            except Exception:
                pass
            return

        if proc.poll() is None:
            try:
                proc.send_signal(signal.SIGINT)
                proc.wait(timeout=2)
            except Exception:
                proc.kill()
        self._pw_proc = None

        if self._music_cancel.is_set() or self.closing:
            return

        if not os.path.exists(wav_path) or os.path.getsize(wav_path) <= 4096:
            notify_user("Поиск музыки", "Не удалось записать аудио с устройства", icon="audio-x-generic")
            GLib.idle_add(self.exit_app)
            return

        GLib.idle_add(lambda: self._music_win.set_status_text("Ищу трек") if self._music_win else False)

        async def recognize_task():
            try:
                async with Shazam(language="ru-RU", endpoint_country="RU") as shazam:
                    result = await shazam.recognize(wav_path)
                if self._music_cancel.is_set() or self.closing:
                    return
                track = result.get("track") if isinstance(result, dict) else None
                if track:
                    title = (track.get("title") or "").strip()
                    artist = (track.get("subtitle") or "").strip()
                    query = f"{title} {artist}".strip()
                    if query:
                        if self._text_search_url is not None:
                            url = self._text_search_url(query, ui_language="ru", dark=True)
                        else:
                            from chrome_lens_py.core.search import text_search_url
                            url = text_search_url(query, ui_language="ru", dark=True)
                        open_search_window(url)
                        return
                notify_user("Поиск музыки", "Трек не распознан", icon="audio-x-generic")
            except Exception as e:
                if not self._music_cancel.is_set():
                    notify_user("Поиск музыки", f"Ошибка распознавания: {e}", icon="dialog-error")
            finally:
                GLib.idle_add(self.exit_app)

        if self._loop.is_running():
            asyncio.run_coroutine_threadsafe(recognize_task(), self._loop)
        else:
            GLib.idle_add(self.exit_app)

    # ------------------------------------------------------------------ Translation

    def on_translate_clicked(self, _btn):
        if self.translated_mode:
            self.translated_mode = False
            self.selected_word_indices = set()
            self.hovered_word_idx = None
            self._set_translate_visual_state(active=False)
            self.canvas.queue_draw()
            return

        if self.translated_texture is not None:
            self.translated_mode = True
            self.selected_word_indices = set()
            self.hovered_word_idx = None
            self._set_translate_visual_state(active=True)
            self.canvas.queue_draw()
            return

        if not self.lens_ready or self.pending_translate:
            self.pending_translate = True
            self._set_translate_visual_state(pending=True)
            return

        # If OCR is ready and no translation texture was produced
        self.pending_translate = True
        self._set_translate_visual_state(pending=True)
        if self._ocr_future is not None and self._ocr_future.done():
            self.pending_translate = False
            self._set_translate_visual_state(active=False)
            notify_user("Перевод", "Текст для перевода не найден")

    # ------------------------------------------------------------------ Rendering

    def render_snapshot(self, widget, snapshot):
        w = float(widget.get_width())
        h = float(widget.get_height())
        if w <= 0 or h <= 0:
            return
        full_rect = Graphene.Rect().init(0.0, 0.0, w, h)

        active_tex = (
            self.translated_texture
            if (self.translated_mode and self.translated_texture is not None)
            else self.bg_texture
        )
        snapshot.append_texture(active_tex, full_rect)

        cr = snapshot.append_cairo(full_rect)

        # Snapped region selection view
        if self.snapped_bbox:
            cr.save()
            cr.set_source_rgba(0.0, 0.0, 0.0, 0.48)
            cr.paint()
            cr.restore()

            x1, y1, x2, y2 = self.snapped_bbox
            bw, bh = x2 - x1, y2 - y1

            # Draw crisp un-dimmed cutout from original GPU texture
            rr = Gsk.RoundedRect()
            rr.init_from_rect(Graphene.Rect().init(float(x1), float(y1), float(bw), float(bh)), 8.0)
            snapshot.push_rounded_clip(rr)
            snapshot.append_texture(self.bg_texture, full_rect)
            snapshot.pop()

            cr2 = snapshot.append_cairo(full_rect)
            cr2.set_source_rgba(1.0, 1.0, 1.0, 0.96)
            cr2.set_line_width(3.5)
            cr2.set_line_cap(cairo.LINE_CAP_ROUND)
            cr2.set_line_join(cairo.LINE_JOIN_ROUND)
            c_len = min(20.0, bw * 0.3, bh * 0.3)
            cr2.move_to(x1, y1 + c_len)
            cr2.line_to(x1, y1)
            cr2.line_to(x1 + c_len, y1)
            cr2.move_to(x2 - c_len, y1)
            cr2.line_to(x2, y1)
            cr2.line_to(x2, y1 + c_len)
            cr2.move_to(x1, y2 - c_len)
            cr2.line_to(x1, y2)
            cr2.line_to(x1 + c_len, y2)
            cr2.move_to(x2 - c_len, y2)
            cr2.line_to(x2, y2)
            cr2.line_to(x2, y2 - c_len)
            cr2.stroke()
            return

        # Subtle base dim (lighter in translated view)
        cr.save()
        cr.set_source_rgba(0.0, 0.0, 0.0, 0.08 if self.translated_mode else 0.20)
        cr.paint()
        cr.restore()

        # Word / text highlights from Google Lens OCR
        if self.lens_ready and self.ocr_alpha > 0.01:
            alpha = self.ocr_alpha
            for word in self._active_words():
                idx = word["idx"]
                is_sel = idx in self.selected_word_indices
                is_hov = idx == self.hovered_word_idx

                if self.translated_mode and not is_sel and not is_hov:
                    continue

                wx = word["x"] - 1.5
                wy = word["y"] - 1.0
                ww = word["w"] + 3.0
                wh = word["h"] + 2.0
                cr.save()
                rounded_rect(cr, wx, wy, ww, wh, 3.5)
                if is_sel:
                    cr.set_source_rgba(0.26, 0.52, 0.96, 0.44 * alpha)
                    cr.fill_preserve()
                    cr.set_source_rgba(0.54, 0.71, 0.97, 0.90 * alpha)
                    cr.set_line_width(1.2)
                    cr.stroke()
                elif is_hov:
                    cr.set_source_rgba(1.0, 1.0, 1.0, 0.28 * alpha)
                    cr.fill()
                else:
                    cr.set_source_rgba(1.0, 1.0, 1.0, 0.13 * alpha)
                    cr.fill()
                cr.restore()

        # Clean freehand stroke while circling an object
        if self.mode == "REGION_DRAW" and len(self.stroke_points) > 1:
            cr.save()
            cr.set_line_cap(cairo.LINE_CAP_ROUND)
            cr.set_line_join(cairo.LINE_CAP_ROUND)

            cr.set_source_rgba(0.0, 0.0, 0.0, 0.42)
            cr.set_line_width(5.5)
            cr.move_to(self.stroke_points[0][0], self.stroke_points[0][1])
            for px, py in self.stroke_points[1:]:
                cr.line_to(px, py)
            cr.stroke()

            cr.set_source_rgba(1.0, 1.0, 1.0, 0.94)
            cr.set_line_width(3.0)
            cr.move_to(self.stroke_points[0][0], self.stroke_points[0][1])
            for px, py in self.stroke_points[1:]:
                cr.line_to(px, py)
            cr.stroke()
            cr.restore()

    def exit_app(self):
        if self._exited:
            return
        self._exited = True
        self.closing = True
        self.overlay_dismissed = True
        self._music_cancel.set()
        self._cancel_voice_processes()

        if self._pw_proc is not None and self._pw_proc.poll() is None:
            try:
                self._pw_proc.send_signal(signal.SIGINT)
            except OSError:
                pass

        if self._music_win is not None:
            self._music_win.close_pill()
            self._music_win = None

        if self._loop.is_running():
            async def shutdown():
                if self._api is not None:
                    try:
                        await self._api.aclose()
                    except Exception:
                        pass
                self._loop.stop()

            try:
                asyncio.run_coroutine_threadsafe(shutdown(), self._loop)
            except Exception:
                pass

        for tmp_path in (self.screenshot_path, self._music_wav_path):
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass

        self._release_pid_lock()
        self.close()
        self.gtk_app.quit()


def main():
    tmp_screenshot = _EARLY_SCREENSHOT_PATH
    grim_proc = _EARLY_GRIM_PROC
    if tmp_screenshot is None or grim_proc is None:
        if toggle_existing_instance():
            return
        with open(PID_FILE, "w") as f:
            f.write(str(os.getpid()))
        tmp_screenshot = tempfile.NamedTemporaryFile(prefix="cts_screen_", suffix=".png", delete=False).name
        grim_proc = subprocess.Popen(["grim", "-l", "0", tmp_screenshot])

    rc = grim_proc.wait()
    if rc != 0 or not os.path.exists(tmp_screenshot) or os.path.getsize(tmp_screenshot) == 0:
        if os.path.exists(PID_FILE):
            os.remove(PID_FILE)
        sys.exit(1)

    gtk_app = Gtk.Application(
        application_id="local.chezok.circle_to_search",
        flags=Gio.ApplicationFlags.NON_UNIQUE,
    )
    win_holder = {}

    def on_activate(app):
        if "win" not in win_holder:
            win_holder["win"] = CircleToSearchWindow(app, tmp_screenshot)

    gtk_app.connect("activate", on_activate)
    GLibUnix.signal_add(
        GLib.PRIORITY_DEFAULT,
        signal.SIGTERM,
        lambda *_: (win_holder["win"].exit_app() if "win" in win_holder else gtk_app.quit(), GLib.SOURCE_REMOVE)[-1],
    )
    gtk_app.run(None)


if __name__ == "__main__":
    main()
