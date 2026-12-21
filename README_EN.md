# VoyagerOS v0.1 — Kindle Voyage 5.13.6

[中文](README.md) | [English](README_EN.md)

Turn a jailbroken Kindle Voyage into an Android 8.1 E-Ink reading device. This repository is the **cloud build system** for VoyagerOS: a single GitHub Actions workflow builds the kernel from Amazon's official GPL source, injects the Voyage-specific modules and peripheral configs onto the upstream Readom payload, and packages three ready-to-install offline system images.

> **Release Status**: v0.1 has passed full build gates and on-device verification on Kindle Voyage (`5.13.6`), including `VoyagerOS.sh` boot, PagePress 16 ms tactile haptics, EPDC presets, and custom sleep screen. Download the offline packages directly from [Releases](https://github.com/ShawnZhou1993/VoyagerOS/releases/latest) or read the full [`docs/RELEASE_NOTES_v0.1_EN.md`](docs/RELEASE_NOTES_v0.1_EN.md).

## Prerequisites

This build has only been verified on hardware meeting **all** of the following conditions:

| Requirement | Details |
|---|---|
| Device | Kindle Voyage (7th Generation, Wario platform / `icewine`) |
| Stock Firmware | `5.13.6` |
| Jailbreak | Jailbroken with **Universal Hotfix** supporting `sh_integration` (allows the Kindle library to detect and run `.sh` scripts in `documents/`; KUAL and MRPI are not strictly required). If `VoyagerOS` does not appear in your library after copying `VoyagerOS.sh`, install or re-run the latest Universal Hotfix. |

Do **not** install this on any other Kindle model or firmware version—they are completely untested.

## Choosing a Preset

A single kernel build produces three offline packages that **differ only in their EPDC refresh presets**. Pick one to install:

| Preset | Full Refresh Interval | EPDC Params (`direct / move / page / settle / full_every`) | Best For |
|---|---|---|---|
| `ultra` | Every 8 pages | `101 / 0 / 90 / 150 / 8` | Maximum responsiveness and fastest page turns; slightly more ghosting between refreshes |
| **`fast`** | Every 10 pages | `101 / 0 / 90 / 150 / 10` | **Recommended default** — best balance of speed and clarity |
| `balanced` | Every 12 pages | `40 / 25 / 50 / 250 / 12` | Crisp rendering and reduced ghosting for long reading sessions |

All three packages are built independently and cross-checked for uniqueness so presets cannot be mixed up: each package carries its own preset ID, display version, and build receipt verified by automated gates.

## Key Features

- **Native PagePress Haptic Buttons** — Both side pressure-sensitive buttons are remapped to Android volume keys (`VOLUME_UP` / `VOLUME_DOWN`), seamlessly supported by reading apps with volume-key page turning.
- **Crisp 16 ms Piezo Haptic Feedback** — Every press triggers a single, sharp haptic click via the TI DRV2667 piezoelectric actuator (`187.5 Hz`, `200/255` amplitude, `3` cycles = `16.0 ms`) that stops immediately. The waveform is programmed into chip RAM once at boot, and each press simply triggers the GO bit.
- **5-Parameter EPDC Fast-Refresh Tuning** — `debug.pw3.epdc.direct_percent`, `move_percent`, `page_percent`, `settle_ms`, and `full_every` are applied during `post-fs-data` before SurfaceFlinger starts, taking effect from the very first frame.
- **Custom VoyagerOS v0.1 Sleep Screen** — A denoised, pure-white `1072×1448` 8-bit grayscale sleep screen replacing both Chinese and English variants, with dedicated top whitespace so the system status overlay ("Sleep at HH:MM") never collides with the artwork.
- **Three Distinct, Mix-Proof Presets** — See the table above.

## Installation

### First-Time Installation

1. Download your preferred preset archive (`voyageros-v0.1-kv5136-ultra.zip`, `-fast.zip`, or `-balanced.zip`) from the [Releases](https://github.com/ShawnZhou1993/VoyagerOS/releases/latest) page and extract it on your computer.
2. Boot into stock Kindle OS and connect your Kindle Voyage to your computer via USB.
3. Delete any old `android/system.img`, `android/state`, and `android/data.img` on the device (for fresh installs with no existing Android data; if you want to keep your apps and settings, see **Switching Presets Without Data Loss** below).
4. Copy **both** **`VoyagerOS.sh`** and **`voyageros-system-kv-5.13.6.img.zst`** from the extracted folder into the `documents/` directory on your Kindle.
5. Safely eject USB, tap **VoyagerOS** in your Kindle library, and wait ~4–5 minutes for installation and automatic reboot.

### Switching Presets Without Data Loss

As long as you **keep `android/data.img`**, you can switch between `ultra`, `fast`, and `balanced` without losing any apps, Wi-Fi settings, or reading data:

1. Reboot back into stock Kindle OS and connect via USB.
2. Delete **only** `android/system.img` and `android/state`.
3. **Keep `android/data.img`** — this holds all installed apps and personal data.
4. Overwrite `documents/` with both `VoyagerOS.sh` and `voyageros-system-kv-5.13.6.img.zst` from the **same** target preset archive.
5. Safely eject USB and tap **VoyagerOS** in your Kindle library to apply the new system image.

> ⚠️ **Never rename the `.zst` file manually**, and never mix `VoyagerOS.sh` from Preset A with the `.zst` file from Preset B. The launcher embeds the payload digest and filename—any mismatch will cause installation to fail or install the wrong preset.
>
> 💡 **Upgrading from an older `Readom.sh` build**: Please also delete the old `Readom.sh` and `readom-system-kv-5.13.6.img.zst` in `documents/` to avoid duplicate entries in your Kindle library.

## Known Limitations

**PagePress turning only works in reading apps that support Android volume-key page turning.** Because the side sensors are mapped to `VOLUME_UP` / `VOLUME_DOWN`, compatibility depends on the app:

| Supported | Unsupported |
|---|---|
| WeRead (E-Ink edition) | Apps without volume-key page-turn support (e.g., Tomato Novel / 番茄阅读器) |
| KOReader | |
| Moon+ Reader (静读天下) | |
| Legado (阅读) | |

Apps that do not implement volume-key navigation cannot use the side buttons; this is an app-level limitation rather than an OS issue. Use touchscreen tap or swipe in those apps.

## Credits & Disclaimer

- Huge thanks to the upstream open-source project **Readom v0.1.0** (`hbyxabc/readom`) for providing the Android 8.1 system payload and dual-boot installer framework upon which this Kindle Voyage port is built.
- This image is **built entirely from open-source code** and **contains no proprietary Amazon firmware files**. Kernel sources are fetched from Amazon's official public GPL archive; all port patches and scripts are authored in this repository.
- This repository performs no direct flashing, boot partition modification, or hardware access—its only outputs are the offline packages published under Releases.

## Repository Structure

| Path | Description |
|---|---|
| `patches/` | 86 kernel patches, all SHA-256 locked in `config/kv-build-lock.json` |
| `scripts/` | Build, system-image injection, packaging, and verification gate scripts |
| `assets/voyageros-sleep.pgm` | Custom sleep screen asset (the only asset consumed during builds) |
| `config/` | Build lock: patch hashes, Kconfig fragments, kernel & payload versions |
| `docs/` | Release notes and user guides |
| `.github/workflows/kv-kernel.yml` | Main CI build workflow |

## Building from Source

Every push to `main` triggers a full cloud build, or you can trigger it manually from the GitHub Actions tab:

```sh
python3 scripts/verify_repo.py                 # Verify repository against build lock
bash scripts/build_all_kv.sh                   # Compile kernel + handoff modules
bash scripts/build-kv-system-image.sh          # Inject modules, configs & repack system image
bash scripts/build-kv-entry.sh                 # Build launcher with embedded payload digest
python3 scripts/make-phase2-package.py         # Package & run gate assertions
python3 scripts/check-preset-packages.py out   # Assert distinctness across all 3 presets

For detailed build instructions, see README_Push_To_Build.md. For upstream provenance and licensing details of each file, see PROVENANCE.md.
