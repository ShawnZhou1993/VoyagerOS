# VoyagerOS v0.1 发布说明

**适用机型**：Kindle Voyage（第 7 代，Wario / `icewine`）
**适用固件**：原厂 `5.13.6`，需已越狱并安装支持 `sh_integration` 的 **Universal Hotfix**（不强制要求 KUAL / MRPI）
**发布日期**：2026-12-21
**发布状态**：已通过全量构建门禁与 Kindle Voyage 真机完整验收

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

从 GitHub Releases 页面下载对应 .zip 压缩包。 https://github.com/ShawnZhou1993/VoyagerOS/releases

| 文件 | 说明 |
|---|---|
| `VoyagerOS.sh` | 入口脚本，在 Kindle 图书馆里点击 **VoyagerOS** 开始安装 |
| `voyageros-system-kv-5.13.6.img.zst` | 离线系统包（**严禁改名**） |
| `SHA256SUMS` | 上述文件的校验和 |
| `phase2-package-result.json` | 打包回执，记录预设、哈希与各项门禁结果 |

artifact 名称：`voyageros-v0.1-kv5136-ultra` / `-fast` / `-balanced`。
**默认推荐 `fast`。**

安装步骤与跨版本无损切换方法见 [`README.md`](../README.md) 与
[`使用说明.txt`](使用说明.txt)。

---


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

本版本发布的全部二进制离线包均由本仓库公开的 86 个内核补丁、构建锁（`config/kv-build-lock.json`）、外设注入脚本与上游 Readom v0.1.0 载荷经由 GitHub Actions 自动构建生成，不含任何亚马逊私有固件文件，且已完成 `VoyagerOS.sh` 入口启动、压感短点震与专属待机图的真机完整验收。


