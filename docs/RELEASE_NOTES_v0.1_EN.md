# VoyagerOS v0.1 Release Notes

- **Target Device**: Kindle Voyage (7th Generation, Wario / `icewine`)
- **Stock Firmware**: `5.13.6`, jailbroken with **Universal Hotfix** supporting `sh_integration` (KUAL / MRPI not strictly required)
- **Release Date**: 2026-12-21
- **Status**: Passed full automated build gates and on-device verification on Kindle Voyage

---

## What's New in v0.1

v0.1 is the first official release of VoyagerOS for the Kindle Voyage. Built on top of the upstream Readom v0.1.0 Android 8.1 payload, this port delivers the following hardware support and optimizations:

### 1. Native PagePress Volume-Key Mapping

Both side pressure-sensitive buttons (FSR keypad) are remapped to standard Android volume keys:

- Enabled event reporting by setting `g_keypad.event_enable = true` inside `fsr_keypad_probe()`;
- Remapped `kmap[0..3]` from stock `KEY_PAGEUP` / `KEY_PAGEDOWN` to `KEY_VOLUMEUP` (115) / `KEY_VOLUMEDOWN` (114);
- Injected keylayout excludes the `WAKE` flag so accidental edge presses will not wake the device from sleep.

Corresponding kernel patch: `patches/android-core/1058-fsr-keypad-volume-keys.patch`.

### 2. Crisp 16 ms Piezo Haptic Feedback

By default under Android, the PagePress buttons worked for page turns but remained **completely silent (no haptic feedback)**. Root cause: the TI DRV2667 piezoelectric haptic driver's `probe()` resets the chip, exits standby, reads the ID, and registers sysfs nodes, but never programs any waveform into chip RAM—leaving waveform ID `1` with `ram_index == 0`, so presses executed an empty sequence.

During `post-fs-data` in `init.kv.peripherals.rc` (immediately after `insmod`), VoyagerOS writes two sysfs configuration lines:

write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/program_fade 1|1|1|18|c8|3|0|
write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/gain_setting 1

Writing `program_fade` automatically flushes the waveform into chip RAM. Waveform breakdown:

| Field | Value | Meaning |
|---|---|---|
| `ID` | `1` | Waveform slot requested by the FSR keypad |
| `REPEAT` | `1` | **Play once per press** |
| `NUM_EFFECTS` | `1` | Single effect |
| `FREQUENCY` | `0x18` | `7.8125 × 0x18` = **187.5 Hz** |
| `AMPLITUDE` | `0xc8` | `200 / 255` full scale (~78%) |
| `DURATION` | `0x3` | `1000 × 3 ÷ (7.8125 × 0x18)` = **16.0 ms** |
| `ENVELOPE` | `0x0` | No ramp envelope |

> **`REPEAT` must be `1`, never `0`.** This field maps directly to byte 5 (`repeat_count`) of the Page 1 waveform header written verbatim by `drv26xx_i2c_write_header()`. Per the TI DRV2667 datasheet (SLOS751E §7.5.3.2), a value of `0` means **infinite loop** until the GO bit is cleared. Because the driver only asserts GO on press and never clears it afterward, `0` causes continuous vibration until sleep. Verified on real hardware: `1` delivers a clean, single 16 ms click.

### 3. 5-Parameter EPDC Fast-Refresh Presets

Five `debug.pw3.epdc.*` properties are set during `post-fs-data` so they take effect before SurfaceFlinger starts:

| Preset | `direct_percent` | `move_percent` | `page_percent` | `settle_ms` | `full_every` |
|---|---|---|---|---|---|
| `ultra` | 101 | 0 | 90 | 150 | 8 |
| `fast` | 101 | 0 | 90 | 150 | 10 |
| `balanced` | 40 | 25 | 50 | 250 | 12 |

All three presets share the exact same kernel build and differ only in these five parameters.

### 4. Custom 300 PPI Sleep Screen

Both `/system/usr/share/pw3/sleep-zh.pgm` and `sleep-en.pgm` are replaced with the denoised, pure-white `1072×1448` VoyagerOS v0.1 sleep screen:

- **Format**: Binary `P5` PGM, 8-bit grayscale, `1072 × 1448`, `maxval 255`, exact size `1,552,273` bytes;
- **In-place overwrite** (`r+b` + `truncate`) instead of unlink/recreate, preserving the original inode, permissions (`0644`), ownership (`root:root`), and SELinux context (`u:object_r:system_file:s0`);
- **Safe top margin**: Rows `y=10..48` are pure white (`255`) so the system sleep-time and battery overlay never overlaps the illustration;
- `sleep-glyphs.pgm` and `sleep-glyphs.txt` remain untouched and verified via SHA-256 before and after injection.

### 5. Device Identity Fields

| Property | Value |
|---|---|
| `ro.product.model` | `Kindle Voyage` |
| `ro.build.display.id` | `VoyagerOS v0.1 (KV-5.13.6 ultra)` / `… fast` / `… balanced` |

These two properties are **display-only**. All underlying identity fields (such as `ro.build.fingerprint`) remain unchanged, and `/system/build.prop` retains its stock `0600 root:root` permissions.

### 6. Services & Tuning

On `sys.boot_completed=1`, CPU governor and memory tuning are applied, and unused services (`cameraserver` and `cas-hal-1-0`) are stopped. **All audio, media, and WebView services remain active**, preserving audiobook playback and web rendering.

### 7. Independent, Mix-Proof Preset Packages

Each preset is packaged independently and validated by `check-preset-packages.py` to guarantee distinct system image hashes, launcher hashes, and display version IDs across all three archives, while enforcing the exact haptic waveform literal.

---

## Release Assets

Download your preferred preset archive from this Release page (`voyageros-v0.1-kv5136-ultra.zip`, `-fast.zip`, or `-balanced.zip`; **`fast` is recommended**), alongside `SHA256SUMS.txt` and the user guide. Extracting a preset `.zip` yields 4 files:

| File | Description |
|---|---|
| `VoyagerOS.sh` | Dual-boot launcher script; tap **VoyagerOS** in your Kindle library to install/launch |
| `voyageros-system-kv-5.13.6.img.zst` | Offline Android 8.1 system image (**do not rename**) |
| `SHA256SUMS` | Checksums for the files above |
| `phase2-package-result.json` | Build receipt recording preset, hashes, and gate verification results |

> **Filename Update vs. Upstream Readom**: The launcher and payload have been unified to **`VoyagerOS.sh`** and **`voyageros-system-kv-5.13.6.img.zst`** (appearing as **VoyagerOS** in the Kindle library). Both names are derived dynamically at build time (`build_launcher.py` rewrites and asserts `SELF=` from `--name`, and `install.c` resolves `documents/<payload_name>` from the manifest), while the runtime directory remains `android/`, preserving lossless upgrades via `android/data.img`.
>
> **If upgrading from an older `Readom.sh` build**, please delete the old `Readom.sh` and `readom-system-kv-5.13.6.img.zst` in `documents/` to avoid duplicate library entries.

For installation and lossless preset switching instructions, see the [README](https://github.com/ShawnZhou1993/VoyagerOS#installation).

---

## Verification

### Automated Build Gates (All Passed)

| Gate | Coverage |
|---|---|
| `verify_repo.py` | Byte-exact SHA-256 verification of all 86 patches, Kconfig fragment count, file size/LF rules, shell syntax, no hardcoded device paths |
| `build_all_kv.sh` | Kernel build, handoff module build, strict module manifest check |
| `build-kv-system-image.sh` | In-place image injection, SELinux label & mode assertions, sleep screen format & top-margin assertions, haptic waveform gate (rejects `repeat_count=0`) |
| `make-phase2-package.py` | System image receipt, preset consistency, sleep screen verification, exact haptic waveform literal check |
| `check-preset-packages.py` | Cross-preset uniqueness assertions across `ultra`, `fast`, and `balanced` |

### On-Device Verification (`fast` Preset, Kindle Voyage 5.13.6)

| Check | Result |
|---|---|
| `VoyagerOS.sh` Launcher | ✅ Detected in Kindle library, extracted and booted cleanly |
| PagePress Page Turning | ✅ Working smoothly via volume-key mapping |
| Haptic Feedback | ✅ Crisp 16 ms tactile click, stops immediately after each press |
| Custom Sleep Screen | ✅ Crisp pure-white display with zero text overlap |
| System Identity | ✅ `Kindle Voyage` / `VoyagerOS v0.1 (KV-5.13.6 fast)` |
| EPDC Refresh Parameters | ✅ All 5 properties active on boot |

---

## Known Limitations

- **App-dependent PagePress support**: Because PagePress buttons map to `VOLUME_UP` / `VOLUME_DOWN`, only reading apps supporting volume-key navigation will respond (verified on WeRead E-Ink, KOReader, Moon+ Reader, and Legado). Apps without volume-key support require touch navigation.
- All three presets passed full automated build and packaging gates; on-device verification was performed on the `fast` preset.
- Verified exclusively on Kindle Voyage running stock firmware `5.13.6`.

---

## Credits & Provenance

- Built upon the upstream open-source project **Readom v0.1.0** (`hbyxabc/readom`).
- Every binary archive in this release is built entirely from open-source kernel sources (Amazon's official public GPL archive), the 86 locked patches in this repository, and upstream Readom v0.1.0 via GitHub Actions, containing **zero proprietary Amazon firmware files**.
