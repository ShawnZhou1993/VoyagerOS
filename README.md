# VoyagerOS v0.1 — Kindle Voyage 5.13.6

把一台越狱过的 Kindle Voyage 变成一台 Android 8.1 墨水屏阅读设备。本仓库是它的
**云端构建仓**：一条 GitHub Actions 工作流从官方 GPL 内核源码和上游 Readom 载荷出发，
编译内核、注入本移植的模块与外设配置，并产出三套可直接安装的离线系统包。

> **发布状态**：v0.1 已在 Kindle Voyage 真机完成最终验收（run #23，commit `fbd6367`）。
> 最新发布二进制镜像产自 GitHub Actions **run #24**，仅将包内入口与系统镜像更名为
> `VoyagerOS.sh` / `voyageros-system-kv-5.13.6.img.zst`，镜像内容与 run #23 一致。
> 详见 [`docs/RELEASE_NOTES_v0.1.md`](docs/RELEASE_NOTES_v0.1.md)。

## 适用前提

本镜像只在一台满足全部条件的设备上验证过：

| 条件 | 要求 |
|---|---|
| 机型 | Kindle Voyage（第 7 代，Wario 平台 / `icewine`） |
| 原厂固件 | `5.13.6` |
| 越狱 | 已越狱并安装支持 sh_integration 的 Universal Hotfix（让书库能识别并点击运行 documents/ 下的 .sh 脚本；不强制要求安装 KUAL 或 MRPI）。如果拷入 VoyagerOS.sh 后书库不显示入口，请先安装或重新运行一次新版 Universal Hotfix。 |

不满足任意一条请不要安装：其它机型、其它固件版本没有做过任何验证。

## 三版选型

一次内核编译产出三套系统包，**只有 EPDC 刷新预设不同**。选一版安装即可：

| 版本 | 每 N 页全刷 | EPDC 参数（direct / move / page / settle / full_every） | 适合 |
|---|---|---|---|
| `ultra` | 8 页 | 101 / 0 / 90 / 150 / 8 | 极致跟手，翻页最快，残影相对明显 |
| **`fast`** | 10 页 | 101 / 0 / 90 / 150 / 10 | **默认推荐**，速度与清晰度最均衡 |
| `balanced` | 12 页 | 40 / 25 / 50 / 250 / 12 | 兼顾清晰度与残影，适合长时间精读 |

三套包各自独立打包并做了互异性校验，**不会混包**：每个包内都带着自己的预设名、
显示版本号与回执，装错版本会当场被构建门禁拦下。

## 核心特性

- **原厂压感边框翻页** —— 两侧压力感应按键继续可用，被映射为 Android 音量键
  （`VOLUME_UP` / `VOLUME_DOWN`），由阅读 App 的音量键翻页功能接管。
- **16 ms 清脆点震反馈** —— 每次按压触发一次线性马达点震（硬件为压电致动器，
  由 TI DRV2667 驱动）：187.5 Hz、200/255 满幅、3 个周期 = 16.0 ms，震完立即停止。
  波形在开机时一次性刷入芯片 RAM，按压时只写一次 GO 位。
- **EPDC 5 项快刷调优** —— `debug.pw3.epdc.direct_percent` / `move_percent` /
  `page_percent` / `settle_ms` / `full_every` 在 `post-fs-data` 阶段写入，
  SurfaceFlinger 启动前即生效，第一帧就用上。
- **VoyagerOS v0.1 专属待机图** —— 1072×1448 纯白去噪休眠图，中英文两版同时替换，
  顶部留白区域避开系统叠加的"休眠于 HH:MM"文字，显示纯净不撞字。
- **三版独立防混包** —— 见上表。

## 安装

### 首次安装

1. 1. 从 [Releases](https://github.com/ShawnZhou1993/VoyagerOS/releases/latest) 页面下载对应版本的压缩包（`voyageros-v0.1-kv5136-ultra.zip` / `-fast.zip` / `-balanced.zip`），解压到电脑上。，解压到电脑上。
2. 在 Kindle 上退出到原厂系统，用 USB 连接电脑。
3. 删除设备上旧的 `android/system.img`、`android/state` 以及旧的
   `android/data.img`（首次安装没有个人数据；如果之前装过且想保留数据，见下方"跨版本切换"）。
4. 把解压出来的 **`VoyagerOS.sh`** 和 **`voyageros-system-kv-5.13.6.img.zst`**
   一起复制到设备的 `documents/` 目录。
5. 弹出 USB，在 Kindle 图书馆里点击 **VoyagerOS**，等待安装完成并自动重启。

### 跨版本无损切换（已装过、想换版本）

只要**保留 `android/data.img`**，就可以在不丢个人数据的前提下换版本：

1. 重启回原厂 Kindle，用 USB 连接电脑。
2. **只删除** `android/system.img` 和 `android/state`。
3. **保留 `android/data.img`** —— 里面是所有已装 App 与数据。
4. 把**同一个压缩包内**的 `VoyagerOS.sh` 与 `voyageros-system-kv-5.13.6.img.zst`
   一起覆盖到 `documents/`。
5. 弹出 USB，在 Kindle 图书馆里点击 **VoyagerOS** 安装。

> ⚠️ **严禁手动修改 `.zst` 文件名**，也严禁把 A 版的 `VoyagerOS.sh` 和 B 版的
> `.zst` 混用。入口脚本内嵌了载荷摘要，文件名或配对一旦对不上，安装会失败或装错版本。
>
> 💡 **若此前装过旧版 `Readom.sh`**：升级时请顺手删除 `documents/` 下旧的
> `Readom.sh` 与 `readom-system-kv-5.13.6.img.zst`，避免书库出现两个重复入口。

## 已知说明

**只有接入了 Android 音量键翻页的阅读 App 才能用压感键翻页。** 压感键被映射为
`VOLUME_UP` / `VOLUME_DOWN`，因此取决于 App 自己有没有适配音量键翻页：

| 可用 | 不可用 |
|---|---|
| 微信读书（墨水屏版） | 番茄阅读器等未做音量键适配的 App |
| KOReader | |
| 静读天下 | |
| 阅读 / Legado | |

番茄阅读器等 App 无法用压感键翻页，**属于 App 自身的限制**，不是镜像的问题。
遇到这类 App 请改用屏幕点击或滑动翻页。

## 致谢与声明

- 感谢上游开源项目 **Readom v0.1.0**（`hbyxabc/readom`）提供的 Android 系统载荷
  与安装器框架，本移植在其基础上适配 Kindle Voyage。
- 本镜像**基于开源源码构建**，**不含任何亚马逊私有固件文件**。内核源码来自亚马逊
  官方公开的 GPL 归档，补丁系列与移植代码由本仓库作者编写。
- 本仓库自身不接触任何设备：没有刷机、没有写入 boot 数据、没有任何设备访问。
  产物只是Releases里的文件。

## 仓库结构

| 路径 | 内容 |
|---|---|
| `patches/` | 86 个内核补丁，SHA-256 全部钉在 `config/kv-build-lock.json` |
| `scripts/` | 构建、镜像注入、打包与门禁脚本 |
| `assets/voyageros-sleep.pgm` | 专属休眠待机图（构建唯一读取的资产） |
| `config/` | 构建锁：补丁哈希、Kconfig 片段、内核与载荷版本 |
| `docs/` | 发布说明与使用说明 |
| `.github/workflows/kv-kernel.yml` | 唯一的构建工作流 |

## 构建

每次推送到 `main` 都会跑完整构建；也可以在 Actions 页面手动触发。

```sh
python3 scripts/verify_repo.py          # 先按锁自检仓库
bash scripts/build_all_kv.sh            # 内核 + 交接模块（唯一的编译）
bash scripts/build-kv-system-image.sh   # 注入模块与外设配置，重压缩系统包
bash scripts/build-kv-entry.sh          # 生成内嵌载荷摘要的入口脚本
python3 scripts/make-phase2-package.py  # 打包并校验
python3 scripts/check-preset-packages.py out   # 断言三包互异
```

构建仓库的详细说明见 [`README_Push_To_Build.md`](README_Push_To_Build.md)，
每个文件的上游来源与许可证见 [`PROVENANCE.md`](PROVENANCE.md)。
