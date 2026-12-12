#define _GNU_SOURCE
#include <libudev.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static void handle_device(struct udev_device *dev) {
    const char *action = udev_device_get_action(dev);
    if (!action || strcmp(action, "add") != 0) return;

    const char *devnode = udev_device_get_devnode(dev);
    const char *usage = udev_device_get_property_value(dev, "ID_FS_USAGE");
    const char *ignore = udev_device_get_property_value(dev, "UDISKS_IGNORE");
    const char *hint = udev_device_get_property_value(dev, "ID_BUS");
    if (!devnode || !usage || strcmp(usage, "filesystem") != 0) return;
    if (ignore && strcmp(ignore, "1") == 0) return;
    if (!hint || (strcmp(hint, "usb") != 0 && strcmp(hint, "mmc") != 0)) return;

    pid_t pid = fork();
    if (pid == 0) {
        execlp("udisksctl", "udisksctl", "mount", "-b", devnode, "--no-user-interaction", (char *)NULL);
        _exit(1);
    }
    if (pid > 0) {
        int st = 0;
        waitpid(pid, &st, 0);
        if (WIFEXITED(st) && WEXITSTATUS(st) == 0) {
            pid_t npid = fork();
            if (npid == 0) {
                char msg[256];
                snprintf(msg, sizeof(msg), "Подключено: %s", devnode);
                execlp("notify-send", "notify-send", "-a", "USB", "-t", "2500", "Диск смонтирован", msg, (char *)NULL);
                _exit(0);
            }
            if (npid > 0) waitpid(npid, NULL, 0);
        }
    }
}

int main(void) {
    struct udev *udev = udev_new();
    if (!udev) return 1;
    struct udev_monitor *mon = udev_monitor_new_from_netlink(udev, "udev");
    if (!mon) return 1;
    udev_monitor_filter_add_match_subsystem_devtype(mon, "block", "partition");
    udev_monitor_enable_receiving(mon);

    int fd = udev_monitor_get_fd(mon);
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    while (poll(&pfd, 1, -1) > 0) {
        if (pfd.revents & POLLIN) {
            struct udev_device *dev = udev_monitor_receive_device(mon);
            if (dev) {
                handle_device(dev);
                udev_device_unref(dev);
            }
        }
    }
    udev_monitor_unref(mon);
    udev_unref(udev);
    return 0;
}
