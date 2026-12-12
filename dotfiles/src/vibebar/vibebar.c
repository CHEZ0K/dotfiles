#define _GNU_SOURCE
#include <cairo/cairo.h>
#include <fcntl.h>
#include <math.h>
#include <pango/pangocairo.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

#include "wlr-layer-shell-unstable-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#define BAR_H 28
#define ISLAND_PAD_X 14
#define ISLAND_GAP 10
#define FONT_DESC "JetBrainsMono Nerd Font Semi-Bold 8.5"

typedef struct { double r, g, b; } Color;

typedef struct {
    int x1, x2;
    char action[32];
} ClickZone;

static struct wl_display *wl_disp = NULL;
static struct wl_compositor *compositor = NULL;
static struct wl_shm *shm = NULL;
static struct zwlr_layer_shell_v1 *layer_shell = NULL;
static struct wl_seat *seat = NULL;
static struct wl_pointer *pointer = NULL;
static struct wl_surface *surface = NULL;
static struct zwlr_layer_surface_v1 *layer_surface = NULL;

static int width = 1280;
static int height = BAR_H;
static int configured = 0;
static int running = 1;
static double ptr_x = 0, ptr_y = 0;

static Color col_bg = {0.137, 0.075, 0.086};
static Color col_fg = {0.918, 0.890, 0.867};
static Color col_acc1 = {0.729, 0.639, 0.576};
static Color col_acc2 = {0.784, 0.678, 0.604};
static time_t last_wal_mtime = 0;

static ClickZone zones[16];
static int n_zones = 0;

/* Системные метрики */
static unsigned long long prev_idle = 0, prev_total = 0;
static int cpu_pct = 0;
static double mem_used_gb = 0.0;
static int mem_pct = 0;
static int bat_pct = -1;
static int bat_charging = 0;
static int headset_pct = -1;
static int vol_pct = 0;
static int vol_muted = 0;
static int notif_cnt = 0;
static char media_text[96] = "";
static int media_playing = 0;
static double spec_bars[6] = {0.2, 0.4, 0.7, 0.5, 0.3, 0.2};
static unsigned int spec_phase = 0;

static Color parse_hex(const char *s, Color fallback) {
    if (!s || s[0] != '#' || strlen(s) < 7) return fallback;
    unsigned int r = 0, g = 0, b = 0;
    if (sscanf(s + 1, "%02x%02x%02x", &r, &g, &b) == 3) {
        return (Color){r / 255.0, g / 255.0, b / 255.0};
    }
    return fallback;
}

static void reload_wal_colors(void) {
    char path[256];
    const char *home = getenv("HOME");
    if (!home) return;
    snprintf(path, sizeof(path), "%s/.cache/wal/colors-waybar.css", home);
    struct stat st;
    if (stat(path, &st) != 0 || st.st_mtime == last_wal_mtime) return;
    last_wal_mtime = st.st_mtime;

    FILE *f = fopen(path, "r");
    if (!f) return;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        char name[64], hex[32];
        if (sscanf(line, "@define-color %63s %31[^;];", name, hex) == 2) {
            if (strcmp(name, "background") == 0) col_bg = parse_hex(hex, col_bg);
            else if (strcmp(name, "foreground") == 0) col_fg = parse_hex(hex, col_fg);
            else if (strcmp(name, "color4") == 0) col_acc1 = parse_hex(hex, col_acc1);
            else if (strcmp(name, "color5") == 0) col_acc2 = parse_hex(hex, col_acc2);
        }
    }
    fclose(f);
}

static void update_cpu_mem(void) {
    FILE *f = fopen("/proc/stat", "r");
    if (f) {
        unsigned long long u, n, s, id, io, irq, sirq, st;
        if (fscanf(f, "cpu %llu %llu %llu %llu %llu %llu %llu %llu",
                   &u, &n, &s, &id, &io, &irq, &sirq, &st) == 8) {
            unsigned long long idle = id + io;
            unsigned long long tot = u + n + s + idle + irq + sirq + st;
            if (prev_total > 0 && tot > prev_total) {
                unsigned long long dt = tot - prev_total;
                unsigned long long di = idle - prev_idle;
                cpu_pct = (int)((dt - di) * 100ULL / dt);
            }
            prev_idle = idle;
            prev_total = tot;
        }
        fclose(f);
    }

    f = fopen("/proc/meminfo", "r");
    if (f) {
        unsigned long long mt = 0, ma = 0;
        char line[128];
        while (fgets(line, sizeof(line), f)) {
            if (sscanf(line, "MemTotal: %llu kB", &mt) == 1) continue;
            if (sscanf(line, "MemAvailable: %llu kB", &ma) == 1) break;
        }
        fclose(f);
        if (mt > 0) {
            unsigned long long used = (mt > ma) ? (mt - ma) : 0;
            mem_used_gb = used / (1024.0 * 1024.0);
            mem_pct = (int)(used * 100ULL / mt);
        }
    }
}

static void update_battery_and_headset(void) {
    bat_pct = -1;
    bat_charging = 0;
    headset_pct = -1;

    FILE *f = fopen("/sys/class/power_supply/BAT0/capacity", "r");
    if (!f) f = fopen("/sys/class/power_supply/BAT1/capacity", "r");
    if (f) {
        fscanf(f, "%d", &bat_pct);
        fclose(f);
    }
    f = fopen("/sys/class/power_supply/BAT0/status", "r");
    if (!f) f = fopen("/sys/class/power_supply/BAT1/status", "r");
    if (f) {
        char st[32] = "";
        if (fgets(st, sizeof(st), f)) {
            bat_charging = (strncmp(st, "Charging", 8) == 0 || strncmp(st, "Full", 4) == 0);
        }
        fclose(f);
    }

    FILE *hp = popen("/home/chezok/.local/bin/headset-battery 2>/dev/null", "r");
    if (hp) {
        char buf[64] = "";
        if (fgets(buf, sizeof(buf), hp)) {
            char *p = strpbrk(buf, "0123456789");
            if (p) headset_pct = atoi(p);
        }
        pclose(hp);
    }
}

static void update_audio_and_media(void) {
    FILE *vp = popen("wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null", "r");
    if (vp) {
        char buf[128] = "";
        if (fgets(buf, sizeof(buf), vp)) {
            double v = 0.0;
            if (sscanf(buf, "Volume: %lf", &v) == 1) {
                vol_pct = (int)round(v * 100.0);
                vol_muted = (strstr(buf, "[MUTED]") != NULL);
            }
        }
        pclose(vp);
    }

    FILE *np = popen("swaync-client -c 2>/dev/null", "r");
    if (np) {
        int c = 0;
        if (fscanf(np, "%d", &c) == 1) notif_cnt = c;
        pclose(np);
    }

    media_playing = 0;
    media_text[0] = '\0';
    FILE *mp = popen("playerctl metadata --format '{{status}}|{{title}}' 2>/dev/null", "r");
    if (mp) {
        char buf[256] = "";
        if (fgets(buf, sizeof(buf), mp)) {
            buf[strcspn(buf, "\r\n")] = '\0';
            char *sep = strchr(buf, '|');
            if (sep) {
                *sep = '\0';
                media_playing = (strcmp(buf, "Playing") == 0);
                char *title = sep + 1;
                if (strlen(title) > 22) {
                    title[21] = '\0';
                    snprintf(media_text, sizeof(media_text), "%s…", title);
                } else if (title[0]) {
                    snprintf(media_text, sizeof(media_text), "%s", title);
                }
            }
        }
        pclose(mp);
    }
}

static void spawn_async(const char *cmd) {
    if (fork() == 0) {
        setsid();
        execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
        _exit(0);
    }
}

static int create_shm_file(off_t size) {
    char name[] = "/vibebar-shm-XXXXXX";
    int fd = memfd_create("vibebar", MFD_CLOEXEC);
    if (fd < 0) {
        fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
        if (fd >= 0) shm_unlink(name);
    }
    if (fd < 0) return -1;
    if (ftruncate(fd, size) < 0) { close(fd); return -1; }
    return fd;
}

static void draw_pill(cairo_t *cr, double x, double y, double w, double h, double r) {
    if (r > h / 2.0) r = h / 2.0;
    cairo_new_sub_path(cr);
    cairo_arc(cr, x + w - r, y + r, r, -M_PI_2, 0);
    cairo_arc(cr, x + w - r, y + h - r, r, 0, M_PI_2);
    cairo_arc(cr, x + r, y + h - r, r, M_PI_2, M_PI);
    cairo_arc(cr, x + r, y + r, r, M_PI, 3 * M_PI_2);
    cairo_close_path(cr);
}

static int measure_text(PangoLayout *layout, const char *txt) {
    pango_layout_set_text(layout, txt, -1);
    int w = 0, h = 0;
    pango_layout_get_pixel_size(layout, &w, &h);
    return w;
}

static void draw_text(cairo_t *cr, PangoLayout *layout, const char *txt, double x, double y, Color c) {
    pango_layout_set_text(layout, txt, -1);
    int w = 0, h = 0;
    pango_layout_get_pixel_size(layout, &w, &h);
    cairo_set_source_rgba(cr, c.r, c.g, c.b, 1.0);
    cairo_move_to(cr, x, y + (height - h) / 2.0);
    pango_cairo_show_layout(cr, layout);
}

static void add_zone(int x1, int x2, const char *act) {
    if (n_zones < 16) {
        zones[n_zones].x1 = x1;
        zones[n_zones].x2 = x2;
        snprintf(zones[n_zones].action, 32, "%s", act);
        n_zones++;
    }
}

static void render_bar(void) {
    if (!configured || !shm || width <= 0) return;

    int stride = width * 4;
    int size = stride * height;
    int fd = create_shm_file(size);
    if (fd < 0) return;

    void *data = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (data == MAP_FAILED) { close(fd); return; }

    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
    struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, width, height, stride, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);

    cairo_surface_t *cs = cairo_image_surface_create_for_data(data, CAIRO_FORMAT_ARGB32, width, height, stride);
    cairo_t *cr = cairo_create(cs);

    /* Прозрачный фон всей панели */
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, 0, 0, 0, 0);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);

    PangoLayout *layout = pango_cairo_create_layout(cr);
    PangoFontDescription *fdesc = pango_font_description_from_string(FONT_DESC);
    pango_layout_set_font_description(layout, fdesc);
    pango_font_description_free(fdesc);

    n_zones = 0;

    /* 1. LEFT ISLAND: Media + Spec + Battery */
    char left_media[128] = "";
    if (media_text[0]) {
        snprintf(left_media, sizeof(left_media), "%s %s", media_playing ? "󰐊" : "󰏤", media_text);
    }
    char left_bat[32] = "";
    if (bat_pct >= 0) {
        snprintf(left_bat, sizeof(left_bat), "%s %d%%", bat_charging ? "󰂄" : "󰁹", bat_pct);
    }

    int mw = left_media[0] ? measure_text(layout, left_media) + (media_playing ? 30 : 0) : 0;
    int bw = left_bat[0] ? measure_text(layout, left_bat) : 0;
    int left_w = ISLAND_PAD_X * 2 + mw + (mw && bw ? 14 : 0) + bw;
    if (left_w > ISLAND_PAD_X * 2) {
        draw_pill(cr, 6, 2, left_w, height - 4, 12);
        cairo_set_source_rgba(cr, col_bg.r, col_bg.g, col_bg.b, 0.86);
        cairo_fill_preserve(cr);
        cairo_set_source_rgba(cr, col_acc1.r, col_acc1.g, col_acc1.b, 0.45);
        cairo_set_line_width(cr, 1.0);
        cairo_stroke(cr);

        int cx = 6 + ISLAND_PAD_X;
        if (left_media[0]) {
            draw_text(cr, layout, left_media, cx, 0, col_fg);
            add_zone(cx - 6, cx + mw + 6, "media");
            cx += measure_text(layout, left_media) + 8;
            if (media_playing) {
                for (int i = 0; i < 6; i++) {
                    double hbar = 4.0 + spec_bars[i] * 12.0;
                    cairo_set_source_rgba(cr, col_acc2.r, col_acc2.g, col_acc2.b, 0.95);
                    cairo_rectangle(cr, cx + i * 4, (height - hbar) / 2.0, 2.5, hbar);
                    cairo_fill(cr);
                }
                cx += 28;
            }
            if (bw) cx += 6;
        }
        if (left_bat[0]) {
            draw_text(cr, layout, left_bat, cx, 0, (bat_pct <= 20 && !bat_charging) ? col_acc1 : col_fg);
        }
    }

    /* 2. CENTER ISLAND: Clock */
    time_t now = time(NULL);
    struct tm *tm = localtime(&now);
    char clock_buf[48];
    strftime(clock_buf, sizeof(clock_buf), "%a %d  %H:%M:%S", tm);
    int cw = measure_text(layout, clock_buf) + ISLAND_PAD_X * 2;
    int cx_start = (width - cw) / 2;
    draw_pill(cr, cx_start, 2, cw, height - 4, 12);
    cairo_set_source_rgba(cr, col_bg.r, col_bg.g, col_bg.b, 0.88);
    cairo_fill_preserve(cr);
    cairo_set_source_rgba(cr, col_acc2.r, col_acc2.g, col_acc2.b, 0.55);
    cairo_set_line_width(cr, 1.0);
    cairo_stroke(cr);
    draw_text(cr, layout, clock_buf, cx_start + ISLAND_PAD_X, 0, col_fg);

    /* 3. RIGHT ISLAND: RAM | Headset | CPU | Vol | Notif */
    char r_mem[32], r_hs[24] = "", r_cpu[24], r_vol[24], r_not[24];
    snprintf(r_mem, sizeof(r_mem), "󰍛 %.1fG", mem_used_gb);
    if (headset_pct >= 0) snprintf(r_hs, sizeof(r_hs), "󰋋 %d%%", headset_pct);
    snprintf(r_cpu, sizeof(r_cpu), "󰻠 %d%%", cpu_pct);
    snprintf(r_vol, sizeof(r_vol), "%s %d%%", vol_muted ? "󰝟" : "󰕾", vol_pct);
    snprintf(r_not, sizeof(r_not), notif_cnt > 0 ? "󰂚 %d" : "󰂜", notif_cnt);

    int w_mem = measure_text(layout, r_mem);
    int w_hs  = r_hs[0] ? measure_text(layout, r_hs) : 0;
    int w_cpu = measure_text(layout, r_cpu);
    int w_vol = measure_text(layout, r_vol);
    int w_not = measure_text(layout, r_not);
    int rw = ISLAND_PAD_X * 2 + w_mem + 12 + (w_hs ? w_hs + 12 : 0) + w_cpu + 12 + w_vol + 12 + w_not;
    int rx = width - 6 - rw;

    draw_pill(cr, rx, 2, rw, height - 4, 12);
    cairo_set_source_rgba(cr, col_bg.r, col_bg.g, col_bg.b, 0.86);
    cairo_fill_preserve(cr);
    cairo_set_source_rgba(cr, col_acc1.r, col_acc1.g, col_acc1.b, 0.45);
    cairo_set_line_width(cr, 1.0);
    cairo_stroke(cr);

    int cur = rx + ISLAND_PAD_X;
    draw_text(cr, layout, r_mem, cur, 0, col_fg);
    add_zone(cur - 4, cur + w_mem + 4, "sysmon");
    cur += w_mem + 12;

    if (w_hs) {
        draw_text(cr, layout, r_hs, cur, 0, col_acc2);
        cur += w_hs + 12;
    }

    draw_text(cr, layout, r_cpu, cur, 0, col_fg);
    add_zone(cur - 4, cur + w_cpu + 4, "sysmon");
    cur += w_cpu + 12;

    draw_text(cr, layout, r_vol, cur, 0, vol_muted ? col_acc1 : col_fg);
    add_zone(cur - 6, cur + w_vol + 6, "volume");
    cur += w_vol + 12;

    draw_text(cr, layout, r_not, cur, 0, notif_cnt > 0 ? col_acc2 : col_fg);
    add_zone(cur - 6, cur + w_not + 10, "notif");

    g_object_unref(layout);
    cairo_destroy(cr);
    cairo_surface_destroy(cs);
    munmap(data, size);

    wl_surface_attach(surface, buf, 0, 0);
    wl_surface_damage_buffer(surface, 0, 0, width, height);
    wl_surface_commit(surface);
    wl_display_flush(wl_disp);
    /* Освободим буфер по событию release или сразу если нужно */
    wl_buffer_destroy(buf);
}

/* Wayland Callbacks */
static void ls_configure(void *d, struct zwlr_layer_surface_v1 *s, uint32_t serial, uint32_t w, uint32_t h) {
    (void)d;
    if (w > 0) width = (int)w;
    if (h > 0) height = (int)h;
    zwlr_layer_surface_v1_ack_configure(s, serial);
    configured = 1;
    render_bar();
}
static void ls_closed(void *d, struct zwlr_layer_surface_v1 *s) { (void)d; (void)s; running = 0; }
static const struct zwlr_layer_surface_v1_listener ls_listener = { .configure = ls_configure, .closed = ls_closed };

static void ptr_enter(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y) {
    (void)d;(void)p;(void)s;(void)sf; ptr_x = wl_fixed_to_double(x); ptr_y = wl_fixed_to_double(y);
}
static void ptr_leave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf) { (void)d;(void)p;(void)s;(void)sf; }
static void ptr_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d;(void)p;(void)t; ptr_x = wl_fixed_to_double(x); ptr_y = wl_fixed_to_double(y);
}
static void ptr_button(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t btn, uint32_t state) {
    (void)d;(void)p;(void)s;(void)t;
    if (state != WL_POINTER_BUTTON_STATE_PRESSED) return;
    int px = (int)ptr_x;
    for (int i = 0; i < n_zones; i++) {
        if (px >= zones[i].x1 && px <= zones[i].x2) {
            if (strcmp(zones[i].action, "media") == 0) {
                spawn_async(btn == 272 ? "playerctl play-pause" : "playerctl next");
            } else if (strcmp(zones[i].action, "volume") == 0) {
                spawn_async(btn == 272 ? "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle" : "pavucontrol");
            } else if (strcmp(zones[i].action, "notif") == 0) {
                spawn_async("swaync-client -t -sw");
            } else if (strcmp(zones[i].action, "sysmon") == 0) {
                spawn_async("footclient -e btop");
            }
            break;
        }
    }
}
static void ptr_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t val) {
    (void)d;(void)p;(void)t;
    if (axis != WL_POINTER_AXIS_VERTICAL_SCROLL) return;
    double dv = wl_fixed_to_double(val);
    int px = (int)ptr_x;
    for (int i = 0; i < n_zones; i++) {
        if (px >= zones[i].x1 && px <= zones[i].x2) {
            if (strcmp(zones[i].action, "volume") == 0) {
                spawn_async(dv < 0 ? "wpctl set-volume -l 1 @DEFAULT_AUDIO_SINK@ 5%+" : "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-");
            } else if (strcmp(zones[i].action, "media") == 0) {
                spawn_async(dv < 0 ? "playerctl previous" : "playerctl next");
            }
            break;
        }
    }
}
static void ptr_frame(void *d, struct wl_pointer *p) { (void)d;(void)p; }
static void ptr_axis_src(void *d, struct wl_pointer *p, uint32_t s) { (void)d;(void)p;(void)s; }
static void ptr_axis_stop(void *d, struct wl_pointer *p, uint32_t t, uint32_t a) { (void)d;(void)p;(void)t;(void)a; }
static void ptr_axis_disc(void *d, struct wl_pointer *p, uint32_t a, int32_t dsc) { (void)d;(void)p;(void)a;(void)dsc; }

static const struct wl_pointer_listener ptr_listener = {
    .enter = ptr_enter, .leave = ptr_leave, .motion = ptr_motion,
    .button = ptr_button, .axis = ptr_axis, .frame = ptr_frame,
    .axis_source = ptr_axis_src, .axis_stop = ptr_axis_stop, .axis_discrete = ptr_axis_disc
};

static void seat_caps(void *d, struct wl_seat *s, uint32_t caps) {
    (void)d;
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !pointer) {
        pointer = wl_seat_get_pointer(s);
        wl_pointer_add_listener(pointer, &ptr_listener, NULL);
    }
}
static void seat_name(void *d, struct wl_seat *s, const char *n) { (void)d;(void)s;(void)n; }
static const struct wl_seat_listener seat_listener = { .capabilities = seat_caps, .name = seat_name };

static void reg_global(void *d, struct wl_registry *r, uint32_t id, const char *iface, uint32_t ver) {
    (void)d; (void)ver;
    if (strcmp(iface, wl_compositor_interface.name) == 0)
        compositor = wl_registry_bind(r, id, &wl_compositor_interface, 4);
    else if (strcmp(iface, wl_shm_interface.name) == 0)
        shm = wl_registry_bind(r, id, &wl_shm_interface, 1);
    else if (strcmp(iface, zwlr_layer_shell_v1_interface.name) == 0)
        layer_shell = wl_registry_bind(r, id, &zwlr_layer_shell_v1_interface, 1);
    else if (strcmp(iface, wl_seat_interface.name) == 0) {
        seat = wl_registry_bind(r, id, &wl_seat_interface, 5);
        wl_seat_add_listener(seat, &seat_listener, NULL);
    }
}
static void reg_rem(void *d, struct wl_registry *r, uint32_t id) { (void)d;(void)r;(void)id; }
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_rem };

static void on_sig(int s) { (void)s; running = 0; }

int main(void) {
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);
    signal(SIGCHLD, SIG_IGN);

    wl_disp = wl_display_connect(NULL);
    if (!wl_disp) { fprintf(stderr, "Failed to connect Wayland\n"); return 1; }

    struct wl_registry *reg = wl_display_get_registry(wl_disp);
    wl_registry_add_listener(reg, &reg_listener, NULL);
    wl_display_roundtrip(wl_disp);

    if (!compositor || !shm || !layer_shell) {
        fprintf(stderr, "Missing required Wayland globals (compositor/shm/layer_shell)\n");
        return 1;
    }

    surface = wl_compositor_create_surface(compositor);
    layer_surface = zwlr_layer_shell_v1_get_layer_surface(
        layer_shell, surface, NULL, ZWLR_LAYER_SHELL_V1_LAYER_TOP, "vibebar"
    );
    zwlr_layer_surface_v1_set_size(layer_surface, 0, BAR_H);
    zwlr_layer_surface_v1_set_anchor(layer_surface,
        ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP |
        ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT |
        ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    zwlr_layer_surface_v1_set_exclusive_zone(layer_surface, BAR_H);
    zwlr_layer_surface_v1_add_listener(layer_surface, &ls_listener, NULL);
    wl_surface_commit(surface);

    reload_wal_colors();
    update_cpu_mem();
    update_battery_and_headset();
    update_audio_and_media();
    wl_display_roundtrip(wl_disp);

    int wl_fd = wl_display_get_fd(wl_disp);
    int tick = 0;
    while (running) {
        while (wl_display_prepare_read(wl_disp) != 0) wl_display_dispatch_pending(wl_disp);
        wl_display_flush(wl_disp);

        /* Если музыка играет — 120мс шаг для мини-спектра, если тишина — 1000мс (0% CPU!) */
        int timeout_ms = media_playing ? 120 : 1000;
        struct pollfd pfd = { .fd = wl_fd, .events = POLLIN };
        int ret = poll(&pfd, 1, timeout_ms);
        if (ret > 0) {
            wl_display_read_events(wl_disp);
            wl_display_dispatch_pending(wl_disp);
        } else {
            wl_display_cancel_read(wl_disp);
        }

        if (media_playing) {
            spec_phase++;
            for (int i = 0; i < 6; i++) {
                spec_bars[i] = 0.2 + 0.8 * fabs(sin(spec_phase * 0.45 + i * 0.9));
            }
            if (tick % 8 == 0) {
                update_audio_and_media();
                update_cpu_mem();
            }
            if (tick % 40 == 0) {
                reload_wal_colors();
                update_battery_and_headset();
            }
        } else {
            reload_wal_colors();
            update_cpu_mem();
            update_audio_and_media();
            if (tick % 5 == 0) update_battery_and_headset();
        }
        tick++;
        render_bar();
    }

    return 0;
}
