# VoyagerOS v0.1 发布说明

**适用机型**：Kindle Voyage（第 7 代，Wario / `icewine`）
**适用固件**：原厂 `5.13.6`，需已越狱并安装 KUAL / MRPI
**发布日期**：2026-12-21
**冻结基线 commit**：`fbd6367`（run #23，已通过真机验收）
**发布产物**：GitHub Actions **run #24**（仅包内文件名变更，镜像内容不变）

---

## 本次发布内容

v0.1 是 VoyagerOS 在 Kindle Voyage 上的首个正式版本。在上游 Readom v0.1.0 的
Android 8.1 载荷之上，本移植完成了以下工作。

### 1. 原厂压感边框翻页

Kindle Voyage 两侧的压力感应按键（FSR keypad）被重新映射为 Android 音量键：

- `fsr_keypad_probe()` 中 `g_keypad.event_enable` 置为 `true`，按键事件得以上报；
- `kmap[0..3]` 由原厂的 `KEY_PAGEUP` / `KEY_PAGEDOWN` 改为
  `KEY_VOLUMEUP`（115）/ `KEY_VOLUMEDOWN`（114）；
- 注入的 keylayout 文件中不含 `WAKE` 标志，按键不会唤醒设备。

对应的内核补丁是 `patches/android-core/1058-fsr-keypad-volume-keys.patch`。

### 2. 16 ms 清脆点震反馈

原厂压感键能翻页却**没有任何震动反馈**。根因是 TI DRV2667 压电驱动芯片的波形 RAM
从未被编程：驱动 `probe()` 只做复位、退出 standby、读 ID、注册 sysfs，从不写波形，
于是波形 1 的 `ram_index` 恒为 0，按压时触发的是一个空序列 —— 静默。

本镜像在 `init.kv.peripherals.rc` 的 `post-fs-data` 阶段、模块 insmod 之后，
写入两行 sysfs 配置：

```
write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/program_fade 1|1|1|18|c8|3|0|
write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/gain_setting 1
```

写一次 `program_fade` 即由驱动自动把波形刷入芯片 RAM。波形参数：

| 字段 | 值 | 含义 |
|---|---|---|
| ID | `1` | 压感键唯一请求的波形 |
| REPEAT | `1` | **每按一次播一次** |
| NUM_EFFECTS | `1` | 单个 effect |
| FREQUENCY | `0x18` | 7.8125 × 0x18 = **187.5 Hz** |
| AMPLITUDE | `0xc8` | 200 / 255 满幅 |
| DURATION | `0x3` | 1000 × 3 ÷ (7.8125 × 0x18) = **16.0 ms** |
| ENVELOPE | `0x0` | 无包络 |

> **`REPEAT` 必须是 `1`，绝不能是 `0`。** 该字段是 Page 1 波形头的第 5 字节
> `repeat_count`，由 `drv26xx_i2c_write_header()` 原样写入芯片。按 DRV2667 数据手册
> （SLOS751E §7.5.3.2），该字节为 `0` 表示**无限循环**，波形会一直播放直到 GO 位
> 被清除；而驱动每次按压只写一次 GO、之后无人清除，于是表现为"一直震、再按一次顿挫后继续震"。
> 这一点已在真机上确认，`1` 才是"播 1 次"。

### 3. EPDC 5 项快刷调优

在 `post-fs-data` 阶段写入 5 项 `debug.pw3.epdc.*` 属性，SurfaceFlinger 启动前即生效：

| 版本 | direct_percent | move_percent | page_percent | settle_ms | full_every |
|---|---|---|---|---|---|
| `ultra` | 101 | 0 | 90 | 150 | 8 |
| `fast` | 101 | 0 | 90 | 150 | 10 |
| `balanced` | 40 | 25 | 50 | 250 | 12 |

三版一次编译产出，只有这组预设不同。

### 4. 专属休眠待机图

`/system/usr/share/pw3/sleep-zh.pgm` 与 `sleep-en.pgm` 被替换为 VoyagerOS v0.1 专属
的 1072×1448 纯白去噪待机图。

- 格式：`P5` 二进制 PGM，8 位灰阶，`1072 1448`，`maxval 255`，总长恰 1,552,273 字节；
- 采用**原位覆写**（`r+b` + `truncate`）而非删除重建，因此 inode、权限（`0644`）、
  属主（`root:root`）与 SELinux 标签（`u:object_r:system_file:s0`）全部保持原样；
- 顶部 `y=10..48` 区域留白，避开系统叠加的"休眠于 HH:MM"文字，**显示纯净不撞字**；
- `sleep-glyphs.pgm` / `sleep-glyphs.txt` 未改动，覆写前后均以 SHA-256 断言。

### 5. 关于本机字段

| 字段 | 值 |
|---|---|
| `ro.product.model` | `Kindle Voyage` |
| `ro.build.display.id` | `VoyagerOS v0.1 (KV-5.13.6 ultra)` / `… fast` / `… balanced` |

这两个字段**仅作显示用**，底层的身份字段（`ro.build.fingerprint` 等）一律未改动。
`/system/build.prop` 保持原厂 `0600 root:root` 权限未被放宽。

### 6. 系统服务与性能

`sys.boot_completed=1` 时追加调频与内存优化，并停止本设备用不到的
`cameraserver` 与 `cas-hal-1-0`。**音频、media、webview 相关服务一律未停**，
不影响听书与网页渲染。

### 7. 三版独立防混包

三套包各自独立打包，并经 `check-preset-packages.py` 断言互异性：系统包哈希、入口哈希、
显示版本号三者两两不同，且每包都携带本端口的波形字面量。装错版本会被门禁当场拦下。

---

## 产物

从 Actions **run #24** 页面下载，解压后得到 4 个文件：

| 文件 | 说明 |
|---|---|
| `VoyagerOS.sh` | 入口脚本，在 Kindle 图书馆里点击 **VoyagerOS** 开始安装 |
| `voyageros-system-kv-5.13.6.img.zst` | 离线系统包（**严禁改名**） |
| `SHA256SUMS` | 上述文件的校验和 |
| `phase2-package-result.json` | 打包回执，记录预设、哈希与各项门禁结果 |

artifact 名称：`voyageros-v0.1-kv5136-ultra` / `-fast` / `-balanced`。
**默认推荐 `fast`。**

> **文件名变更（run #24）**：发布包内的入口与系统镜像已由 `Readom.sh` /
> `readom-system-kv-5.13.6.img.zst` 更名为 **`VoyagerOS.sh`** /
> **`voyageros-system-kv-5.13.6.img.zst`**，书库里的点击名称相应变为 **VoyagerOS**。
> 两个名字都是运行时派生的（`build_launcher.py` 按 `--name` 重写并断言 `SELF=`，
> `install.c` 按 manifest 的 `payload_name` 在 `documents/` 里定位镜像），不存在硬编码，
> 因此改名不影响安装链路，也不影响 `android/data.img` 的无损升级。
> **若此前装过旧版**，升级时请顺手删除 `documents/` 下旧的 `Readom.sh` 与
> `readom-system-kv-5.13.6.img.zst`，避免书库出现两个重复入口。

安装步骤与跨版本无损切换方法见 [`README.md`](../README.md) 与
[`使用说明.txt`](使用说明.txt)。

---

## 验证情况

### 构建门禁（run #23 全绿，run #24 复跑同一套）

| 门禁 | 内容 |
|---|---|
| `verify_repo.py` | 86 个补丁逐字节对锁、Kconfig 片段选项数、文件大小与换行规则、shell 语法、无设备路径字面量 |
| `build_all_kv.sh` | 内核编译、交接模块、模块集检查（缺 `pw3_first_kernel.ko` 即失败） |
| `build-kv-system-image.sh` | 镜像原位注入、SELinux 标签与权限校验、休眠图格式校验、波形串门禁（拒绝 `repeat_count=0`） |
| `make-phase2-package.py` | 系统镜像回执、预设一致性、休眠图、波形串与字面量绝对比对 |
| `check-preset-packages.py` | 三包互异性 |

### 真机验收（`fast` 版，Kindle Voyage）

| 项目 | 结果 |
|---|---|
| 压感翻页 | ✅ 正常翻页 |
| 震动反馈 | ✅ 16 ms 清脆短点震，震完立即停止 |
| 休眠待机图 | ✅ 显示纯净，无撞字 |
| 系统版本号 | ✅ `Kindle Voyage` / `VoyagerOS v0.1 (KV-5.13.6 fast)` |
| EPDC 刷新参数 | ✅ 5 项全部生效 |

---

## 已知限制

- **压感键翻页依赖 App 适配。** 压感键被映射为 `VOLUME_UP` / `VOLUME_DOWN`，
  只有接入了 Android 音量键翻页的阅读 App 才能触发翻页。已确认可用：微信读书
  （墨水屏版）、KOReader、静读天下、阅读 / Legado。**番茄阅读器等未做音量键适配的
  App 无法用压感键翻页，属于 App 自身的限制**，请改用屏幕点击或滑动。
- `ultra` / `balanced` 两版已完成构建与门禁校验，但真机验收只做了 `fast` 版。
- 仅在 Kindle Voyage 5.13.6 上验证过，其它机型与固件版本未做任何测试。

---

## 致谢

- 感谢上游开源项目 **Readom v0.1.0**（`hbyxabc/readom`）提供的 Android 系统载荷
  与安装器框架。
- 本镜像**基于开源源码构建**，**不含任何亚马逊私有固件文件**：内核源码来自亚马逊
  官方公开的 GPL 归档，补丁系列与移植代码由本仓库作者编写。

---

## 产物溯源声明

**即将产出的发布二进制镜像来自 GitHub Actions run #24**，该 run 在已通过全量门禁与
真机验收的冻结基线 **run #23（commit `fbd6367`）** 之上，只做了一件事：把发布包内的
入口与系统镜像更名为 `VoyagerOS.sh` / `voyageros-system-kv-5.13.6.img.zst`。

- 改名**不触及任何内核补丁、锁文件或资产**：`patches/` 仍 86 个且逐字节不变，
  `config/kv-build-lock.json`、`linux-stock` 交接树与 `vmlinux` 布局锁零改动；
- 构建期拉取的上游底座镜像 `readom-system-v0.1.0.img.zst` **名称未改**，CI 下载不受影响；
- 镜像内容与 run #23 完全一致 —— 仅文件名与随之派生的 `SHA256SUMS`、
  `phase2-package-result.json` 记录不同。

> `v0.1` 标签暂未移动，仍指向 run #23 的文档提交。待 `VoyagerOS.sh` 在真机实测
> 启动通过后，再统一收口。
