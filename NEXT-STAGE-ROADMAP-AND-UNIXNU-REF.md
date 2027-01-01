# Redmi Book Pro 15 2023 黑苹果下一阶段路线图与 `UniXNU` 架构参考手册（v2.1，已合并源码与真机审阅）

> **更新日期：** 2027-01-01（v2.1：按真机实态修正 `NVMTLDriver.bundle` 实际加载路径与 `NVMTL_RELEASE=1` 行为、`nullarc` 本地工作区现状、GFXOFF 采样防污染与 `phx_gfxoff_us` 退出结算、`owner->_raw` 链接调用点、HDMI `fBase` CPU/MC 地址混用；v2 已合并 HDMI 重叠/ODM 冲突、Photo Booth 三层诊断与 Vulkan 常量、Apple Family 空桩风险、`still-wallpaper.sh` 现状、`.metallib` `_raw` 边界、`zc_flips` 锁存语义及暗屏收益估算）  
> **目标主机：** Xiaomi Redmi Book Pro 15 2023（Ryzen 7 7840HS / Radeon 780M `1002:15BF` / 512 MiB UMA / 3200×2000 120 Hz eDP / macOS Tahoe 26.7.3 `25G342`）  
> **代码基线：** `EFI` 分支 `nullarc-native-mode` @ `6dcb253`（及本修订）+ `nullarc` 分支 `redmibook-15bf` @ `8dcda88`（`PhxBringup` build 44；**注意**：真机 `/Users/boyce/Downloads/nullarc` 工作区当前尚有 9 个文件的未提交本地改动，涉及 `NVMTLDevice.m` 等滚动 surface 停车优化，行号相对 `8dcda88` 偏移约 70–100 行，开工 P0 前请先单独 commit 或 stash 以保证回滚干净）  
> **外部参考基线：** `lenzhang/UniXNU-xiaomipad8pro` @ `v1.3.7`（`413466e9b`，macOS 27.3.1 `26C91` + `DirectMetal v1.3.4`）  
> **重要背景：** **RedmiBook 笔记本真机上仅克隆了 `EFI` 与 `nullarc` 两个仓库，本地没有 `UniXNU-xiaomipad8pro`。** 本文档将 `UniXNU` 可迁移的机制、macOS 行为契约与审阅核实的本机源码/实机约束一并整理到精确的 `文件:行号`，供真机侧 Agent **零外部依赖、先诊断后改动、带完整回滚**地执行。

---

## 0. 架构映射边界、许可证红线与部署安全规范（动手前必看）

### 0.1 跨平台子系统对照表（严禁将 `arm64e` 实测数字或私有键直接外推到 `x86_64`）

`UniXNU-xiaomipad8pro` 运行在骁龙 8 至尊版（`arm64e` 自编译补丁版 XNU + `IOMobileFramebuffer`），而 RedmiBook 运行在 AMD Phoenix（`x86_64` OpenCore 原版 XNU + `IOFramebuffer` / `IOAcceleratorFamily2`）。参考时必须严格区分：

| 子系统 | `UniXNU-xiaomipad8pro` (`arm64e` / macOS 27.3.1) | RedmiBook (`EFI` + `nullarc`, `x86_64` / Tahoe 26.7.3) | 迁移边界与警示 |
| :--- | :--- | :--- | :--- |
| **Metal 用户态插件** | `DirectMetal v1.3.4`（`metal2vulkan` → Mesa Turnip → `PianoA830`） | `NVMTLDriver.bundle`（NullMoth `metal2vulkan` → Mesa RADV → `PhxBringup`） | **思路同构，数据须实测**：`.metallib` 容器结构、架构 slice 与实现各异，不可直接套用 `UniXNU` 的 `188.6 → 2.8 MB` 数字；且本机 `NVMTLGL.m:271` 仍有空桩，**严禁直接照搬 `Apple7=YES`**（见 §2.3）。 |
| **显示与 WindowServer** | `NativeGopDisplay` + `PianoDpu`（`IOMobileFramebuffer` / `IOMFBServer`） | `PhxAMDFB` + `NMXAccel` + `PhxAGDC`（`IOFramebuffer` + `IOAccelDisplayPipe` + `CoreDisplay`） | **ABI 不同**：切勿在 `PhxAMDFB` 发布 `IOMFBSupportsICC` 或 selector 74 `supported_frame_info`（仅 `IOMFBServer` 读取）；应重点借鉴其 **锁存/栅栏追踪环（`FlipTrace`）** 与四层帧率拆分方法。 |
| **GPU 电源与息屏联动** | `PianoA830` GMU Slumber + `PianoDarkIdle.h`（`Pre-Lit` 唤醒等待） | `PhxBringup`（SMU 13.0.4 + CGPG + GFXOFF + SDMA）+ `PhxAMDFB` + `battery-saver-agent.sh` | **借鉴时序，不预设保底**：`Pre-Lit` 超时（`100 ms`）后仍会开背光，且 `UniXNU` 日常线仍保持 `10 Hz` 扫描（停扫 M5 在 HOLD），因此不能跳过本机分阶段门禁。 |
| **macOS 壁纸管理** | `tooling/k27/still-wallpaper.sh`（`Type=linked`，顶层 `Idle` 已被 `WallpaperAgent` 丢弃） | `EFI/Tools/power/still-wallpaper.sh`（已实现 `Type=linked` 与 `root`/`_securityagent` 兜底） | **本机核心逻辑已覆盖**：仅剩迁移版本键与系统级 Store 留作 P2 按需调查（见 §6.1）。 |

### 0.2 许可证净室红线

`UniXNU-xiaomipad8pro` 采用 `GPL-2.0-or-later` / `BSD-2-Clause-Patent`（`DirectMetal` 为独立二进制包），而 `nullarc` 中 `src/phxaccel` 与 `src/nmplugin` 受 **PolyForm Noncommercial 1.0.0** 约束、`src/phxbringup` 为 `MIT / GPL-2.0-only`。真机侧编码时**只依据本文档整理的 macOS 行为规范、硬件寄存器规范与干净设计要求独立编写代码**，严禁跨许可证复制外部源码。

### 0.3 用户态插件（`NVMTLDriver.bundle`）真机实际路径、`NVMTL_RELEASE=1` 约束与双重备份 SOP

> **高危纠正（已于 2027-01-01 真机 `ioreg`/`lsof`/`strings` 实证）：**
> 1. **真机实际加载路径为 `/Library/GPUBundles/NVMTLDriver.bundle`，并非 `PhxGPU/NVMTLDriver.bundle`！** 本机 `NMXAccel` 的 `"MetalPluginName"` 为 `"../../../Library/GPUBundles/NVMTLDriver"`，所有进程（含 `WindowServer`/`loginwindow`/`Finder`）实际映射 `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver`（独立实体目录，**不是**指向 `PhxGPU` 的软链；`/System/Library/CoreServices/CoreTypes.bundle/Contents/Library/PhxGPU/NVMTLDriver.bundle` 存的是更早的旧二进制）。只有 `/Library/GPUBundles/nvmtl` 是软链 → `.../PhxGPU/nvmtl`（内含 `nvrm610.conf`，当前内容为 `NVMTL_WS_WAIT_INTERNAL=1`）。
> 2. **严禁直接盲用 `nullarc/tools/phxctl/plugdeploy.sh`**：该脚本默认源路径写死为 `/Users/dripside/gpu/nmplugin/NVMTLDriver.new`，且只部署到 `PhxGPU/NVMTLDriver.bundle`（更新不到线上实际加载的 `/Library/GPUBundles/NVMTLDriver.bundle`），同时 `:13` 的 `printf '%b' "${1:-}" > $C` 若未传入完整配置行还会清空软链过去的 `nvrm610.conf`！
> 3. **线上插件为 `NVMTL_RELEASE=1` 构建**：在 `NVMTL_RELEASE=1` 下，构造函数 `nvmtl_conf_knobs()`（`NVMTLObjects.m:85-93`）会 **`unsetenv` 清除所有 `NVMTL_*`/`NVK_*`/`NAK_*`/`NVRM_*` 环境变量**（只读 `/Library/GPUBundles/nvmtl/nvrm610.conf`），且 `nvlog()`（`NVMTLDevice.m:106-112`）**不写 `/tmp/nvmtl.log`**，仅将命中 `nvmtl_log_failure()` 的错误发往 `syslog`（`NullMoth:`）。需要抓取完整诊断日志时，须用 `NVMTL_RELEASE=0 ./build.sh <Vulkan-Headers-include-dir>`（注：本机默认 `$HOME/gpu/Vulkan-Headers/include` 不存在，须先备妥或传入真实路径）临时编译诊断版，验收转正时务必切回 `NVMTL_RELEASE=1`。
> 4. **`WindowServer` 直接加载 `NVMTLDriver.bundle`**：插件若崩溃、链接符号错误或清空关键配置，重启后同样会导致无法进入桌面。

每次改动 `src/nmplugin/` 时必须严格执行以下步骤：
1. **先确认工作区干净，并做部署前双重备份（实装二进制 + `nvrm610.conf`）**：
   ```bash
   # 先确认 /Users/boyce/Downloads/nullarc 无未归档脏改动，再备份实装路径：
   TS=$(date +%Y%m%d-%H%M%S)
   sudo mkdir -p /Users/Shared/gpu/backup
   sudo cp -p /Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver \
              /Users/Shared/gpu/backup/NVMTLDriver.$TS
   sudo cp -p /Library/GPUBundles/nvmtl/nvrm610.conf \
              /Users/Shared/gpu/backup/nvrm610.conf.$TS
   cat /Users/Shared/gpu/backup/nvrm610.conf.$TS
   ```
2. **先进程级隔离验证，后原子替换并验证单 App，最后再重启验证 `WindowServer`**：
   - 优先通过独立 CLI 探针（如 `mtlprobe`、`clearprobe`）测试新编译产物；
   - 部署到 `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/` 时采用“同目录临时文件 + `chown root:wheel` + `chmod 755` + `mv` 原子替换 + `codesign --force --sign - /Library/GPUBundles/NVMTLDriver.bundle` + `codesign --verify --strict`”，且**确认 `/Library/GPUBundles/nvmtl/nvrm610.conf` 保留原有 `NVMTL_WS_WAIT_INTERNAL=1` 等配置行**；
   - 部署后先不重启（此时已运行的 `WindowServer` 仍驻留旧版二进制，新启动的单个普通 App 如 TextEdit / Photo Booth 会加载新版），验证无崩溃、无渲染回退后，再切回 `NVMTL_RELEASE=1` 构建重启验证 `WindowServer`。
3. **故障恢复路径**（若重启后黑屏/卡登录）：
   - 通过 SSH 或 macOS Recovery 终端将 `/Users/Shared/gpu/backup/NVMTLDriver.<TS>` 与 `nvrm610.conf.<TS>` 拷回 `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver` 与 `/Library/GPUBundles/nvmtl/nvrm610.conf`，并执行 `codesign --force --sign - /Library/GPUBundles/NVMTLDriver.bundle`；
   - 或创建 `sudo touch /Users/Shared/gpu/phxboot-off` 临时退回固件 GOP 帧缓冲进系统排障。

---

## 1. 当前已闭环基线速查（截至 2027-01-01，勿重复返工）

以下项目已在真机验证并合入 `EFI @ 6dcb253` / `nullarc @ 8dcda88`：
- **真硬件 ACPI S4 休眠**：1B `AppleACPIPlatform` `_S4` 补丁 + `HibernationFixup 1.5.4`（`hbfx-ahbm=65`）+ `pmset hibernatemode 25 standby 1` + `PhxBringup` b44 内核 18 份固件快照冷重建（`703 ms`）+ `PhxAMDFB` 120 Hz DSC 1.1 / ODM 2:1 面板恢复（`93 ms`），电池态断电唤醒 **`2.368 s`**。
- **GPU 空闲降频与内存泄漏修复**：`mesboot` 启动 `SDMA0` 并修正 `CP_MEC_DOORBELL_RANGE`（B-73/B-74/B-75），空闲降至 **`800 MHz / 0.70 V`**；修复 `nvmtl_surface_keep` 多平面 `4:2:0` 视频 `IOSurface` 泄漏（B-71）；BIOS UMA 已设为 `512 MiB`（早期 6.4 GB UMA 耗尽系统内存的 B-32 已在 `nullarc/BUGS.md:86` 关闭）。
- **外设与控温**：`VoodooGPIO 1.2.0`（触控板原生 GPIO 中断 `0.00 Hz`）、`XHCILagFix 0.2.0`（Ring 0 MSI 等时回收 `0.00 Hz` + 1080p 摄像头 QuickTime 正常）、`SimpleHDA 1.0.3`、`RealtekCardReader 0.9.8`、AX210 Wi-Fi 6 + `GPP6/WLAN` ASPM L1.2、`SSDT-BATT-BIX`、`SSDT-FN-KEYS`（`Fn+K` + `SVRP`）、`amd-cpu-pm`（PM Table `0x004C0007` + `CPB`/`STAPM`）。

---

## 2. 专题一（P0 · 用户态 Metal 插件）：Photo Booth 根因诊断、`.metallib` 内存优化与 Family 护栏

### 2.1 [P0-1] Photo Booth 黑屏三层根因定位与修复（先取证，后选路径）

#### 现状与待区分的三层故障假设
内置摄像头在 QuickTime 下 720p/1080p 正常，但 Photo Booth 收到 `652/652` 帧画面全黑，系统日志仅知 `CIRenderDestination` 要求 `MTLTextureUsageShaderWrite`。在写修复代码前，**必须先区分故障究竟发生在哪一层、哪条纹理创建路径**：

1. **假设 A — 请求 `usage == 0` 或对外汇报的 `texture.usage` 缺少 `ShaderWrite`**：
   - `nullarc/src/nmplugin/NVMTLObjects.m:1413`：
     ```objc
     - (MTLTextureUsage)usage { if (_usage) return (MTLTextureUsage)_usage; if (_parent) return [_parent usage]; return MTLTextureUsageShaderRead; }
     ```
   - 若上游框架（如 `CVMetalTextureCache`）以 `MTLTextureUsageUnknown`（`0`）创建纹理，`_usage` 为 `0` 时 `-[NVMTLTexture usage]` 仅回报 `ShaderRead`，`CIRenderDestination` 在前置校验 `texture.usage & MTLTextureUsageShaderWrite` 时就会直接拒绝渲染！
2. **假设 B — 单平面 `IOSurface` 导入路径的 `linearTilingFeatures` 剥离或缓存复用未升级 `stex`**：
   - 相机与合成帧常走 `nullarc/src/nmplugin/NVMTLDevice.m`（`newTextureWithDescriptor:iosurface:plane:` → `nvmtl_surface_image_create` → `nvmtl_vk_image_create_buffer_alias`）：
     - **多平面分流前提**：若相机 `IOSurface` 为多平面格式（如 `420v`/`420f`，`IOSurfaceGetPlaneCount(surf) > 1`），`nvmtl_surface_image_create` 会直接跳过 `hostOn` 线性别名、走私有 `optimal` 图回退（且对支持 storage 的格式自动设 `stex = 1`）；只有**单平面**格式才会命中 `hostOn` 线性别名路径；
     - **线性特征剥离**：`nullarc/src/nmplugin/nvmtl_vk.c:7607-7615` 依据 **`fp.linearTilingFeatures`** 检查 `VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT`（若不满足会打印 `buffer texture: VkFormat %u linear features 0x%x drop ShaderWrite`，置 `out->storage = 0`）；
     - **首轮缓存命中漏升级**：`nvmtlNewSurfaceTexture:` 的 `cache` 键（`surfID/plane/wxh/pixelFormat/ropt/fbo`）**不包含 `d.usage`**，且 `hostOn` 路径不像私有图回退那样默认尝试置 `stex = 1`。若第一个读取该 `IOSurface` 的 wrapper 以 `wantStex = 0` 建了缓存，随后 `CIRenderDestination` 以 `wantStex = 1` 命中缓存时，虽然 `alias->_usage = d.usage` 对外声称支持 `ShaderWrite`，但底层 `backing->_i.storage` 仍是 `0`！
3. **假设 C — 常规 `optimal` 纹理路径（如 sRGB 目标）无法建 Vulkan storage image**：
   - `NVMTLDevice.m:867-881` → `nvmtl_vk.c:1945`（`nvmtl_vk_format_is_storage(vkfmt)` 检查 `optimalTilingFeatures`）：Vulkan 中所有 `*_SRGB` 格式均不含 `VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT`，创建后会打印 `pixel format %lu asked for ShaderWrite and NVK cannot make it a storage image — shader writes to it will be LOST`。

#### 执行步骤与精确技术约束
- **Step 1（纯诊断取证，注意 `NVMTL_RELEASE=0`）**：
  - 因线上插件为 `NVMTL_RELEASE=1`（不写 `/tmp/nvmtl.log` 且过滤常规 `nvlog`），先检查 `syslog` 中是否已有 `NullMoth:` 报错，再按 §0.3 SOP 编译临时 **`NVMTL_RELEASE=0`** 诊断版（无需重启，仅新启动 Photo Booth 即可加载新版）抓取完整 `nvlog`，记录 Photo Booth 进程内的精确参数：**路径（`normal` vs `iosurface:host` vs `iosurface:private`）、`IOSurfaceGetPlaneCount(surf)`、`d.pixelFormat`、请求的 `d.usage`、返回的 `t.usage`、`t->_stex`（`_i.storage`）**，以及 `CIRenderDestination` 的具体报错文本。
- **Step 2（按命中的真实层级修复，注意两处关键 Vulkan 规范修正）**：
  - 若命中 **假设 A**：核对 `d.usage == MTLTextureUsageUnknown (0)` 时 Apple 原生 Metal 的 `texture.usage` 返回约定与底层默认 `wantStex` 行为。
  - 若命中 **假设 B**：检查 `:940` host-import 线性别名是否因 `linearTilingFeatures` 丢失 `ShaderWrite`（若是，对请求 `ShaderWrite` 或缓存共享的 `IOSurface` 需走支持 `STORAGE_IMAGE_BIT` 的私有 `optimal` 图 GPU 拷入拷出，或在 `:940` 支持线性 storage 时像 `:977` 一样预先开启 `stex`）。
  - 若命中 **假设 C（sRGB `optimal` 纹理双视图方案）**，务必遵守以下三条硬约束：
    1. **常量值修正**：Khronos Vulkan 标准中 `VK_IMAGE_CREATE_EXTENDED_USAGE_BIT` 的精确值为 **`0x00000100`**（切勿误写为 `0x00000080`，后者是 `VK_IMAGE_CREATE_BLOCK_TEXEL_VIEW_COMPATIBLE_BIT`；最好直接使用 SDK `vulkan_core.h` 宏名）。
    2. **不可直接套用 `nvmtl_vk_view_guard` 处理默认同格式视图**：`nvmtl_vk.c:1631` 在 `vkfmt == img->fmt` 时直接 `return 0`，不会填充 `VkImageViewUsageCreateInfo`！因此若底图以 sRGB `fmt` + `VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT | VK_IMAGE_CREATE_EXTENDED_USAGE_BIT` + `VK_IMAGE_USAGE_STORAGE_BIT` 创建，在 `nvmtl_vk.c:1964` 创建默认采样/附件视图 `out->view`（同为 sRGB `fmt`）时，**必须显式构造 `VkImageViewUsageCreateInfo`（剥掉 `VK_IMAGE_USAGE_STORAGE_BIT`）挂入 `vci.pNext`**，并为 compute/fragment storage 绑定槽单独创建配对线性格式（`nvmtl_vk_srgb_pair(vkfmt)`）的 `storage_view`。
    3. **sRGB 色彩转换一致性校验**：Apple Metal 向 sRGB 纹理执行 `texture.write(linearColor, gid)` 时是否由硬件/着色器执行 linear→sRGB 编码，而 Vulkan 线性 `_UNORM` `storage_view` 写入的是原始数值（不会自动做 sRGB 伽马压缩）！若采用双视图，必须写独立探针对比线性值（如 `0.5f`）写入再采样读回的结果是否出现亮度/伽马偏暗或偏亮，验证无色彩失真后再放行。

---

### 2.2 [P0-2] `.metallib` 容器加载测量与内存优化（借鉴 `UniXNU` `W-449`，严守 `_raw` 兼容边界）

#### 背景与本机源码真实机制（修正四项边界）
`UniXNU`（`DirectMetal v1.3.4`，`W-449`）在 `arm64e` macOS 27.3 上发现某系统图形库达 `188.6 MB` 而目标 GPU 段仅 `2.8 MB`，改为按需加载后大幅降低了进程内存与首次滚动停顿。

核查本机 `nullarc` 源码，**闭包持有外层整块 `NSData *lib` 的机制确实存在**：
- `NVMTLDevice.m:1422`（`newLibraryWithURL:`）与 `:1440`（`nvmtlLibraryFromPath:`）通过 `dataWithContentsOfURL:` / `dataWithContentsOfFile:` 将整个库文件读入堆缓冲；
- `NVMTLLibraryLoad.m:1012`（`nvmtl_index_from_record`）在默认 `nocopy=1` 时通过 `initWithBytesNoCopy:... deallocator:^(void *p, NSUInteger l) { (void)lib; }` 让每个函数切片强引用整块外层 `lib`。

**但在设计优化与验收时，必须明确以下 4 条源码事实与限制：**
1. **冷启动全量哈希仍在**：首次遇到未记录 `lk1-*.bin` 的库文件时，`NVMTLLibraryLoad.m:1111` 仍会调用 `nvmtl_lib_sha256(lib)` 顺序读取全部字节计算 SHA-256；因此 `mmap` 省页主要体现在 **`lk1`（首尾 64 KiB `nvmtl_lk1_edge`）与磁盘索引 `idx` 已命中后的热启动**，以及内核内存紧张时对干净文件页的回收能力。
2. **`NSDataReadingMappedIfSafe` 是提示（hint）而非强制保证**：Apple Foundation 文档规定 `MappedIfSafe` 仅在系统判定安全（本地非压缩常规文件等；注意 macOS 系统卷大量文件带 APFS `UF_COMPRESSED` `decmpfs` 透明压缩！）时才真正走 `mmap`，不能想当然认为改动后必然 0 Dirty，**一切以真机 `vmmap` 实测为准**。
3. **LRU 计费机制澄清**：`nvmtl_translate_metallib_k`（`NVMTLLibraryLoad.m:1151-1179`）对 `NVMTLLazyAirs` 已按 `blobBytes * 8` 放大计费，并设有最多 `16` 个库的 LRU 淘汰上限；真实可优化的空间在于：**当 `lib.length` 远大于 `blobBytes`（如 fat 多架构容器或含大量无关段）时，在被 16 项 LRU 淘汰前，存活项仍会钉住整块外层 `lib`**。
4. **严禁破坏 `NVMTLDynamicLibrary` 与动态库链接对 `_lib->_raw` 的全部 4 处硬依赖！**
   - `NVMTLLibraryLoad.m:2341-2369` 中，`-[NVMTLDynamicLibrary serializeToURL:error:]`、`-[NVMTLDynamicLibrary airData]`、`nvmtl_new_dylib()`（校验 `l->_raw` 的 `"MTLB"` 魔数与 `b[0x0A] == 2` 并解析 `nvmtl_mtlb_dynamic`），以及 **`NVMTLLibraryLoad.m:1961`（普通库链接导入动态库时调用 `nvmtl_mtlb_dynamic(owner->_raw, NULL, &imports)`）**，**共 4 处直接读取 `_lib->_raw`**！
   - 此外，`nvmtlLibraryFromPath:`（`NVMTLDevice.m`）目前只保存了 `lib->_rawPath` 而未设 `_raw`，且 `NVMTLLibraryLoad.m` 尚未实现从 `_rawPath` 回读的逻辑。
   - 因此**绝不能简单把 `newLibraryWithURL:` 的 `lib->_raw = d` 删掉改成 `_rawPath`**！若对大体积普通库做紧凑切片（当 `blobBytes << lib.length` 时把有效 AIR blobs 拷入独立紧凑缓冲以释放外层大 `lib`），必须在上述全部 4 处统一改为辅助函数 `nvmtl_lib_raw_bytes(NVMTLLibrary *)`（优先返回 `_raw`，为空时按 `_rawPath` 懒加载回读），或先检查非动态库且无动态导入表后再释放 `_raw`。

#### 执行步骤
1. **先测真机基线（不改代码）**：在 Tahoe 26.7.3 上用 `vmmap -summary <PID>` 记录 `WindowServer`、Safari、TextEdit、Photos 当前 `MALLOC` Dirty 与 `mapped file` 基线；如需采集 `library index:` 中的 `bytes=` 与 `blobBytes`（`NVMTL_RELEASE=1` 不输出该日志），可用临时 `NVMTL_RELEASE=0` 诊断版对非关键 App 或独立探针采样，核实 x86_64 Tahoe 系统 `.metallib` 是否同样存在百兆级 fat 容器。
2. **分步实施与 A/B 验证**：
   - 先对本地文件路径启用 `NSDataReadingMappedIfSafe`，复测热启动耗时与 `vmmap` Dirty/Clean 变化（确认 APFS 压缩卷下的真实映射效果）；
   - 若实测确实存在 `lib.length >> blobBytes` 的大容器驻留，再为非动态库（保留 `MTLLibraryTypeDynamic` `_raw` 完整兼容与单测）实现磁盘索引命中后的紧凑缓冲切片（或 `pread` 目标偏移区间）。

---

### 2.3 Metal Family（Apple4+ / Apple7）回归红线：保留当前 `supportsFamily:` 不动！

- **当前状态**：`nullarc/src/nmplugin/NVMTLDevice.m:2058-2065`（`-supportsFamily:`）目前仅对 `MTLGPUFamilyMac2`、`MTLGPUFamilyCommon1..3`、`2001`、`5001` 返回 `YES`，对所有 `MTLGPUFamilyApple1..9` 均返回 `NO`。
- **为什么现在绝不能照搬 `UniXNU` 全局开启 `Apple7 = YES`**：
  1. **已知必现陷阱尚未实现**：`nullarc/src/nmplugin/NVMTLGL.m:271` 中：
     ```objc
     - (void)setImageblockWidth:(NSUInteger)w height:(NSUInteger)h {}
     ```
     **目前是完全空的桩函数！** 而 `UniXNU`（`gpu-userspace.md:1369`）已实证：一旦向系统报告 `Apple4+ = YES`，`WindowServer`（QuartzCore 背景毛玻璃）会立即启用 `32×32` compute imageblock 模糊核并调用 `setImageblockWidth:height:`；空桩会导致该核按 `1×1` 范围运行，**桌面毛玻璃直接变成品红色块**！
  2. **框架不会普遍自动回退**：许多 Apple 私有框架一旦看到 `supportsFamily:Apple7 == YES`，会直接选用 Tile Shader / Raster Order Group / Imageblock / SIMD Matrix 路径，管线创建返回 `nil` 时往往直接断言崩溃或黑屏，并不会退回 `Mac2` 路径。
- **硬性规则**：**保持 `NVMTLDevice.m` 现有 `supportsFamily:` 返回值不变**。未来若为特定计算框架（如 `llama.cpp` / `ggml`）探索 Apple Family，必须先完成 `setImageblockWidth:height:` 等能力补齐与逐项 selector 审计，并严格门控在默认关闭的开关下按单进程实验（**注意**：`NVMTL_RELEASE=1` 会清除 `NVMTL_*` 环境变量，因此单进程门控须在 `NVMTL_RELEASE=0` 下通过环境变量测试，或在 `/Library/GPUBundles/nvmtl/nvrm610.conf` 中参考 `NVMTL_NVENCVT` 实现按进程名白名单，严禁全局开启）。

---

## 3. 专题二（P1 · 续航深挖）：B-73 GFXOFF 逐核/驻留率严谨实验矩阵

### 3.1 现有工具与观测盲区修正

`nullarc/BUGS.md`（B-73）记录电池静置开启 GFXOFF 后 GPU 省 `0.47 W`，但 CPU 与其余部分多耗 `0.8 W`、Core 0/1 C0 升高。在通过实验定位因果前，必须先补齐以下 **3 个观测缺口**：
1. **`amd-cpu-pm pmtable` 默认未打印逐核 C0/CC6 与 `0x370` GFXOFF 驻留率**：
   - `EFI/Tools/power/amd-cpu-pm.c:324-345` 虽然已在循环里从 PM Table `0x004C0007` 缓冲区读出了 8 个核心各自的 C0（`0x8E4 + i*4`）、C1（`0x904 + i*4`）、CC6（`0x924 + i*4`），但最终 `printf` 只输出了 `c0_sum / 8.0f` 平均值，看不见 Core 0/1 与 Core 2..7 的分化；且尚未打印偏移 **`0x370`**（硬件实际 GFXOFF 驻留百分比）。
   - **前置小改动**：先在 `Tools/power/amd-cpu-pm.c` 的 `cmd_pmtable` 中追加输出 `gfxoff_pct`（`pm_f32(buf, 0x370)`）以及 8 核明细行（例如 `core_c0: c0=%.1f%% c1=%.1f%% ... c7=%.1f%%` 和 `core_cc6: ...`），**同时保持原有 6 行输出与键名不变**，以免破坏 `phase0d-probe.sh` 与 `battery-saver-agent.sh` 的既有正则解析。
2. **`debug.phx_gfxoff_active` 与 `debug.phx_gfxoff_us` 各自的观测陷阱**：
   - `nullarc/src/phxbringup/PhxBringup.cpp:1467` 只要 SMU 对 `PHX_PPSMC_AllowGfxOff` 返回 `resp == 1` 就置 `gGfxOffActive = 1`。即使 SMU 接受了请求，GPU 也可能被内部条件挡住未真正进 GFXOFF；
   - **关键源码约束**：`PhxBringup.cpp:1363-1365` 仅在 **`gfxOffDisallow()` 退出 GFXOFF 时**才累加 `gGfxOffUs`！因此在组 C（`delay_ms = 3000`）若 GPU 整整 60 s 一直睡在 GFXOFF 里一次未醒，`entries`/`exits` 与 **`phx_gfxoff_us` 增量都会是 `0`**；相反，若每 <3 s 就有提交导致一次没进过，`entries`/`exits`/`phx_gfxoff_us` 也都是 `0`！因此**必须以 PM Table `0x370` 硬件驻留率 + `debug.phx_gfxoff_active` 状态共同判定**（如需精确核对 `phx_gfxoff_us`，在 60 s 窗口采样结束后再 `sysctl -w debug.phx_gfxoff=0` 触发一次退出结算）。
3. **固定无关变量与防采样污染（两条硬禁令）**：
   - 第一轮全程固定 `debug.phx_gfxoff_drain_us = 0`，并先确认 `/private/var/db/redmibook-power/conf` 中 **`gpu_gfxoff=0`**（避免 `com.redmibook.battery-saver` 在电源/暗屏切换、尤其是组 D `pmset displaysleepnow` 时调用 `apply_dark()` 将 `debug.phx_gfxoff_delay_ms` 强行覆写为 `50` 并打开 `phx_gfxoff=1`）；
   - **严禁在采样窗口内执行 `sudo bash Tools/power/power-audit.sh` 或任何 GC 范围 MMIO 读取！** `power-audit.sh:104` 会运行 `phxctl regs 0x16600 0xec48 0xee6b`（`0xec48`/`0xee6b` 属 GC/RLC 寄存器，直接触发 `gfxOffDisallow()` 人为唤醒 GPU），且会运行 `top`/`powermetrics`/`log show` 干扰静置功耗。采样必须改用**无 GC MMIO 读取的轻量脚本**（如扩展后的 `Tools/power/phase0d-probe.sh`，只读 `AppleSmartBattery` + `amd-cpu-pm pmtable --nowait` + `sysctl`）。

### 3.2 第一轮免重启四组实验矩阵（电池态，50% 固定亮度，静置桌面）

| 组别 | `phx_gfxoff` | `phx_gfxoff_delay_ms` | 场景说明 | 必须同步采集的 6 项指标（每组静置 60 s 采样 3 次） |
| :-: | :-: | :-: | :--- | :--- |
| **A** | `0` | — | 关闭基线 | ① `gfxoff_active` 及 `entries`/`exits` 增量（窗口结束后切一次 `phx_gfxoff=0` 再读 `phx_gfxoff_us` 增量）；<br>② PM Table `0x370`（真实硬件 GFXOFF %）；<br>③ PM Table `0x8E4`/`0x8E8`（Core 0/1 C0%）与 `0x8EC..0x900`（Core 2..7 C0%）；<br>④ PM Table `0x924`/`0x928`（Core 0/1 CC6%）；<br>⑤ PM Table `socket` / `cores` / `noncore` 瓦数；<br>⑥ 电池整机放电瓦数（`AppleSmartBattery` 实时瓦数 + 库仑计，**使用扩展版 `phase0d-probe.sh`，严禁跑 `power-audit.sh`**）。 |
| **B** | `1` | `100` | 高频进出复现组 | 同上（核实 `entries/s` 频率与 Core 0/1 C0 升高幅度） |
| **C** | `1` | `3000`（参考 `UniXNU` `W-404a` 亮屏长门限） | 低频进出对照 | 同上（**先看 `0x370` 是否 >80%**：若 `0x370 ≈ 0%` 说明桌面后台 <3s 就有 GPU 提交；若 `0x370 > 80%` 且 `entries` 极少，对比此时 Core 0/1 C0 是回落正常还是依然 ~90%） |
| **D** | 亮屏 `0` / 暗屏 `1` | `100` | 仅灭屏开启组 | `pmset displaysleepnow` 灭屏稳定 60 s 后采集上述 6 项，对比暗屏下 `phx_gfxoff=0` vs `1` 的**真实净整机瓦数** |

### 3.3 第二轮隔离实验（需重启，仅当组 C 证实常驻 GFXOFF 仍抬高 Core 0/1 C0 时执行）
- 在 `boot-args` 临时加入 **`-amdnoidle`**（保留 `AMDRyzenCPUPowerManagement` 的 PM Table 遥测，但停用其自定义 CC6 idle loop，退回 XNU 原生空闲路径），重复组 A 与组 B，区分究竟是 `AMDRyzenCPUPowerManagement` 自定义 idle loop 与 GFXOFF 存在硬件状态交互，还是 Phoenix SMU 13.0.4 固件固有行为。

---

## 4. 专题三（P1 · 显示可观测性与帧节拍）：先建 `FlipTrace` 再核查 DRR 帧率

### 4.1 为什么不能直接拿 `zc_flips` 当真实上屏帧率？

1. **`zc_flips` 只计寄存器写入，未等硬件锁存**：
   - `nullarc/src/phxaccel/accel/phxfb.cpp:1438-1460` 在调用 `zcProgramFlipLocked()` 写完 `SURFACE_ADDRESS_HIGH/LOW` 后立即执行 `OSAddAtomic64(1, &gZcFlips)` 返回，**并未调用 `:1224` 的 `zcWaitFlipLatchedLocked()`**。若同一 VBlank 周期内提交了两次翻转，前一次会被覆盖而从未上屏，但 `zc_flips` 仍会 `+2`。
2. **`PhxDRR` 已联动更新软件帧周期**：
   - `phxfb.cpp:645-654` 在每次修改 `OTG_V_TOTAL` 时，已经按 `actualMilliHz` 原子更新了 `fFrameNs` 与 `gPhxFrameAbs`。
   - 因此，要检验 RedmiBook 在拔电 `60 Hz` DRR 上限（`bat_drr_max_hz=60`）与插电 `120 Hz` 下是否存在类似 `UniXNU` `W-496` 的合成器错拍（例如 60 Hz 实际只上屏 ~48 帧/秒），**必须先把可信的逐帧锁存追踪建起来**。

### 4.2 [P1-2] 在 `PhxAMDFB` 实现 256 槽 `FlipTrace` 环（对标 `UniXNU` `W-457` / `W-510`）

在 `nullarc/src/phxaccel/accel/phxfb.cpp` 中增加一个轻量级 256 槽环形缓冲区（平时仅几次原子/单锁写入，通过只读 `sysctl debug.phxfb_flip_trace` 格式化输出），覆盖以下两项核心能力：

1. **四层帧率与异常分拆统计**：
   - **提交层**：`WindowServer` 调用呈现事务的到达时间戳与 `surfaceID`；
   - **硬件锁存层**：下一次翻转或 VBlank Tick 时读取 `zcReadEarliestInuse(r, p)`（`phxfb.cpp:1185`）与 DCN `OTG` 帧号，确认上一帧是否真正被 HUBP 锁存扫描（标记**同帧覆盖丢弃帧 dropped**、**内容未变重复帧 repeat**，并统计真实上屏帧间隔的 p50 / p99）；
   - **VBlank / DRR / 背光层**：记录 `OTG_V_TOTAL` 变帧（48/60/120 Hz）、软件 `vblFire` Tick 以及 `displayPower(false/true)` / 背光 PWM 切换时刻（用于暗屏唤醒闪烁排障，对标 `W-510`）。
2. **在屏被写（Write-While-Scanned）撕裂检测（对标 `UniXNU` `W-457`）**：
   - `UniXNU` 在 `native-gop-display.md:531-546`（`W-457`）发现：切换刷新率期间，`WindowServer` 有时不等旧帧下屏就直接往仍在扫描的 `IOSurface` 里提交下一帧 GPU 绘制！
   - 为复现这一诊断能力，每条翻转记录应同时记下三个 GPU 序号：`fence`（翻转放行时判定的完成序号）、`wrote`（翻转编程完查询该 surface 最新写入作业序号）与 `wrote_end`（该 surface 被下一帧正式替换下屏前再次查询的最新写入序号）。一旦 `wrote_end > fence`，即确证发生了**在屏抢写**。
3. **顺手完成的只读核查（对标 `UniXNU` `W-513`）**：
   - 解锁及窗口动画后检查 `/usr/bin/log show --last 2m --predicate 'process == "WindowServer"'`，确认 `IOFramebuffer` 路径无每帧色彩/伽马拒绝日志刷屏；并实测拔电 `60 Hz` DRR 与插电 `120 Hz` 拖动窗口时的四层帧率是否对齐。

---

## 5. 专题四（P1 · 暗屏节能）：遵循审计规范的暗屏 Stage 1 与 `Pre-Lit` 唤醒序

严格以现有 [`Tools/power/NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md`](Tools/power/NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md)（§3 优化 1，L286–L315）为准，**不对收益与零闪屏作过度承诺**：

1. **客观收益预期**：
   - 暗屏基线中 `~3.38 W` 是**片外总功耗**（包含 LPDDR5、面板 TCON/偏压及 Wi-Fi/NVMe 等全部外设）。
   - Stage 1 停止 `3200×2000 @ 48 Hz`（`1.23 GB/s`）内存读取的**直接 DRAM 动态功耗节省估算仅约 `0.05–0.1 W`**；能否获得更大收益取决于停取数后 SoC/内存能否进入更深低功耗态（注：实机 `SMU 0x12` bit 27 `FEATURE_ZSTATES_BIT` 在接电与拔电态均读出 `0`，切勿假定 Z8/Z9 必然生效，一切以电池 `pmtable` + 整机瓦数 A/B 实测为准）。
2. **Stage 1 硬性边界（链路不动）**：
   - 持 `OTG_MASTER_UPDATE_LOCK`（`0x504A`），将 ODM 2:1 双段 OPP 均切至 DPG 纯黑，等 VBlank 锁存后停 `HUBP0/1` 取数；
   - **必须保留** ODM、`DSC0/1`（HBR2×4 净带宽 `17.28 Gbps` 带不动未压缩 `20.32 Gbps`）、OTG、eDP 链路以及 **`2 Hz` 暗屏 VBL 心跳**（`phxfb.cpp:488`，防 CoreDisplay 延后 ~15 s 的断电 flush 死锁 `WindowServer`）。
3. **借鉴 `UniXNU` `Pre-Lit` 唤醒顺序，并保留超时兜底与回滚开关**：
   - `displayPower(true)` 亮屏时，在背光保持关闭（`0`）的前提下：先解除 SMU/FCLK/DCFCLK 低频限制 → 恢复 `HUBP0/1` 取数、切回活跃刷新率并等待 VBlank 锁存（配合 §4.2 `FlipTrace` 记录耗时；若等待超时仍须放行点亮背光并计数 `lit_timeouts`，防止永久黑屏）→ 最后恢复背光亮度。
   - 必须配备独立 `sysctl` 开关（默认 `0`），通过 **连续 20 次息屏唤醒 + 5 分钟长暗屏 0 黑屏/花屏/WindowServer 崩溃** 门禁后才可默认启用。

---

## 6. 专题五（P2 · 系统与外设进阶）：壁纸按需核查与 NVMe ASPM L1.2

### 6.1 [P2-1] 静态壁纸：本机核心保护已就位，仅在证实回退时调查迁移键

> **纠偏说明（对照 `UniXNU` `gpu-userspace.md:1085-1089` 与本机 `Tools/power/still-wallpaper.sh`）：**
> 1. `UniXNU` 已证实 `WallpaperAgent` 写库时会**直接丢弃顶层 `Idle` 键**；本机 `still-wallpaper.sh:113-133` 使用的 `Type = "linked"` **已经同时覆盖桌面与锁屏/空闲壁纸**，无需画蛇添足添加顶层 `Idle`。
> 2. 本机 `still-wallpaper.sh:188-199` **已经实现了** `FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000`（`root`）与 `FFFFEEEE-DDDD-CCCC-BBBB-AAAA0000005C`（`_securityagent`）两个预登录 UID 的写入与 `cmd_restore` 还原。

- **何时介入**：仅当真机在锁屏、长时间闲置或小版本升级后确实观察到回退 `Golden Gate.mov`（或 `log show --predicate 'subsystem == "com.apple.wallpaper"'` 出现 `ChoiceDescriptor provider=default` / `aerials`）时再处理。
- **调查范围与回滚要求**：核查 Tahoe `25G342` 下 `~/Library/Preferences/com.apple.wallpaper.plist` 的 `StoreIndexMigrationVersion = 10` / `SonomaFirstRunMigrationPerformed = YES` 以及 `/Library/Application Support/com.apple.wallpaper/Store/Index.plist` 是否必要；**若新增修改，必须同步在 `still-wallpaper.sh` 的 `cmd_apply` 与 `cmd_restore` 中补齐原文件备份与一键恢复逻辑**。

### 6.2 [P2-2] `GPP8/NVME`（KIOXIA BG5 启动盘）PCIe ASPM L1.2 分步测试
- 因涉及系统启动盘，保持独立排期并准备好应急启动 U 盘 EFI；严格使用保 SMBIOS 脚本 `Tools/power/sync-esp-pcie-pm.sh --nvme-step1`（`CLKREQ#` `0x0102`）→ 重启验盘 → `--nvme-step2`（LTR + 8 B `pci-l1pm-control` `150 µs` `T_PON`），分步核查 I/O 延迟、S4 休眠唤醒与电池功耗；若有异常立即 `--rollback`。

---

## 7. 专题六（P2 大特性与长期储备）：外接显示器三大前置冲突与 VCN 暂缓结论

### 7.1 [P2-3] 外接显示器（HDMI / Type-C DP）：必须先解决的三大架构冲突

在接入 DMUB 与外接模式集之前，`nullarc/src/phxaccel/accel/phxfb.cpp` 现有的实验性 `PhxHDMIHead` 存在 **比 B-70 更严重的显存踩踏与管线冲突**，必须把以下三项作为硬性前置条件一并解决：

1. **前置条件 1 — 消除 `+16 MiB` 物理帧缓冲重叠与 CPU/GPU 地址空间混用（双重致命 Bug）**：
   - `phxfb.cpp:2040-2048`（`PhxHDMIHead::start`）直接在 `fBase + 0x01000000ull`（`+16 MiB`）映射 16 MiB 缓冲并把 `1920×1080×4`（**`16.00–23.91 MiB`**）写满测试色 `0xFF102030`；
   - **更严重的是地址空间混用**：`phxfb.cpp:2021-2023`（`PhxHDMIHead::enableHdmiHw`）直接将 `phys1 = (uint64_t)fBase + 0x01000000ull` 写入 DCN `HUBP1` 表面地址寄存器（`0x34c0 + 0x5c0 + 0x60b/a`）——但 `phxfb.cpp:2569` 的 `fBase` 是 **CPU 物理 BAR0/GOP 地址**，而非内屏 `zcProgramFlipLocked()` 使用的 **GPU MC / DCN GART 地址**（`phx-fb-mc-base = 0x80_0000_0000` 起）！
   - 而在 RedmiBook 上，内屏 `3200×2000×4 = 25,600,000 B` 原生 GOP 帧缓冲占用 **`0.00–24.41 MiB`**（`+26 MiB` `0x01A00000` 起紧接着就是 PSP Ring、74 MiB TMR 与 IH Ring 等控制区）：

     | 区域 | 相对 `fBase` 偏移范围 | 冲突情况 |
     | :--- | :--- | :--- |
     | 内屏 3200×2000×4 GOP 帧缓冲 | `0.00 – 24.41 MiB` | **被 HDMI 1080p 缓冲（`16.00 – 23.91 MiB`）100% 重叠覆盖！**（息屏 `zcReturnHomeLocked` 或回退 GOP 时直接踩坏内屏） |
     | `PhxHDMIHead` 硬编码扫描区 | `16.00 – 32.00 MiB`（写 `16.00 – 23.91 MiB`） | 低半段踩内屏 GOP FB，高半段（`26.00 – 32.00 MiB`）侵入 **`+0x01A00000` PSP Ring / TMR 控制区**；且 `enableHdmiHw()` 将 CPU 物理地址 `fBase` 直接当 GPU MC 地址写入 `HUBP1`！ |

   - **修法**：彻底废弃硬编码 `fBase + 0x01000000ull` 及把 CPU 物理地址直接写给 `HUBP` 的做法！外接头扫描缓冲必须像内屏 Zero-Copy 一样分配在系统内存并通过独立 DCN GART 槽位映射，或在 carve-out 中做严格的地址区间校验并正确转换到 `phx-fb-mc-base` GPU MC 地址空间（避开 `0..phx-bootfb-bytes` 与全部 `PhxBringup` PSP/TMR/FW/Queue/IH 占用区）。
2. **前置条件 2 — DCN Pipe 资源分配与 ODM 2:1 冲突仲裁**：
   - `phxfb.cpp:1194`（`zcProgramFlipLocked`）表明内屏 3200×2000 @ 120 Hz 在 **ODM 2:1** 下已同时占用 **pipe 0（`HUBP0/DPP0`）与 pipe 1（`HUBP1/DPP1`）**，而现有 `PhxHDMIHead` 也试图驱动 pipe 1！
   - **修法**：必须规划明确的 DCN 3.1.4 多头管线分配器——外接头改走空闲的 **pipe 2（`HUBP2/DPP2` + `OTG1`）**，或在外接激活且管线不足时按受控序列将内屏切至单管线（如 60 Hz 单管线）后再释放 pipe 1。
3. **前置条件 3 — `setDcnUnusedPg()` 外接活跃管线豁免（B-70）与 `UniXNU` 外接稳定性经验**：
   - 修复 `phxfb.cpp:817` `setDcnUnusedPg()`，按实际活跃管线位图跳过外接屏正在使用的 `HUBPn/DPPn/DSCn`；
   - 同时吸纳 `UniXNU`（`displayport.md`、`W-483`、`W-508`）验证过的通用实践：① 显示器休眠/重训期间保持对外 `announced (dark)` 不上报假热拔出；② DP AUX 访问做 `32 × 500 µs` 重试；③ 解绑旧扫描帧时若 GART/TLB 失效超时则保留物理页直到确认下屏安全（`W-483`）；④ `PhxBacklight` 与 `panel-rate` 严格匹配内屏防止误控外接屏（`W-508`）。

### 7.2 [储备] VCN 4.0.2 硬件视频编解码（维持暂缓）

- **暂缓依据**：`nullarc/BUGS.md`（B-73）实测电池播放视频时封装功耗为 `5.29 W`（对比静置桌面 `4.58 W` 仅增加 **`+0.71 W`**），日常观影软解开销已经很低，而跨内核队列、Mesa VCN/Vulkan Video、VT 插件与 S4 冷重建的工程量巨大（未实测前不对 VCN 硬件路径本身的净省电瓦数下定论）。
- **未来启动时的架构备忘**：① 严守 `PhxBringup.cpp:4173` 红线（VCN 未初始化前严禁发 `PowerDownVcn` 以免卡死 MP1 SMU）；② 用户态可复用 `NVMTLDevice.m:253-455` 现成留存的 `VTRegisterVideoDecoderWithInfo` / `VTDecoderXPCService` 注入脚手架对接 Mesa RADV `radv_video.c`（注：原版 XNU 下 Safari `com.apple.WebKit.GPU` 受系统沙盒限制，主要服务于 Chrome、QuickTime、IINA 与剪辑软件）。

---

## 8. 修订后执行优先级总表（真机按序单点推进）

| 优先级 | 任务编号与名称 | 涉及仓库 | 前置门禁与验收标准 |
| :-: | :--- | :---: | :--- |
| **P0** | **1. Photo Booth `ShaderWrite` 根因定位与修复**（§2.1） | `nullarc` | 先清理/归档 `nullarc` 本地脏改动，备份 `/Library/GPUBundles/NVMTLDriver.bundle` + `nvrm610.conf`；用临时 `NVMTL_RELEASE=0` 版打印 `planeCount`/`usage`/`storage`/路径取证，区分 A/B/C 层后以 `NVMTL_RELEASE=1` 交付；若走双视图须用 `0x00000100`、显式剥离默认视图 storage 位并验证 sRGB 色彩正确性 |
| **P0** | **2. `.metallib` 容器基线测量与映射优化**（§2.2） | `nullarc` | 先测 Tahoe 实机 `vmmap` 基线（及临时 `NVMTL_RELEASE=0` 版 `library index:` 体积）；实施 `MappedIfSafe` / 非动态库紧凑切片，**100% 保留 `NVMTLDynamicLibrary`（`:2341-2369`）与链接导入（`:1961`）全部 4 处 `_raw` 兼容** |
| **P1** | **3. B-73 GFXOFF 四组严谨实验矩阵**（§3） | `EFI` (`amd-cpu-pm`) + 实测 | 先给 `amd-cpu-pm pmtable` 追加 `0x370` GFXOFF% 与 8 核逐核 C0/CC6（保留原 6 行格式）；确认 `conf` 为 `gpu_gfxoff=0`、固定 `drain_us=0`、**禁跑 `power-audit.sh`**，用轻量采样跑完 A/B/C/D 四组（`0x370` + `active` + 窗口末退出结算 `phx_gfxoff_us`）；视组 C 结果决定是否单跑第二轮 `-amdnoidle` |
| **P1** | **4. `PhxAMDFB` `FlipTrace` 锁存追踪环与 DRR 核查**（§4） | `nullarc` | 先建 256 槽环（区分提交、HUBP 硬件锁存、VBlank、丢弃/重复帧与 `fence/wrote/wrote_end` 在屏被写检测），再实测电池 60 Hz / 插电 120 Hz 真实帧率与日志干净度 |
| **P1** | **5. 暗屏 Stage 1（保留 ODM/DSC/链路/2 Hz VBL + `Pre-Lit`）**（§5） | `nullarc` | 独立 `sysctl` 默认关；ODM 双段 DPG 黑屏 + 停 `HUBP0/1` 取数 + `Pre-Lit` 唤醒（含超时点亮兜底）；通过 20 次息屏唤醒 + 5 min 长暗屏门禁并实测净省电瓦数 |
| **P2** | **6. 静态壁纸回退调查**（§6.1） | `EFI` | 仅在实测发生回退时修改迁移键/系统 Store，且必须同步补齐 `still-wallpaper.sh --restore` 备份恢复 |
| **P2** | **7. `GPP8/NVME` 启动盘 ASPM L1.2 两步验证**（§6.2） | `EFI` | 备妥应急 U 盘 EFI，用 `sync-esp-pcie-pm.sh --nvme-step1` → `--nvme-step2` 隔离验证 |
| **P2** | **8. 外接显示器 HDMI / Type-C DP**（§7.1） | `nullarc` | 先解决 `+16 MiB` 显存重叠、CPU BAR0 `fBase` 误写 GPU MC 寄存器、ODM 2:1 pipe 0/1 冲突（迁往 pipe 2 / `OTG1`）与 B-70 DCN PG 豁免三大前置条件 |
| **储备** | **9. VCN 4.0.2 硬件视频编解码**（§7.2） | `nullarc` | 维持暂缓；未来仅在重度剪辑/录屏需求下按 RADV Vulkan Video + `VTDecoderXPCService` 路线评估 |
