# KV 5.13.6 kernel build (Kindle Voyage, android-core)

A small repository whose only job is to build the Kindle Voyage 5.13.6 kernel on
GitHub Actions, the same way the upstream project builds its own:

* the official Amazon GPL archive, fetched and checked against a pinned SHA-256
  (332 MB, never committed here);
* the 85-patch series, byte for byte as phase 1 verified it;
* `imx60_wario_defconfig` plus the two Kconfig fragments, checked option by
  option after `oldnoconfig`;
* the pinned `aosp-arm-gcc49` cross compiler;
* `make uImage zImage modules`, the module relocation audit, and the artifacts.

The handoff module is compile-checked against a candidate profile when one is
present. The candidate profile is currently **present: `handoff_compile_check/voyage-5.13.6.candidate.json` is in this repository, so the workflow also compile-checks the handoff module.

Nothing here writes to a Kindle. No flashing, no boot data, no device access of
any kind; the artifacts are files in an Actions artifact.

## Push it in three steps

The repository is already initialised locally (`git init`, branch `main`, files
staged, no remote). Nothing has been pushed anywhere.

1. Create an **empty private** repository on GitHub. Do not let GitHub add a
   README, a licence or a .gitignore: this tree already has them.
2. Commit and push:

   ```sh
   cd cloud_build_repo
   git commit -m "KV 5.13.6 kernel build: 85-patch series, 147 Kconfig options, handoff compile check"
   git remote add origin <your-private-repo-url>
   git push -u origin main
   ```
3. Open **Actions -> KV 5.13.6 kernel + handoff compile check -> Run workflow**.

The workflow only runs on `workflow_dispatch` for now. That is deliberate: the
first run is dispatched by hand so a red cross does not appear on the
repository's front page while the build is being brought up. The `push`
trigger is in `.github/workflows/kv-kernel.yml`, commented out, for when it is
known green.

## What a run produces

| Artifact | Contents |
|---|---|
| `kv-5136-android-core-kernel` | `uImage`, `zImage`, `kernel.config`, `kernel.release`, `System.map`, `Module.symvers`, `modules.tar.gz`, `module-relocations.json`, `gcc49-version.txt`, `build-result.json` |
| `kv-5136-handoff-compile-check` | `pw3_first_kernel.ko`, `target-lock.h`, `compile-check-result.json`, `build.log`, `module-relocations.json` -- or `STATUS.txt` when the candidate profile is absent |

`build-result.json` records `device_flashing_performed: false`,
`device_boot_verified: false`, `android_runtime_verified: false` and
`footprint_envelope_derived: false`. Those four stay false in this phase.

## Inputs and knobs

| Input / variable | Meaning |
|---|---|
| `jobs` / `JOBS` | parallel make jobs (default 6) |
| `require_handoff` / `KV_REQUIRE_HANDOFF=1` | fail instead of skipping when the candidate profile is absent |
| `KV_BUILD_HOST` | the `KBUILD_BUILD_HOST` string; upstream's VM uses `pw3-build`, this repository records `kv-build` |
| `HOSTCC`, `HOSTCFLAGS` | the runner's own compiler for kconfig, modpost and genksyms. Linux 3.0 kbuild and a current host gcc do not always agree; the defaults are `gcc` and `-fcommon -Wno-error` |

## What is checked before anything is built

`scripts/verify_repo.py` runs first on every run: the patch series against the
hashes in `config/kv-build-lock.json`, the two Kconfig fragments and their
option count, the size and line-ending rules, `bash -n` and `sh -n` on the shell
scripts, and the absence of device-path literals in everything this repository
authors itself.

After the build, `scripts/verify_footprint_locks.py` checks what
`boot/handoff/derive_kernel_footprint.py` requires before it can run: the two
locked decompressor sources, the Kconfig settings, the zImage header, the gzip
payload against `arch/arm/boot/Image`, the compressed link layout and the
kernel's `_stext`. The footprint envelope itself is **not** derived here -- that
script refuses to run outside the upstream build VM -- so
`footprint_envelope_derived` stays false.

## Size

The limits this repository holds itself to are 2 MiB per file and 10 MiB in
total; the GPL archive and the toolchain are fetched, not committed.
`python3 scripts/verify_repo.py` prints the current file count and byte total,
and fails if either limit is reached.

## Provenance

Every file copied from the upstream project is listed with its source path,
size, SHA-256 and licence in `PROVENANCE.md`. The licence texts are in
`LICENSES/`.
