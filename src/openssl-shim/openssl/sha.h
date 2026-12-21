/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * The <openssl/sha.h> that PreInit.c includes, without OpenSSL.
 *
 * PreInit.c and TestFileInit.h use exactly five things from it: the SHA256_CTX
 * type, SHA256_Init, SHA256_Update, SHA256_Final and the one-shot SHA256().
 * Four of the five are used in a boolean context -- "!SHA256_Update(&ctx, buf,
 * (size_t)n)" -- so they have to return something true on success, which is
 * what OpenSSL's do and what the implementation underneath does not. The
 * wrappers below supply the return value; they add no hashing of their own.
 *
 * The implementation is the one this repository already ships and that the
 * upstream launcher helper is itself linked against:
 * handoff_compile_check/handoff/sha256.c, Brad Conte's public-domain SHA-256,
 * byte-for-byte the same file as upstream_readom/boot/handoff/sha256.c
 * (f99a7f77b4b908a87d3c4da7792b64119b4ce36c2fa5a39a5df836319deab56e).
 *
 * Why this file exists at all. The step that used to build a static ARM
 * libcrypto.a out of the Ubuntu source package had to run OpenSSL's Configure,
 * and Configure's accepted option set changes between releases. Ubuntu 22.04
 * ships OpenSSL 3.0.2, whose Configure has no "quic" in @disablables -- QUIC
 * only arrives in OpenSSL 3.2 -- so "no-quic" lands in %unsupported_options and
 * Configure dies with "***** Unsupported options: no-quic". Configure is a
 * Perl program, a Perl die exits 255, and every byte of its output was
 * redirected into a log under build/ that the workflow never uploaded. That is
 * the silent exit 255 this build hit. Removing the dependency removes the
 * failure mode; tuning the option list would only move it to the next release.
 *
 * The substitution is not taken on trust: scripts/build-preinit.sh builds
 * src/kv-preinit-release-test.c, which hashes the FIPS 180-2 vectors through
 * both the one-shot and the incremental entry points and compares them with the
 * published digests before the run is allowed to continue.
 *
 * The second reason for musl here is the kernel. Ubuntu 22.04's glibc 2.35
 * tags every binary with an NT_GNU_ABI_TAG of 3.2.0, and Linux 3.0.35 -- the
 * kernel this program runs under -- refuses such a binary with "FATAL: kernel
 * too old" before it ever executes. qemu-arm-static on the runner does not
 * reproduce that, because the host kernel is new enough. build-preinit.sh
 * therefore refuses any binary that still carries the note.
 */
#ifndef KV_READOM_OPENSSL_SHA_SHIM_H
#define KV_READOM_OPENSSL_SHA_SHIM_H

#include <stddef.h>

/*
 * sha256.h typedefs BYTE and WORD and defines SHA256_CTX. Nothing else in the
 * preinit include set defines either name -- the only other user of SHA256_CTX
 * in the whole device tree is device/amazon/pw3/verify/SystemVerify.cpp, which
 * is not part of this build -- and a repeated typedef of the same type is legal
 * in C11 anyway, which is what -std=gnu11 gives.
 *
 * It also renames the entry points to pws_sha256_* so that a program which
 * links both this and another SHA-256 does not get duplicate symbols.
 */
#include "sha256.h"

/*
 * OpenSSL's SHA256_Init/Update/Final return 1 on success and 0 on failure, and
 * every call site here tests the result. The implementation underneath returns
 * void and cannot fail, so the wrappers return 1 and reject only an argument
 * that would otherwise be a null dereference.
 */
static inline int SHA256_Init(SHA256_CTX *ctx)
{
    if (!ctx)
        return 0;
    sha256_init(ctx);
    return 1;
}

static inline int SHA256_Update(SHA256_CTX *ctx, const void *data, size_t len)
{
    if (!ctx || (!data && len))
        return 0;
    sha256_update(ctx, (const BYTE *)data, len);
    return 1;
}

static inline int SHA256_Final(unsigned char *md, SHA256_CTX *ctx)
{
    if (!md || !ctx)
        return 0;
    sha256_final(ctx, (BYTE *)md);
    return 1;
}

/*
 * The one-shot form TestFileInit.h:83 uses:
 *   !SHA256((const unsigned char *)buf, strlen(buf), hash)
 * OpenSSL returns the digest pointer, so a non-NULL result is what the call
 * site is testing for.
 */
static inline unsigned char *SHA256(const unsigned char *d, size_t n, unsigned char *md)
{
    SHA256_CTX ctx;

    if (!md || (!d && n))
        return NULL;
    sha256_init(&ctx);
    sha256_update(&ctx, (const BYTE *)d, n);
    sha256_final(&ctx, (BYTE *)md);
    return md;
}

#endif /* KV_READOM_OPENSSL_SHA_SHIM_H */
