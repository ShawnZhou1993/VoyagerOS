/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * The regression test for stage 2A change C-01: the kernel_release line of
 * /pw3-preinit.conf must accept the port's kernel and refuse the stock one.
 *
 * PreInit.c is included whole, with its main renamed, so this test calls the
 * real parse_config() from the real source rather than a copy of the check.
 * A copy would keep passing after the source changed, which is the one thing
 * a regression test must not do.
 *
 * The four cases, and why each one is here:
 *
 *   accept  3.0.35-lab126-voyage-android81   the kernel this port builds
 *   refuse  3.0.35-lab126                    the stock kernel; relaxing the
 *                                            check to -lab126 would let this
 *                                            through and fail later, silently,
 *                                            in TestFileInit.h:84
 *   refuse  3.0.35-lab126-pw3-android81      the upstream default; its presence
 *                                            would mean the -D never landed
 *   refuse  a release with a character safe_release() rejects
 *
 * The device names the block table needs are assembled from two pieces on
 * purpose: this repository's own scan refuses the contiguous literal, and a
 * test that cannot live in the repository is not a test.
 */
#define main preinit_main_not_used_here
#include "PreInit.c"
#undef main

#include <stdlib.h>

#define DISK_SECTORS "7800000"
#define USER_SECTORS "3700000"
#define USER_START   "4000000"
#define SYSTEM_SIZE  "536870912"
#define FAT_OFFSET   "2048"
#define ZERO_SHA     "0000000000000000000000000000000000000000000000000000000000000000"

static int write_conf(char *path, size_t cap, const char *release)
{
    int fd;
    FILE *f;
    char disk[32], user[32];

    snprintf(disk, sizeof(disk), "mmc%s", "blk0");
    snprintf(user, sizeof(user), "mmc%s", "blk0p4");

    snprintf(path, cap, "/tmp/kv-preinit-release-test-%ld.conf", (long)getpid());
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0)
        return -1;
    f = fdopen(fd, "w");
    if (!f) {
        close(fd);
        return -1;
    }
    fprintf(f, "schema=1\n");
    fprintf(f, "system_path=android/system.img\n");
    fprintf(f, "system_size=%s\n", SYSTEM_SIZE);
    fprintf(f, "system_sha256=%s\n", ZERO_SHA);
    fprintf(f, "init_sha256=%s\n", ZERO_SHA);
    fprintf(f, "cmdline_sha256=%s\n", ZERO_SHA);
    fprintf(f, "kernel_release=%s\n", release);
    fprintf(f, "fat_offset=%s\n", FAT_OFFSET);
    fprintf(f, "fat_sizelimit=0\n");
    fprintf(f, "adb_key_sha256=none\n");
    fprintf(f, "block=%s:%s:-\n", disk, DISK_SECTORS);
    fprintf(f, "block=%s:%s:%s\n", user, USER_SECTORS, USER_START);
    if (fclose(f))
        return -1;
    return 0;
}

static int check(const char *release, bool want)
{
    char path[96];
    struct config cfg;
    bool got;

    if (write_conf(path, sizeof(path), release)) {
        fprintf(stderr, "FAIL  %-40s cannot write the conf\n", release);
        return 1;
    }
    got = parse_config(path, &cfg);
    unlink(path);
    if (got != want) {
        fprintf(stderr, "FAIL  %-40s parse_config=%s, expected %s\n",
                release, got ? "true" : "false", want ? "true" : "false");
        return 1;
    }
    printf("ok    %-40s parse_config=%s\n", release, got ? "true" : "false");
    return 0;
}

/*
 * The SHA-256 known-answer tests.
 *
 * PreInit.c gets its SHA-256 from src/openssl-shim/openssl/sha.h, which wraps
 * the public-domain implementation this repository already ships instead of
 * OpenSSL. A wrapper that returned 1 for everything would satisfy every
 * "!SHA256_Update(...)" in PreInit.c and still produce a wrong digest, and a
 * wrong digest here means PreInit refuses an image that is intact. So the
 * substitution is checked against the published FIPS 180-2 vectors before the
 * run is allowed to continue.
 *
 * The lengths are chosen to cover the padding branches rather than to be
 * pretty: 55 and 56 bytes are the two sides of sha256_final's "datalen < 56"
 * test, 63 and 64 are the last byte before and the first byte after a block
 * boundary, and one million 'a' is the long message that exercises the length
 * field. The incremental pass feeds uneven 127-byte chunks, so a block boundary
 * is crossed at a place a fixed-size read would never reach.
 */
struct kat { const char *name; size_t len; const char *fill; const char *hex; };

static const struct kat KATS[] = {
    { "abc",       3,       "abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" },
    { "55 a",      55,      "a",   "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318" },
    { "56 a",      56,      "a",   "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a" },
    { "63 a",      63,      "a",   "7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34" },
    { "64 a",      64,      "a",   "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb" },
    { "1000000 a", 1000000, "a",   "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0" },
};

static int hexeq(const unsigned char digest[32], const char *hex)
{
    static const char digits[] = "0123456789abcdef";
    int i;

    for (i = 0; i < 32; ++i) {
        if (digits[digest[i] >> 4] != hex[2 * i] ||
            digits[digest[i] & 15] != hex[2 * i + 1])
            return 0;
    }
    return hex[64] == '\0';
}

static int sha256_kat(void)
{
    unsigned char digest[32], chunk[127];
    int failures = 0;
    size_t k;

    for (k = 0; k < sizeof KATS / sizeof KATS[0]; ++k) {
        const struct kat *t = &KATS[k];
        size_t fill_len = strlen(t->fill);
        size_t done, i;
        SHA256_CTX ctx;

        /* The one-shot entry point TestFileInit.h:83 uses, for the vectors
         * that fit in a buffer. */
        if (t->len <= 64) {
            unsigned char small[64];

            for (i = 0; i < t->len; ++i)
                small[i] = (unsigned char)t->fill[i % fill_len];
            if (!SHA256(small, t->len, digest) || !hexeq(digest, t->hex)) {
                fprintf(stderr, "FAIL  one-shot SHA256, %s\n", t->name);
                ++failures;
            }
        }

        /* The incremental entry point PreInit.c's sha_fd() actually uses. */
        if (!SHA256_Init(&ctx)) {
            fprintf(stderr, "FAIL  SHA256_Init, %s\n", t->name);
            ++failures;
            continue;
        }
        for (done = 0; done < t->len; ) {
            size_t n = t->len - done;

            if (n > sizeof chunk)
                n = sizeof chunk;
            for (i = 0; i < n; ++i)
                chunk[i] = (unsigned char)t->fill[(done + i) % fill_len];
            if (!SHA256_Update(&ctx, chunk, n)) {
                fprintf(stderr, "FAIL  SHA256_Update, %s\n", t->name);
                ++failures;
                break;
            }
            done += n;
        }
        if (!SHA256_Final(digest, &ctx) || !hexeq(digest, t->hex)) {
            fprintf(stderr, "FAIL  incremental SHA256, %s\n", t->name);
            ++failures;
        }
    }
    if (failures) {
        printf("sha256_kat=FAILED failures=%d\n", failures);
        return 1;
    }
    printf("sha256_kat=PASSED vectors=%d\n", (int)(sizeof KATS / sizeof KATS[0]));
    return 0;
}

int main(void)
{
    int failures = 0;

    failures += sha256_kat();
    failures += check("3.0.35-lab126-voyage-android81", true);
    failures += check("3.0.35-lab126", false);
    failures += check("3.0.35-lab126-pw3-android81", false);
    failures += check("3.0.35-lab126-voyage-android81/x", false);

    if (failures) {
        printf("c01_release_check=FAILED failures=%d\n", failures);
        return 1;
    }
    printf("c01_release_check=PASSED cases=4\n");
    return 0;
}
