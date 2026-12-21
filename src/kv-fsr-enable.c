/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Turn on the Kindle Voyage pressure-sensitive page-turn keys.
 *
 * The driver is drivers/input/keyboard/fsr_keypad.c. Its event_enable flag
 * starts false (fsr_keypad.c:2255) and the only way to set it is
 * KEYPAD_IOCTL_EVENT_ENABLE on /dev/keypad -- a misc device, minor 167, name
 * "keypad" (fsr_keypad.c:1288-1293). There is no sysfs attribute for it: the
 * attribute inventory the v4 probe took lists adc, app_ver, cal_data_valid,
 * calib_data, debug, device_mode, haponup, hw_reset, i2c_toggle_recovery,
 * irq, key_mapping, mcu_cmd, mcu_firmware, mcu_set_pin, mcu_test_simple_cmd,
 * pressure, reg, repeat and reprogram_bootloader, and no enable of any kind.
 * An init rc `write` to a sysfs path therefore cannot turn the keys on, which
 * is why this program exists.
 *
 * The ioctl numbers come from include/linux/lab126_keypad.h:
 *
 *   #define KEYPAD_MAGIC_NUMBER     'B'
 *   #define KEYPAD_IOCTL_EVENT_ENABLE _IOW(KEYPAD_MAGIC_NUMBER, 0x03, uint32_t)
 *
 * and the argument is read with copy_from_user(&enable, argp, sizeof(int))
 * (fsr_keypad.c:1220-1229), so a pointer to an int holding 1 is what is
 * passed.
 *
 * enable_prev and enable_next already default to true (fsr_keypad.c:2253-2254)
 * and touch_active defaults to false (fsr_keypad.c:2256); neither is touched
 * here. key_mapping already reads "104d 109d 104d 109d" on a live device, so
 * no key map is written either.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define KEYPAD_MAGIC_NUMBER 'B'
#define KEYPAD_IOCTL_EVENT_ENABLE _IOW(KEYPAD_MAGIC_NUMBER, 0x03, uint32_t)

#define PATH_DEV_KEYPAD "/dev/keypad"
/* The node is created by misc_register() inside insmod, but the trigger that
 * starts this service and the node itself are different events; a short wait
 * costs nothing and removes a race that would otherwise be a boot-time coin
 * toss. */
#define ATTEMPTS 40
#define DELAY_US 100000

int main(void)
{
    int fd = -1, i;
    int enable = 1;

    for (i = 0; i < ATTEMPTS; ++i) {
        fd = open(PATH_DEV_KEYPAD, O_RDWR | O_CLOEXEC);
        if (fd >= 0)
            break;
        if (errno != ENOENT && errno != ENODEV && errno != EACCES) {
            fprintf(stderr, "kv-fsr-enable: open %s: %s\n", PATH_DEV_KEYPAD, strerror(errno));
            return 1;
        }
        usleep(DELAY_US);
    }
    if (fd < 0) {
        fprintf(stderr, "kv-fsr-enable: %s never appeared after %d attempts\n",
                PATH_DEV_KEYPAD, ATTEMPTS);
        return 1;
    }
    if (ioctl(fd, KEYPAD_IOCTL_EVENT_ENABLE, &enable) < 0) {
        fprintf(stderr, "kv-fsr-enable: KEYPAD_IOCTL_EVENT_ENABLE: %s\n", strerror(errno));
        close(fd);
        return 1;
    }
    close(fd);
    printf("kv-fsr-enable: pressure keys enabled\n");
    return 0;
}
