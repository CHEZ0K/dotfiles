#define _GNU_SOURCE
#include <ctype.h>
#include <fcntl.h>
#include <glob.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <unistd.h>

/* Объединённый C-демон (~1.5 МБ RSS, 0.0% CPU):
 * 1) Ставит mpvpaper на паузу (SIGSTOP), когда активный воркспейс занят окнами,
 *    и продолжает (SIGCONT), когда воркспейс пуст.
 * 2) Синхронизирует cavaunderbar с активным воркспейсом и скрывает в fullscreen. */

#define APP_CLASS "cavaunderbar"
#define STATE_FILE "/tmp/cava_underbar_status"
#define HIDDEN_FILE "/tmp/cava_underbar_hidden_by_fs"
#define LOCK_FILE "/tmp/niri_eco_daemon.lock"

typedef struct { long id; int idx; } WsEntry;
static WsEntry ws_map[64];
static int ws_count = 0;
static long active_ws_id = -1;
static long cava_id = -1;
static long cava_ws_id = -1;
static int is_fullscreen = 0;
static int mpvpaper_paused = 0;

static void ensure_niri_socket(void) {
    if (getenv("NIRI_SOCKET")) return;
    char pat[128];
    snprintf(pat, sizeof(pat), "/run/user/%d/niri.*.sock", getuid());
    glob_t g;
    if (glob(pat, 0, NULL, &g) == 0 && g.gl_pathc > 0) {
        setenv("NIRI_SOCKET", g.gl_pathv[g.gl_pathc - 1], 1);
    }
    globfree(&g);
}

static char *run_cmd_out(const char *cmd, size_t max_sz) {
    FILE *fp = popen(cmd, "r");
    if (!fp) return NULL;
    char *buf = malloc(max_sz);
    if (!buf) { pclose(fp); return NULL; }
    size_t n = fread(buf, 1, max_sz - 1, fp);
    buf[n] = '\0';
    pclose(fp);
    return buf;
}

static void signal_mpvpaper(int sig) {
    FILE *fp = popen("pgrep -x mpvpaper", "r");
    if (!fp) return;
    char buf[64];
    while (fgets(buf, sizeof(buf), fp)) {
        pid_t pid = (pid_t)strtol(buf, NULL, 10);
        if (pid > 1) kill(pid, sig);
    }
    pclose(fp);
}

static void move_cava(long win_id, int target_idx) {
    pid_t pid = fork();
    if (pid == 0) {
        char wid[32], tidx[32];
        snprintf(wid, sizeof(wid), "%ld", win_id);
        snprintf(tidx, sizeof(tidx), "%d", target_idx);
        int dn = open("/dev/null", O_WRONLY);
        if (dn >= 0) { dup2(dn, 1); dup2(dn, 2); close(dn); }
        execlp("niri", "niri", "msg", "action", "move-window-to-workspace",
               "--window-id", wid, "--focus", "false", tidx, (char *)NULL);
        _exit(1);
    }
    if (pid > 0) waitpid(pid, NULL, 0);
}

static void run_cava_mgr(const char *arg) {
    pid_t pid = fork();
    if (pid == 0) {
        int dn = open("/dev/null", O_WRONLY);
        if (dn >= 0) { dup2(dn, 1); dup2(dn, 2); close(dn); }
        execl("/home/chezok/.local/bin/cava_manager.sh", "cava_manager.sh", arg, (char *)NULL);
        _exit(1);
    }
    if (pid > 0) waitpid(pid, NULL, 0);
}

static int find_ws_idx(long id) {
    for (int i = 0; i < ws_count; i++) {
        if (ws_map[i].id == id) return ws_map[i].idx;
    }
    return -1;
}

static void parse_workspaces(const char *json) {
    ws_count = 0;
    const char *p = json;
    while ((p = strstr(p, "\"id\":")) != NULL && ws_count < 64) {
        long id = strtol(p + 5, NULL, 10);
        const char *idxp = strstr(p, "\"idx\":");
        const char *actp = strstr(p, "\"is_active\":true");
        const char *next_id = strstr(p + 5, "\"id\":");
        if (idxp && (!next_id || idxp < next_id)) {
            ws_map[ws_count].id = id;
            ws_map[ws_count].idx = (int)strtol(idxp + 6, NULL, 10);
            ws_count++;
        }
        if (actp && (!next_id || actp < next_id)) active_ws_id = id;
        p += 5;
    }
}

static void parse_windows_and_eco(const char *json) {
    cava_id = -1;
    cava_ws_id = -1;
    const char *p = strstr(json, "\"app_id\":\"" APP_CLASS "\"");
    if (p) {
        const char *obj = p;
        while (obj > json && *obj != '{') obj--;
        const char *idp = strstr(obj, "\"id\":");
        const char *wsp = strstr(obj, "\"workspace_id\":");
        if (idp && idp < p + 250) cava_id = strtol(idp + 5, NULL, 10);
        if (wsp && wsp < p + 250) cava_ws_id = strtol(wsp + 15, NULL, 10);
    }

    int busy = 0;
    if (active_ws_id >= 0) {
        char needle[64];
        snprintf(needle, sizeof(needle), "\"workspace_id\":%ld", active_ws_id);
        const char *wp = json;
        while ((wp = strstr(wp, needle)) != NULL) {
            if (!isdigit((unsigned char)wp[strlen(needle)])) {
                const char *obj = wp;
                while (obj > json && *obj != '{') obj--;
                const char *cav = strstr(obj, APP_CLASS);
                if (!cav || cav > wp + 300) { busy = 1; break; }
            }
            wp += strlen(needle);
        }
    }
    if (busy && !mpvpaper_paused) { signal_mpvpaper(SIGSTOP); mpvpaper_paused = 1; }
    else if (!busy && mpvpaper_paused) { signal_mpvpaper(SIGCONT); mpvpaper_paused = 0; }
}

static void refresh_all(void) {
    char *ws = run_cmd_out("niri msg --json workspaces 2>/dev/null", 65536);
    if (ws) { parse_workspaces(ws); free(ws); }
    char *wins = run_cmd_out("niri msg --json windows 2>/dev/null", 262144);
    if (wins) { parse_windows_and_eco(wins); free(wins); }
}

static int read_flag(const char *path, int def) {
    FILE *f = fopen(path, "r");
    if (!f) return def;
    int v = def;
    if (fscanf(f, "%d", &v) != 1) v = def;
    fclose(f);
    return v;
}

static void write_flag(const char *path, const char *val) {
    FILE *f = fopen(path, "w");
    if (f) { fputs(val, f); fclose(f); }
}

static void check_fs(void) {
    char *out = run_cmd_out("niri msg --json focused-window 2>/dev/null", 32768);
    if (!out) return;
    int fs = (strstr(out, "\"is_fullscreen\":true") != NULL);
    free(out);
    if (fs != is_fullscreen) {
        is_fullscreen = fs;
        if (read_flag(STATE_FILE, 1) == 1) {
            if (is_fullscreen) {
                run_cava_mgr("stop");
                write_flag(HIDDEN_FILE, "1");
            } else if (read_flag(HIDDEN_FILE, 0) == 1) {
                run_cava_mgr("start");
                write_flag(HIDDEN_FILE, "0");
            }
        }
    }
}

int main(void) {
    ensure_niri_socket();
    if (!getenv("NIRI_SOCKET")) return 0;

    int lfd = open(LOCK_FILE, O_CREAT | O_WRONLY, 0644);
    if (lfd < 0 || flock(lfd, LOCK_EX | LOCK_NB) != 0) return 0;

    refresh_all();
    if (cava_id >= 0 && active_ws_id >= 0 && cava_ws_id != active_ws_id) {
        int tidx = find_ws_idx(active_ws_id);
        if (tidx >= 0) { cava_ws_id = active_ws_id; move_cava(cava_id, tidx); }
    }

    FILE *ev = popen("niri msg --json event-stream 2>/dev/null", "r");
    if (!ev) return 1;
    char *line = malloc(524288);
    if (!line) { pclose(ev); return 1; }

    while (fgets(line, 524288, ev)) {
        if (strstr(line, "\"WorkspaceActivated\"")) {
            const char *idp = strstr(line, "\"id\":");
            if (idp) active_ws_id = strtol(idp + 5, NULL, 10);
            refresh_all();
            if (cava_id >= 0 && active_ws_id >= 0 && cava_ws_id != active_ws_id) {
                int tidx = find_ws_idx(active_ws_id);
                if (tidx >= 0) { cava_ws_id = active_ws_id; move_cava(cava_id, tidx); }
            }
        } else if (strstr(line, "\"WorkspacesChanged\"")) {
            parse_workspaces(line);
            if (cava_id >= 0 && active_ws_id >= 0 && cava_ws_id != active_ws_id) {
                int tidx = find_ws_idx(active_ws_id);
                if (tidx >= 0) { cava_ws_id = active_ws_id; move_cava(cava_id, tidx); }
            }
        } else if (strstr(line, "\"WindowsChanged\"")) {
            parse_windows_and_eco(line);
            if (cava_id >= 0 && active_ws_id >= 0 && cava_ws_id != active_ws_id) {
                int tidx = find_ws_idx(active_ws_id);
                if (tidx >= 0) { cava_ws_id = active_ws_id; move_cava(cava_id, tidx); }
            }
            check_fs();
        } else if (strstr(line, "\"WindowOpenedOrChanged\"") || strstr(line, "\"WindowFocusChanged\"")) {
            check_fs();
        }
    }
    free(line);
    pclose(ev);
    return 0;
}
