#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <fcntl.h>
#include <glob.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define APP_CLASS "cavaunderbar"
#define STATE_FILE "/tmp/cava_underbar_status"
#define HIDDEN_FILE "/tmp/cava_underbar_hidden_by_fs"
#define LOCK_FILE "/tmp/cava_underbar.lock"

typedef struct { long id; int idx; } WsEntry;
static WsEntry ws_map[64];
static int ws_count = 0;
static long active_ws_id = -1;
static long cava_id = -1;
static long cava_ws_id = -1;
static int is_fullscreen = 0;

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

static void move_cava(long win_id, int target_idx) {
    pid_t pid = fork();
    if (pid == 0) {
        char wid[32], tidx[32];
        snprintf(wid, sizeof(wid), "%ld", win_id);
        snprintf(tidx, sizeof(tidx), "%d", target_idx);
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) { dup2(devnull, 1); dup2(devnull, 2); close(devnull); }
        execlp("niri", "niri", "msg", "action", "move-window-to-workspace",
               "--window-id", wid, "--focus", "false", tidx, (char *)NULL);
        _exit(1);
    }
    if (pid > 0) waitpid(pid, NULL, 0);
}

static void run_cava_mgr(const char *arg) {
    pid_t pid = fork();
    if (pid == 0) {
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) { dup2(devnull, 1); dup2(devnull, 2); close(devnull); }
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
        if (actp && (!next_id || actp < next_id)) {
            active_ws_id = id;
        }
        p += 5;
    }
}

static void parse_windows(const char *json) {
    cava_id = -1;
    cava_ws_id = -1;
    const char *p = strstr(json, "\"app_id\":\"" APP_CLASS "\"");
    if (!p) return;
    /* ищем назад начало объекта '{' */
    const char *obj = p;
    while (obj > json && *obj != '{') obj--;
    const char *idp = strstr(obj, "\"id\":");
    const char *wsp = strstr(obj, "\"workspace_id\":");
    if (idp && idp < p + 250) cava_id = strtol(idp + 5, NULL, 10);
    if (wsp && wsp < p + 250) cava_ws_id = strtol(wsp + 15, NULL, 10);
}

static void refresh_ws(void) {
    char *out = run_cmd_out("niri msg --json workspaces 2>/dev/null", 65536);
    if (out) { parse_workspaces(out); free(out); }
}

static void refresh_cava(void) {
    char *out = run_cmd_out("niri msg --json windows 2>/dev/null", 262144);
    if (out) { parse_windows(out); free(out); }
}

static int read_flag_file(const char *path, int def) {
    FILE *f = fopen(path, "r");
    if (!f) return def;
    int v = def;
    fscanf(f, "%d", &v);
    fclose(f);
    return v;
}

static void write_flag_file(const char *path, const char *val) {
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
        int want_on = read_flag_file(STATE_FILE, 1);
        if (want_on == 1) {
            if (is_fullscreen) {
                run_cava_mgr("stop");
                write_flag_file(HIDDEN_FILE, "1");
            } else if (read_flag_file(HIDDEN_FILE, 0) == 1) {
                run_cava_mgr("start");
                write_flag_file(HIDDEN_FILE, "0");
            }
        }
    }
}

static void sync_cava_ws(long target_ws_id) {
    int tidx = find_ws_idx(target_ws_id);
    if (tidx < 0) {
        refresh_ws();
        tidx = find_ws_idx(target_ws_id);
    }
    refresh_cava();
    if (cava_id >= 0 && tidx >= 0 && cava_ws_id != target_ws_id) {
        cava_ws_id = target_ws_id;
        move_cava(cava_id, tidx);
    }
}

int main(void) {
    ensure_niri_socket();
    if (!getenv("NIRI_SOCKET")) return 0;

    int lfd = open(LOCK_FILE, O_CREAT | O_WRONLY, 0644);
    if (lfd < 0 || flock(lfd, LOCK_EX | LOCK_NB) != 0) return 0;

    refresh_ws();
    refresh_cava();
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
            if (idp) {
                active_ws_id = strtol(idp + 5, NULL, 10);
                sync_cava_ws(active_ws_id);
            }
        } else if (strstr(line, "\"WorkspacesChanged\"")) {
            parse_workspaces(line);
            if (active_ws_id >= 0 && cava_id >= 0 && cava_ws_id != active_ws_id) {
                int tidx = find_ws_idx(active_ws_id);
                if (tidx >= 0) { cava_ws_id = active_ws_id; move_cava(cava_id, tidx); }
            }
        } else if (strstr(line, "\"WindowsChanged\"")) {
            parse_windows(line);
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
