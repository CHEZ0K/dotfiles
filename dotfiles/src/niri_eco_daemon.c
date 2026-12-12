#define _GNU_SOURCE
#include <ctype.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

/* Минималистичный контроллер mpvpaper по событиям Niri:
 * ставит mpvpaper на паузу (SIGSTOP), когда активный воркспейс занят окнами,
 * и мгновенно продолжает (SIGCONT), когда воркспейс пуст (0% GPU/CPU в работе). */

static int mpvpaper_paused = 0;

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

static int active_ws_has_windows(void) {
    FILE *fp = popen("niri msg --json workspaces 2>/dev/null", "r");
    if (!fp) return 0;
    char *json = malloc(65536);
    if (!json) { pclose(fp); return 0; }
    size_t n = fread(json, 1, 65535, fp);
    json[n] = '\0';
    pclose(fp);

    long active_ws_id = -1;
    const char *p = json;
    while ((p = strstr(p, "\"is_active\":true")) != NULL) {
        /* ищем назад "id": */
        const char *obj = p;
        while (obj > json && *obj != '{') obj--;
        const char *idp = strstr(obj, "\"id\":");
        if (idp && idp < p + 200) {
            active_ws_id = strtol(idp + 5, NULL, 10);
            break;
        }
        p += 16;
    }
    free(json);
    if (active_ws_id < 0) return 0;

    fp = popen("niri msg --json windows 2>/dev/null", "r");
    if (!fp) return 0;
    char *wjson = malloc(262144);
    if (!wjson) { pclose(fp); return 0; }
    n = fread(wjson, 1, 262143, fp);
    wjson[n] = '\0';
    pclose(fp);

    char needle[64];
    snprintf(needle, sizeof(needle), "\"workspace_id\":%ld", active_ws_id);
    int found = 0;
    const char *wp = wjson;
    while ((wp = strstr(wp, needle)) != NULL) {
        char next = wp[strlen(needle)];
        if (!isdigit((unsigned char)next)) {
            /* не считаем cavaunderbar за полноценное окно */
            const char *obj = wp;
            while (obj > wjson && *obj != '{') obj--;
            if (!strstr(obj, "cavaunderbar") || strstr(obj, "cavaunderbar") > wp + 300) {
                found = 1;
                break;
            }
        }
        wp += strlen(needle);
    }
    free(wjson);
    return found;
}

static void sync_state(void) {
    int busy = active_ws_has_windows();
    if (busy && !mpvpaper_paused) {
        signal_mpvpaper(SIGSTOP);
        mpvpaper_paused = 1;
    } else if (!busy && mpvpaper_paused) {
        signal_mpvpaper(SIGCONT);
        mpvpaper_paused = 0;
    }
}

int main(void) {
    sync_state();
    FILE *ev = popen("niri msg --json event-stream 2>/dev/null", "r");
    if (!ev) return 1;
    char line[8192];
    while (fgets(line, sizeof(line), ev)) {
        if (strstr(line, "WorkspaceActivated") ||
            strstr(line, "WindowOpenedOrChanged") ||
            strstr(line, "WindowClosed") ||
            strstr(line, "WindowsChanged") ||
            strstr(line, "WorkspacesChanged")) {
            sync_state();
        }
    }
    pclose(ev);
    return 0;
}
