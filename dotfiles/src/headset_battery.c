#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int read_int_file(const char *path, int *out) {
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    int ok = (fscanf(f, "%d", out) == 1);
    fclose(f);
    return ok;
}

int main(void) {
    /* 1. Быстрая проверка /sys/class/power_supply/ (0 процессов, < 0.05 ms) */
    DIR *d = opendir("/sys/class/power_supply");
    if (d) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL) {
            if (ent->d_name[0] == '.') continue;
            if (strncmp(ent->d_name, "BAT", 3) == 0 || strncmp(ent->d_name, "ADP", 3) == 0 ||
                strncmp(ent->d_name, "AC", 2) == 0) {
                continue;
            }
            char path[512];
            int cap = -1;
            snprintf(path, sizeof(path), "/sys/class/power_supply/%s/capacity", ent->d_name);
            if (read_int_file(path, &cap) && cap >= 0 && cap <= 100) {
                closedir(d);
                printf("󰋋 %d%%\n", cap);
                return 0;
            }
        }
        closedir(d);
    }

    /* 2. Быстрый fallback на upower -d (только если подключены BT-устройства) */
    if (access("/sys/class/bluetooth/hci0", F_OK) == 0) {
        FILE *fp = popen("upower -d 2>/dev/null", "r");
        if (fp) {
            char line[512];
            int in_headset = 0;
            while (fgets(line, sizeof(line), fp)) {
                if (strncmp(line, "Device:", 7) == 0) {
                    in_headset = (strstr(line, "headset") || strstr(line, "headphone") ||
                                  strstr(line, "earphone") || strstr(line, "dev_")) &&
                                 !strstr(line, "battery_BAT");
                } else if (in_headset) {
                    int pct = -1;
                    if (sscanf(line, " percentage: %d%%", &pct) == 1 && pct >= 0) {
                        pclose(fp);
                        printf("󰋋 %d%%\n", pct);
                        return 0;
                    }
                }
            }
            pclose(fp);
        }
    }
    return 0;
}
