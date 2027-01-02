# Redmi Book Pro 15 2023 黑苹果下一阶段路线图与 `UniXNU` 架构参考手册（v2.4，各项代码补丁已就绪，待上机）

> **更新日期：** 2027-01-02（v2.4：§9 第 1 轮已上机通过，第 2 轮已通过，第 3 轮已通过（暗屏只省约 0.05 W，保持关闭），第 4 轮测试 1 通过后由用户决定结束，第 5、6 轮未做；外接显示器的点亮代码写完并接入 `PhxAccel`，默认关闭，未上过真机；更正电源域与 pipe 的对应关系；NVMe 脚本增加只撤回 NVMe 的选项。v2.3：P0/P1 各项的代码补丁、单元测试与安装/回滚包已完成，上机步骤见 §9；v2.2：补列电池态 S4 开不了机与合盖反复唤醒两个未闭环问题、`nullarc` 未提交改动改为“先提交，严禁清理或 stash”、GFXOFF 实验按 2026-12-31 决定移入储备、补全 `_raw` 读取点清单、修正行号偏移与 Vulkan 头文件位置；v2.1 按真机实态修正 `NVMTLDriver.bundle` 实际加载路径与 `NVMTL_RELEASE=1` 行为、`nullarc` 本地工作区现状、GFXOFF 采样防污染与 `phx_gfxoff_us` 退出结算、`owner->_raw` 链接调用点、HDMI `fBase` CPU/MC 地址混用；v2 已合并 HDMI 重叠/ODM 冲突、Photo Booth 三层诊断与 Vulkan 常量、Apple Family 空桩风险、`still-wallpaper.sh` 现状、`.metallib` `_raw` 边界、`zc_flips` 锁存语义及暗屏收益估算）  
> **目标主机：** Xiaomi Redmi Book Pro 15 2023（Ryzen 7 7840HS / Radeon 780M `1002:15BF` / 512 MiB UMA / 3200×2000 120 Hz eDP / macOS Tahoe 26.7.3 `25G342`）  
> **代码基线：** `EFI` 分支 `nullarc-native-mode` @ `6dcb253`（及本修订）+ `nullarc` 分支 `redmibook-15bf` @ `8dcda88`（`PhxBringup` build 44；**注意**：真机 `~/Downloads/nullarc` 工作区有未提交改动，正在运行的插件就包含它们，**必须先提交，严禁清理或 stash**，见 §0.4；v2.3 起已全部提交到本地分支 `roadmap-v2.2`，未推送）  
> **行号说明：** 本文 `nullarc` 行号均以 `8dcda88` 为准。工作区相对它的偏移：`NVMTLDevice.m` 的 `:867` 及以前为 0、`:940`–`:977` 为 +56、`:1034` 为 +119、`:1139` 起为 +125；`NVMTLObjects.m` 的 `:1413` 起为 +5；`nvmtl_vk.c` 的 `:1964` 及以前为 0、`:7607` 为 +10  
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
> 3. **线上插件为 `NVMTL_RELEASE=1` 构建**：在 `NVMTL_RELEASE=1` 下，构造函数 `nvmtl_conf_knobs()`（`NVMTLObjects.m:85-93`）会 **`unsetenv` 清除所有 `NVMTL_*`/`NVK_*`/`NAK_*`/`NVRM_*` 环境变量**（只读 `/Library/GPUBundles/nvmtl/nvrm610.conf`），且 `nvlog()`（`NVMTLDevice.m:106-112`）**不写 `/tmp/nvmtl.log`**，仅将命中 `nvmtl_log_failure()` 的错误发往 `syslog`（`NullMoth:`）。需要抓取完整诊断日志时，须用 `NVMTL_RELEASE=0 ./build.sh <Vulkan-Headers-include-dir>`（注：本机默认的 `$HOME/gpu/Vulkan-Headers/include` 不存在，请传 `$HOME/Documents/nvmtl-plugin-keep/vulkan-headers-1.4.362`）临时编译诊断版，验收转正时务必切回 `NVMTL_RELEASE=1`。
> 4. **`WindowServer` 直接加载 `NVMTLDriver.bundle`**：插件若崩溃、链接符号错误或清空关键配置，重启后同样会导致无法进入桌面。

每次改动 `src/nmplugin/` 时必须严格执行以下步骤：
1. **先确认 `nullarc` 现有改动已提交（§0.4），并做部署前双重备份（实装二进制 + `nvrm610.conf`）**：
   ```bash
   # 先确认 ~/Downloads/nullarc 的现有改动已全部提交（不要清理或 stash），再备份实装路径：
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

### 0.4 [P0-1] 先提交 `nullarc` 现有改动（所有 `nullarc` 任务的前置）

> **状态：✅ 已完成（2027-01-01，未推送）。** 本地分支 `roadmap-v2.2`：`05472e6`（插件修复）、`eb54735`（`PhxBringup` build 45）、`ab46585`（Photo Booth、`.metallib`）、`394c395`（FlipTrace、暗屏）、`20b619b` 与 `c5a8a78`（外接显示器）。下文保留作记录。

- **现状**：工作区有 9 个已修改文件和 6 个未跟踪文件。2026-12-31 20:01 安装、目前正在运行的 `NVMTLDriver` 已包含其中的插件修复（壁纸与 Dock 残留、滚动卡顿、surface 占用标记），而 `8dcda88` 里没有这些代码。
- **风险**：清理、`stash` 或直接从 `8dcda88` 编译部署，都会让这些已在用的修复从线上插件里消失。
- **分两组提交**：
  1. **插件修复（已安装）**：`src/nmplugin/` 下的 `NVMTLDevice.m`、`NVMTLEventSync.m`、`NVMTLObjects.h`、`NVMTLObjects.m`、`nvmtl_vk.c`；测试 `test_surface_keep.py`、`test_surface_uses.py`、`test_scheduled_after_submit.py`；工具 `tools/iosurf/` 下的 `planeleak.m`、`composite.m`、`schedwait.m`、`scrolltiles.m`、`surfinuse.m`。
  2. **`PhxBringup` build 45（已编译，未安装）**：`PhxBringup.cpp`（`takeHandle()` 轮转分配 BO 句柄）与 `test_native_bo_lifetime.py`。提交说明里写明真机仍在跑 build 44。
- **验收**：提交前单元测试通过，提交后 `git status` 干净。推送需用户另行同意。

---

## 1. 当前已闭环基线速查（截至 2027-01-01，勿重复返工）

以下项目已在真机验证并合入 `EFI @ 6dcb253` / `nullarc @ 8dcda88`（S4 的未闭环部分见 §1.1）：
- **真硬件 ACPI S4 休眠（AC 下已反复验证；电池态只成功过一次 41 s 的短睡，未闭环）**：1B `AppleACPIPlatform` `_S4` 补丁 + `HibernationFixup 1.5.4`（`hbfx-ahbm=65`）+ `pmset hibernatemode 25 standby 1` + `PhxBringup` b44 内核 18 份固件快照冷重建（`703 ms`）+ `PhxAMDFB` 120 Hz DSC 1.1 / ODM 2:1 面板恢复（`93 ms`），电池态那一次断电唤醒耗时 **`2.368 s`**。
- **GPU 空闲降频与内存泄漏修复**：`mesboot` 启动 `SDMA0` 并修正 `CP_MEC_DOORBELL_RANGE`（B-73/B-74/B-75），空闲降至 **`800 MHz / 0.70 V`**；修复 `nvmtl_surface_keep` 多平面 `4:2:0` 视频 `IOSurface` 泄漏（B-71）；BIOS UMA 已设为 `512 MiB`（早期 6.4 GB UMA 耗尽系统内存的 B-32 已在 `nullarc/BUGS.md:86` 关闭）。
- **外设与控温**：`VoodooGPIO 1.2.0`（触控板原生 GPIO 中断 `0.00 Hz`）、`XHCILagFix 0.2.0`（Ring 0 MSI 等时回收 `0.00 Hz` + 1080p 摄像头 QuickTime 正常）、`SimpleHDA 1.0.3`、`RealtekCardReader 0.9.8`、AX210 Wi-Fi 6 + `GPP6/WLAN` ASPM L1.2、`SSDT-BATT-BIX`、`SSDT-FN-KEYS`（`Fn+K` + `SVRP`）、`amd-cpu-pm`（PM Table `0x004C0007` + `CPB`/`STAPM`）。

### 1.1 [P0-2] 已结束：合盖反复唤醒已解决；电池态 S4 不开机只发生过一次，未重现

#### 已知事实（2026-12-31 至 2027-01-01 的 `pmset` 与系统日志）
1. **电池态开不了机**：
   - 02:17 在 AC 下合盖进入 S4，几分钟内拔掉 AC。已登记的 02:21:40 闹钟没有唤醒机器，之后用电池按电源键也没有反应。
   - 插回 AC 后才开机，10:51 从同一份镜像正常恢复：唤醒 `2.4 s`，无 panic，电量几乎没掉，说明期间机器没有在运行。
   - 此前唯一成功的电池态 S4（2026-12-31 17:56）只睡了 41 s，期间没有闹钟到期。**更长的电池态 S4 从未成功过。**
2. **合盖反复唤醒**：
   - 同一晚在 AC 下共进入 S4 76 次，前 75 次都能正常唤醒，但间隔大多只有几分钟。主要原因是 `powerd` 的 `GaugingMitigationActions` 闹钟：AC 下约每 299 s 登记一次，电池下约 3599 s，每次都会完全唤醒机器。
   - 每次休眠写约 1.3 GB 镜像，一晚合计约 100 GB。
   - `hibernatemode 25` 下，`HibernationFixup` 的 `hbfx-ahbm` 不会拦截这个闹钟。
3. **ACPI 基本排除**：`_PTS(4)` 不区分 AC 与电池，也不访问 EC，原因应在 ACPI 之下（EC/BIOS）。`_PTS(5)` 比 `_PTS(4)` 多两次 SMI 调用，所以“关机后电池能开机”不能证明 S4 也正常。

#### 合盖反复唤醒：✅ 已解决（2027-01-02 实测）
- **实测**：接 AC、电池已充满，10:49:24 合盖进入 S4，13:42:55 开盖唤醒，连续睡 2 小时 53 分（10411 s），中间 0 次唤醒；期间没有登记 `GaugingMitigationActions` 或 `CSPNEvaluation`。`kern.hibernatecount = 1`，唤醒 1.4 s，开盖后 120 Hz、零拷贝、GPU 均正常。此前一晚是 76 次。
- **`SSDT-BATT-FULL` 单独证明（14:21）**：合盖那次电池是真充满。之后用电池降到 3701/3850 mAh（96 %）再接 AC，EC 不充电（`IsCharging = No`，电流 0），61 秒后读数变为 3850/3850、`FullyCharged = Yes`，正是补丁要处理的情况。副作用：此时显示 100 %，实际约 96 %，拔电后会回到真实值。
- **还剩一个闹钟**：日历的 `calaccessd.travelEngine.periodicRefreshTimer`，入睡约 7.4 小时后到期，过夜可能醒一次，频率低，暂不处理。
- **原因 1，每 5 分钟一次**：电量 ≥ 96 %、接着 AC、但 `FullyCharged` 为否时，`powerd` 每 299 s 登记一次唤醒闹钟。EC 在未到满容量时就停充（实测停在 `3638/3758 mAh`，`IsCharging = No`），所以这个标志一直不成立。
  - 修法：`SSDT-BATT-FULL.aml` + DSDT `_BST → XBST`。仅当 EC 已停充、AC 在位、不在充放电且电量 ≥ 95 % 时，把剩余容量报成满容量。
- **原因 2，入睡约 2 小时后一次**：`powerd` 的 `CSPNEvaluation`（CoreSmartPowerNap），`pmset powernap 0` 管不到它。修法：关闭系统功能开关 `powerd/CoreSmartPowerNap`。
- 两项都由 `Tools/power/sync-esp-s4-alarms.sh --apply|--rollback|--status` 安装或撤回。已在 ACPI 模拟（13 种电池状态）与 FAT 测试镜像上演练，2027-01-02 08:52 装上真机。
- 这不解决“电池态开不了机”。但闹钟消失后，下表的测试 1 与 2 更容易区分。

#### 待区分的两个假设（均未证实）
- **假设 A**：S4 期间 EC/BIOS 在电池供电下切断了待机电源，电源键因此失效。
- **假设 B**：RTC 闹钟在电池态到期后卡住了开机逻辑，直到 AC 恢复。

#### 区分测试（需用户亲手操作，每次真实休眠前先征得同意）
| 顺序 | 操作 | 结果说明什么 |
| :-: | :--- | :--- |
| 1 | 唤醒状态下拔 AC，等 30 s 再休眠；10 min 后按电源键（期间无闹钟到期） | 不开机：支持假设 A，再用电池态完整关机做对照 |
| 2 | AC 下休眠，断电后立即拔 AC；10 min 后按电源键（约 5 min 内有闹钟到期） | 复现原故障场景 |
| 3 | 仅当 1 正常而 2 失败时做：同 2，但在约 1 min 内、闹钟到期前按电源键 | 区分是闹钟还是“S4 中拔 AC”引起 |

**✅ 测试 1 通过（2027-01-02）**：拔掉电源后 13:53:44 合盖进入 S4，14:06:54 开盖后正常恢复，全程电池供电，休眠 13 分钟，`kern.hibernatecount` 1 → 2，唤醒 1.3 s，GPU 与显示正常。电池态 S4 本身可以开机，假设 A 至少在 13 分钟内不成立；更长时间（过夜）未测。

**⏹ 测试 2、3 与过夜测试不做（用户决定，2027-01-02）。** 不开机只在 2027-01-01 出现过一次，原因没有查明，也没有证明已修好。当时的触发条件之一（S4 中约 5 分钟一次的闹钟）已随第 2 轮补丁消失，再次遇到的机会变小。若再出现：接上电源再按电源键即可恢复；想继续查，从测试 2 开始。

测试 2 的做法（留作以后用）：第 2 轮的补丁去掉了原来那个 5 分钟闹钟，所以要自己设一个，才能重现原故障（S4 中拔 AC + 闹钟在电池态到期）：`sudo bash ~/Documents/s4-battery-test/alarm.sh`。

每次测试后用 `pmset -g log` 里的 `Wake Requests` 核对闹钟的实际时间。

#### 建议验收
- 电池态 S4 连续 5 次按键即开机，其中至少 1 次过夜。
- AC 合盖 1 h 内没有闹钟引起的唤醒。

---

## 2. 专题一（P0 · 用户态 Metal 插件）：Photo Booth 根因诊断、`.metallib` 内存优化与 Family 护栏

### 2.1 [P0-3] Photo Booth 黑屏三层根因定位与修复（先取证，后选路径）

> **状态：✅ 已修复，2027-01-02 08:19 安装，用户确认正常（B-82，`nullarc` `ab46585`）。**
> - **原因是假设 A**：Photo Booth 的画面层设 `framebufferOnly = NO`，纹理因此以 `MTLTextureUsageUnknown` 创建。Metal 对此回报 `0x17`，插件却回报 `ShaderRead`，Core Image 于是拒绝写入。
> - 假设 B 的缓存问题也存在：第二个要写的 wrapper 拿到不可写的底图，写入丢失，已一并修复。假设 C 与此无关：sRGB 目标是 Core Image 自己在这类 GPU 上拒绝的。
> - 探针 `tools/iosurf/ciusage.m`：已安装插件 30 项错 26 项，新插件 0 项错。在屏画面的占用保护（B-79）没有退化：360 帧里混帧为 0。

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

### 2.2 [P0-4] `.metallib` 容器加载测量与内存优化（借鉴 `UniXNU` `W-449`，严守 `_raw` 兼容边界）

> **状态：✅ 已安装（2027-01-02），6 个库在真机上共 +0.9 MB；WindowServer 进程内的收益未单独测（B-83，`nullarc` `ab46585`）。**
> - 本机确有百兆级容器：`QuartzCore` 的 `default.metallib` 为 **160 MB**。6 个系统库（161.7 MB）在每个打开它们的进程里各占一份。
> - 改为映射后，同样 6 个库的进程内存从 **+162 MB 降到 +0.8 MB**，载入从约 100–145 ms 降到约 40 ms。`_raw` 仍然保留，全部读取点不变，因此不再需要“紧凑切片”。
> - 只映射本机无人能改写的文件（只读卷或无写权限），其余照旧读入内存，避免文件被截短时进程崩溃。

#### 背景与本机源码真实机制（修正四项边界）
`UniXNU`（`DirectMetal v1.3.4`，`W-449`）在 `arm64e` macOS 27.3 上发现某系统图形库达 `188.6 MB` 而目标 GPU 段仅 `2.8 MB`，改为按需加载后大幅降低了进程内存与首次滚动停顿。

核查本机 `nullarc` 源码，**闭包持有外层整块 `NSData *lib` 的机制确实存在**：
- `NVMTLDevice.m:1422`（`newLibraryWithURL:`）与 `:1440`（`nvmtlLibraryFromPath:`）通过 `dataWithContentsOfURL:` / `dataWithContentsOfFile:` 将整个库文件读入堆缓冲；
- `NVMTLLibraryLoad.m:1012`（`nvmtl_index_from_record`）在默认 `nocopy=1` 时通过 `initWithBytesNoCopy:... deallocator:^(void *p, NSUInteger l) { (void)lib; }` 让每个函数切片强引用整块外层 `lib`。

**但在设计优化与验收时，必须明确以下 4 条源码事实与限制：**
1. **冷启动全量哈希仍在**：首次遇到未记录 `lk1-*.bin` 的库文件时，`NVMTLLibraryLoad.m:1111` 仍会调用 `nvmtl_lib_sha256(lib)` 顺序读取全部字节计算 SHA-256；因此 `mmap` 省页主要体现在 **`lk1`（首尾 64 KiB `nvmtl_lk1_edge`）与磁盘索引 `idx` 已命中后的热启动**，以及内核内存紧张时对干净文件页的回收能力。
2. **`NSDataReadingMappedIfSafe` 是提示（hint）而非强制保证**：Apple Foundation 文档规定 `MappedIfSafe` 仅在系统判定安全（本地非压缩常规文件等；注意 macOS 系统卷大量文件带 APFS `UF_COMPRESSED` `decmpfs` 透明压缩！）时才真正走 `mmap`，不能想当然认为改动后必然 0 Dirty，**一切以真机 `vmmap` 实测为准**。
3. **LRU 计费机制澄清**：`nvmtl_translate_metallib_k`（`NVMTLLibraryLoad.m:1151-1179`）对 `NVMTLLazyAirs` 已按 `blobBytes * 8` 放大计费，并设有最多 `16` 个库的 LRU 淘汰上限；真实可优化的空间在于：**当 `lib.length` 远大于 `blobBytes`（如 fat 多架构容器或含大量无关段）时，在被 16 项 LRU 淘汰前，存活项仍会钉住整块外层 `lib`**。
4. **严禁破坏对 `_raw` 的任何一处依赖（动态库 4 处，另有 3 个文件也在读）！**
   - **动态库与链接**：`NVMTLLibraryLoad.m:2341-2369` 中，`-[NVMTLDynamicLibrary serializeToURL:error:]`、`-[NVMTLDynamicLibrary airData]`、`nvmtl_new_dylib()`（校验 `l->_raw` 的 `"MTLB"` 魔数与 `b[0x0A] == 2` 并解析 `nvmtl_mtlb_dynamic`），以及 **`NVMTLLibraryLoad.m:1961`（普通库链接导入动态库时调用 `nvmtl_mtlb_dynamic(owner->_raw, NULL, &imports)`）**，**共 4 处直接读取 `_raw`**！
   - **外部函数名**：`NVMTLObjects.m:2615`（`externFunctionNames`）、`:2622`（`functionNames` 靠它剔除外部函数）、`:2627-2629`（`newExternFunctionWithName:`）。`_raw` 为空时，外部函数会混进普通函数列表，`newExternFunctionWithName:` 会返回 `nil`。
   - **`NVMTLSass.m:188-191`**：`_raw` 为空时直接返回 `nil`，否则用它计算库摘要。
   - **`NVMTLDevice.m:1139-1141`（Apple twin）**：目前唯一会在 `_raw` 为空时按 `_rawPath` 映射回读的地方，可作为辅助函数的参考。
   - 此外，`nvmtlLibraryFromPath:`（`NVMTLDevice.m`）只保存 `lib->_rawPath` 而不设 `_raw`，所以按路径加载的库在上述其余读取点本来就拿不到数据，改辅助函数时须一并核对。
   - 因此**绝不能简单把 `newLibraryWithURL:` 的 `lib->_raw = d` 删掉改成 `_rawPath`**！若对大体积普通库做紧凑切片（当 `blobBytes << lib.length` 时把有效 AIR blobs 拷入独立紧凑缓冲以释放外层大 `lib`），必须在上述所有读取点统一改为辅助函数 `nvmtl_lib_raw_bytes(NVMTLLibrary *)`（优先返回 `_raw`，为空时按 `_rawPath` 懒加载回读），或先检查非动态库且无动态导入表后再释放 `_raw`。

#### 执行步骤
1. **先测真机基线（不改代码）**：在 Tahoe 26.7.3 上用 `vmmap -summary <PID>` 记录 `WindowServer`、Safari、TextEdit、Photos 当前 `MALLOC` Dirty 与 `mapped file` 基线；如需采集 `library index:` 中的 `bytes=` 与 `blobBytes`（`NVMTL_RELEASE=1` 不输出该日志），可用临时 `NVMTL_RELEASE=0` 诊断版对非关键 App 或独立探针采样，核实 x86_64 Tahoe 系统 `.metallib` 是否同样存在百兆级 fat 容器。
2. **分步实施与 A/B 验证**：
   - 先对本地文件路径启用 `NSDataReadingMappedIfSafe`，复测热启动耗时与 `vmmap` Dirty/Clean 变化（确认 APFS 压缩卷下的真实映射效果）；
   - 若实测确实存在 `lib.length >> blobBytes` 的大容器驻留，再为非动态库（保留 `MTLLibraryTypeDynamic` `_raw` 与外部函数名查询的完整兼容与单测）实现磁盘索引命中后的紧凑缓冲切片（或 `pread` 目标偏移区间）。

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

## 3. 专题二（储备 · 已搁置）：B-73 GFXOFF 逐核/驻留率严谨实验矩阵

> **状态：已搁置，不在待办内。** 用户已于 2026-12-31 决定 GFXOFF 调查到此为止，GFXOFF 保持关闭（`gpu_gfxoff=0`）。本节仅作存档，除非用户主动重新提出，否则不要执行，也不要再次提议。  
> **保持关闭的注意点：** 已安装的守护进程 `/usr/local/libexec/redmibook-battery-saver` 仍是旧版，`conf` 缺少 `gpu_gfxoff` 键时会按 `1` 处理。仓库版默认值已改为 `0`，重新安装后才生效；在此之前不要删除 `conf` 中的 `gpu_gfxoff=0`。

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
   - **严禁在采样窗口内执行 `sudo bash Tools/power/power-audit.sh` 或任何 GC 范围 MMIO 读取！** `power-audit.sh:103` 会运行 `phxctl regs 0x16600 0xec48 0xee6b`（`0xec48`/`0xee6b` 属 GC/RLC 寄存器，直接触发 `gfxOffDisallow()` 人为唤醒 GPU），且会运行 `top`/`powermetrics`/`log show` 干扰静置功耗。采样必须改用**无 GC MMIO 读取的轻量脚本**（如扩展后的 `Tools/power/phase0d-probe.sh --baseline`，只读 `AppleSmartBattery` + `amd-cpu-pm pmtable --nowait` + `sysctl`；**不带参数的默认模式会读 `0xee7e`/`0xee82`/`0xec48` 等 GC 寄存器，不能用于采样**）。

### 3.2 第一轮免重启四组实验矩阵（电池态，50% 固定亮度，静置桌面）

| 组别 | `phx_gfxoff` | `phx_gfxoff_delay_ms` | 场景说明 | 必须同步采集的 6 项指标（每组静置 60 s 采样 3 次） |
| :-: | :-: | :-: | :--- | :--- |
| **A** | `0` | — | 关闭基线 | ① `gfxoff_active` 及 `entries`/`exits` 增量（窗口结束后切一次 `phx_gfxoff=0` 再读 `phx_gfxoff_us` 增量）；<br>② PM Table `0x370`（真实硬件 GFXOFF %）；<br>③ PM Table `0x8E4`/`0x8E8`（Core 0/1 C0%）与 `0x8EC..0x900`（Core 2..7 C0%）；<br>④ PM Table `0x924`/`0x928`（Core 0/1 CC6%）；<br>⑤ PM Table `socket` / `cores` / `noncore` 瓦数；<br>⑥ 电池整机放电瓦数（`AppleSmartBattery` 实时瓦数 + 库仑计，**使用扩展版 `phase0d-probe.sh --baseline`，严禁跑 `power-audit.sh`**）。 |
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

### 4.2 [P1-1] 在 `PhxAMDFB` 实现 256 槽 `FlipTrace` 环（对标 `UniXNU` `W-457` / `W-510`）

> **状态：🧪 已实现，待上机（`nullarc` `PhxAccel`，默认关闭）。** `sudo sysctl debug.phxfb_flip_trace_on=1` 开始记录，`sysctl -n debug.phxfb_flip_trace` 读出。逐帧标记 shown / DROPPED / SPLIT（两条管线画面不同步）/ LATE，并标出在屏被写（`WRITTEN`），附上屏间隔 p50/p99；刷新率、显示电源与背光事件在同一列表里。
> 日志核查（§4.2 第 3 条）：`WindowServer` 日志里没有色彩或伽马拒绝信息。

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

## 5. 专题四（P1-2 · 暗屏节能）：遵循审计规范的暗屏 Stage 1 与 `Pre-Lit` 唤醒序

> **状态：🧪 已实现，第一次上机发现会提前退出，修正版已装，20 次加 5 分钟长暗屏门禁通过，仍默认关闭（B-86；`nullarc` `PhxAccel`，`debug.phxfb_dark_blank` 默认 `0`）。** 实现要点：
> - 任何一步失败都会当场还原并记入 `debug.phxfb_dark_state`；亮屏时先恢复取数与画面，再点背光；等不到帧也照样点亮，并计入 `debug.phxfb_lit_timeouts`。
> - 整机休眠前总会先还原，S4 路径看不到这个状态。
> - 模拟显示引擎逐帧验证过：取数停止期间，两半屏都必须是黑场。**省电效果已测：约 0.05 W，不值得默认开启（数据见 §9 第 3 轮）。**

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

- **2027-01-01 只读核查**：桌面与空闲仍是静态图（`Type = linked`，`choice.image`），没有回退。只有“屏保”会落到系统默认的航拍视频（日志：`Screen saver is not supported for choice …; falling back to system default`），但仅在熄屏、亮屏前后播放几秒：76 分钟共用 `15 s` CPU。**不值得改。**
- **何时介入**：仅当真机在锁屏、长时间闲置或小版本升级后确实观察到回退 `Golden Gate.mov`（或 `log show --predicate 'subsystem == "com.apple.wallpaper"'` 出现 `ChoiceDescriptor provider=default` / `aerials`）时再处理。
- **调查范围与回滚要求**：核查 Tahoe `25G342` 下 `~/Library/Preferences/com.apple.wallpaper.plist` 的 `StoreIndexMigrationVersion = 10` / `SonomaFirstRunMigrationPerformed = YES` 以及 `/Library/Application Support/com.apple.wallpaper/Store/Index.plist` 是否必要；**若新增修改，必须同步在 `still-wallpaper.sh` 的 `cmd_apply` 与 `cmd_restore` 中补齐原文件备份与一键恢复逻辑**。

### 6.2 [P2-2] `GPP8/NVME`（KIOXIA BG5 启动盘）PCIe ASPM L1.2 分步测试
- 因涉及系统启动盘，保持独立排期并准备好应急启动 U 盘 EFI；严格使用保 SMBIOS 脚本 `Tools/power/sync-esp-pcie-pm.sh --nvme-step1`（`CLKREQ#` `0x0102`）→ 重启验盘 → `--nvme-step2`（LTR + 8 B `pci-l1pm-control` `150 µs` `T_PON`），分步核查 I/O 延迟、S4 休眠唤醒与电池功耗；若有异常立即 `--nvme-rollback`。
- **状态（2027-01-02）：脚本已在配置副本上演练，可以上机。** 两步都只改 `GPP8`/`NVME` 的属性，`PlatformInfo`、`NVRAM` 不变。新增 `--nvme-rollback`，撤回后的配置与原来完全相同。**不要用 `--rollback` 撤回 NVMe**：它会把已在用的 Wi-Fi（`GPP6/WLAN`）L1.2 设置也一起去掉。步骤见 §9 第 6 轮。

---

## 7. 专题六（P2 大特性与长期储备）：外接显示器与 VCN 暂缓结论

### 7.1 [P2-3] 外接显示器（HDMI / Type-C DP）

> **状态：代码完成，未上过真机（2027-01-02，`nullarc` `c5a8a78`，B-11、B-70、B-84）。** HDMI 一路、单一模式 1080p60，默认关闭。能否点亮取决于下面的“未知项”。USB-C 的 DP 还没有开始。

**本机接口（读自本机 VBIOS 的接口表）：**

| 接口 | PHY | DDC | HPD |
| :--- | :--- | :--- | :--- |
| 内屏 eDP | UNIPHY A | DDC1 / AUX1 | HPD1 |
| **HDMI-A**（对象 `0x320C`，编码器 `0x221E`） | **UNIPHY B** | **DDC2**（`0x91`） | **HPD2** |
| USB-C DP | UNIPHY C | DDC3 | HPD3 |

旧记录里“插着 HDMI 时 HPD0/1 = 1”与这张表一致。

**做法：**
1. **独立管线**：内屏 120 Hz 时占 pipe 0、1（ODM 2:1），所以外接头全部用 2 号（`HUBP2/DPP2/MPCC2/OPP2/OTG2/VTG2`）加 1 号编码器。早先写的 `OTG1` 不对：Linux 里管线与时序发生器同号。
2. **碰不到内屏**：`src/amd/phx_dcn314_ext.h` 把 0 号管线的寄存器地址换成 2 号的，内外屏共用的寄存器只放行两项（`OTG2` 自己的分频位、FIFO 重新同步），其余改动一律拒绝并中止，失败时全部撤销。
3. **画面位置**：VRAM 内 `+96 MiB`（8.3 MB），不再放在 `+16 MiB`（那里会踩到内屏 24.4 MiB 的控制台），HUBP 写的是 GPU 地址。
4. **开关**：`debug.phxfb_ext` = `1` 只查看（显示器、EDID、DMCUB 固件；只动 DDC 线），`2` 用彩条画面点亮，`0` 关闭；结果在 `debug.phxfb_ext_state`。系统休眠前自动关闭，唤醒后不自动再开。`debug.phxfb_hdmi=1` 只在已点亮的头上再给 macOS 建一块屏幕。
5. **测试**：`tests/test_ext_head.cpp`（假显示引擎，逐个地址核对没有写到内屏）、`tests/test_ext_glue.py`（从 sysctl 到画面的整条路径）。

**更正（B-70）**：`0x3544/0x3546` 是 `DOMAIN2/3`，即 pipe 2 和 pipe 3（HUBP 与 DPP 一起），不是 `HUBP1/DPP1`；pipe 1 是 `0x3542`，从不断电。昨天的修复（`20b619b`）按错误的标注保护了 pipe 1，现已改为在外接头点亮时保护 pipe 2。

**未知项（按可能卡住的顺序）：**
- **DMCUB 固件**：PHY 与像素时钟由 DMCUB 切换。本机跑的是 GOP 自带固件（`SCRATCH0 = 2`，`dal_fw = 0`），Linux 只向自己的固件发这些命令。`debug.phxfb_ext=1` 会读出命令环里 GOP 留下的历史：有 PHY 命令，说明它认识这些命令，代码才会继续；没有就停在“firmware can't switch the PHY”，那时要加载 `dcn_3_1_4_dmcub.bin`（本机没有，需另行下载并写加载代码）。
- **像素时钟够不够稳、内屏有没有闪动**：两块屏共用参考时钟与回读缓冲，只有真机能看。
- 与 Linux 的已知差别：没有写 `DIG_HPD_SELECT`，也没有写 AUX 焊盘的两个 I2C 位。EDID 读不出来时先查后者。

**点亮之后还要做的**：热插拔、更多分辨率、macOS 正式识别为第二块屏、休眠后恢复。届时吸纳 `UniXNU`（`displayport.md`、`W-483`、`W-508`）的做法：① 显示器休眠/重训期间保持对外 `announced (dark)`，不上报假热拔出；② DP AUX 访问做 `32 × 500 µs` 重试；③ 解绑旧扫描帧时若 GART/TLB 失效超时则保留物理页直到确认下屏（`W-483`）；④ `PhxBacklight` 与 `panel-rate` 严格匹配内屏，防止误控外接屏（`W-508`）。

### 7.2 [储备] VCN 4.0.2 硬件视频编解码（维持暂缓）

- **暂缓依据**：`nullarc/BUGS.md`（B-73）实测电池播放视频时封装功耗为 `5.29 W`（对比静置桌面 `4.58 W` 仅增加 **`+0.71 W`**），日常观影软解开销已经很低，而跨内核队列、Mesa VCN/Vulkan Video、VT 插件与 S4 冷重建的工程量巨大（未实测前不对 VCN 硬件路径本身的净省电瓦数下定论）。
- **未来启动时的架构备忘**：① 严守 `PhxBringup.cpp:4173` 红线（VCN 未初始化前严禁发 `PowerDownVcn` 以免卡死 MP1 SMU）；② 用户态可复用 `NVMTLDevice.m:253-455` 现成留存的 `VTRegisterVideoDecoderWithInfo` / `VTDecoderXPCService` 注入脚手架对接 Mesa RADV `radv_video.c`（注：原版 XNU 下 Safari `com.apple.WebKit.GPU` 受系统沙盒限制，主要服务于 Chrome、QuickTime、IINA 与剪辑软件）。

---

## 8. 修订后执行优先级总表（真机按序单点推进）

| 优先级 | 任务编号与名称 | 涉及仓库 | 前置门禁与验收标准 |
| :-: | :--- | :---: | :--- |
| **P0** | ✅ **1. 提交 `nullarc` 现有改动**（§0.4） | `nullarc` | 插件修复与 `PhxBringup` build 45 分两组提交；严禁清理或 stash；单元测试通过、`git status` 干净；推送另行征得同意 |
| **P0** | ✅ 反复唤醒已解决；⏹ 不开机只出现过一次，未重现，停止测试 **2. 电池态 S4 不开机与合盖反复唤醒**（§1.1） | `EFI` + 实测 | 每次真实休眠测试前征得用户同意，按 §1.1 顺序区分假设 A/B；建议验收：电池态 S4 连续 5 次按键即开机（至少 1 次过夜），AC 合盖 1 h 内无闹钟唤醒 |
| **P0** | ✅ 已上机 **3. Photo Booth `ShaderWrite` 根因定位与修复**（§2.1） | `nullarc` | 第 1 项完成后，备份 `/Library/GPUBundles/NVMTLDriver.bundle` + `nvrm610.conf`；用临时 `NVMTL_RELEASE=0` 版打印 `planeCount`/`usage`/`storage`/路径取证，区分 A/B/C 层后以 `NVMTL_RELEASE=1` 交付；若走双视图须用 `0x00000100`、显式剥离默认视图 storage 位并验证 sRGB 色彩正确性 |
| **P0** | ✅ 已上机 **4. `.metallib` 容器基线测量与映射优化**（§2.2） | `nullarc` | 先测 Tahoe 实机 `vmmap` 基线（及临时 `NVMTL_RELEASE=0` 版 `library index:` 体积）；实施 `MappedIfSafe` / 非动态库紧凑切片，**完整保留 §2.2 列出的全部 `_raw` 读取点**（动态库 4 处，以及 `NVMTLObjects.m`、`NVMTLSass.m`、`NVMTLDevice.m`） |
| **P1** | 🧪 待装 **5. `PhxAMDFB` `FlipTrace` 锁存追踪环与 DRR 核查**（§4） | `nullarc` | 先建 256 槽环（区分提交、HUBP 硬件锁存、VBlank、丢弃/重复帧与 `fence/wrote/wrote_end` 在屏被写检测），再实测电池 60 Hz / 插电 120 Hz 真实帧率与日志干净度 |
| **P1** | ✅ 完成，仅省约 0.05 W，保持默认关闭 **6. 暗屏 Stage 1（保留 ODM/DSC/链路/2 Hz VBL + `Pre-Lit`）**（§5） | `nullarc` | 独立 `sysctl` 默认关；ODM 双段 DPG 黑屏 + 停 `HUBP0/1` 取数 + `Pre-Lit` 唤醒（含超时点亮兜底）；通过 20 次息屏唤醒 + 5 min 长暗屏门禁并实测净省电瓦数 |
| **P2** | ✅ 无回退，不改 **7. 静态壁纸回退调查**（§6.1） | `EFI` | 仅在实测发生回退时修改迁移键/系统 Store，且必须同步补齐 `still-wallpaper.sh --restore` 备份恢复 |
| **P2** | 🧪 待测（需应急 U 盘） **8. `GPP8/NVME` 启动盘 ASPM L1.2 两步验证**（§6.2） | `EFI` | 脚本已在副本上演练；备妥应急 U 盘 EFI，`--nvme-step1` → 重启验盘 → `--nvme-step2`；撤回用 `--nvme-rollback` |
| **P2** | 🧪 代码完成、未上机 **9. 外接显示器 HDMI**（§7.1；Type-C DP 未开始） | `nullarc` | 先 `debug.phxfb_ext=1` 只查看，结果末尾为 `ok` 再用 `=2` 点亮；验收：外接屏出彩条，内屏不闪、不花，`=0` 后恢复原样。GOP 的 DMCUB 固件可能不接受命令 |
| **储备** | **10. B-73 GFXOFF 实验矩阵**（§3） | `EFI` (`amd-cpu-pm`) + 实测 | **已搁置**（用户 2026-12-31 决定）：GFXOFF 保持关闭，仅在用户主动重新提出时按 §3 执行 |
| **储备** | **11. VCN 4.0.2 硬件视频编解码**（§7.2） | `nullarc` | 维持暂缓；未来仅在重度剪辑/录屏需求下按 RADV Vulkan Video + `VTDecoderXPCService` 路线评估 |

---

## 9. 上机清单（2027-01-02）

逐轮进行，一轮没问题再做下一轮；每轮只换一样东西。**每轮都要重启才完全生效。** 全程不碰 GFXOFF。

> **开机脚本的重启误判已修复（B-85，✅ 2027-01-02 09:12 上机通过）。** 以前桌面出现后 2 分钟内重启会被当成死机，下次开机就没有显卡驱动（分辨率变成不缩放的 3200×2000）；现在画面正常时可以随时重启。包：`~/Documents/phxboot-restart/boot.sh install|rollback`。
>
> 真死机或长按电源后仍会这样，这是保护。恢复：
> ```bash
> sudo sh -c 'rm -f /Users/Shared/gpu/phxboot-off && nvram phxfb-boot=1 && nvram IONVRAM-FORCESYNCNOW-PROPERTY=phxfb && echo OK'
> ```
> 显示 `OK` 后重启。

### 第 1 轮：Metal 插件（Photo Booth、着色器库内存）
> **✅ 2027-01-02 通过。** 08:19 安装，08:21 重启，用户确认正常；自检：用途判断 `0 wrong`，6 个着色器库 `+0.9 MB`，合成、事件与滚动测试的错帧和混帧均为 0。

```bash
sudo bash ~/Documents/nvmtl-plugin-b82/plugin.sh install
```
1. 不必重启，先打开 Photo Booth：应当有画面，拍照、特效、录像各试一次。
2. 重启，正常使用：滚动 App Store、Safari，看 Dock 与壁纸有无残块。
3. `bash ~/Documents/nvmtl-plugin-b82/plugin.sh check`：第一行应为 `0 wrong`，第二行的 footprint 约 `+1 MB`，其余 `wrong` 与 `mixed` 都为 0。

回滚：`sudo bash ~/Documents/nvmtl-plugin-b82/plugin.sh rollback`，然后重启。

### 第 2 轮：合盖反复唤醒
> **✅ 2027-01-02 08:52 已安装（08:33 首次安装，中间回滚过一次），13:42 通过。** 重启后电池图标与电量正常，`powerd.plist` 开关已写入。10:43 充停后 `FullyCharged = Yes`（电流 0，3850/3850 mAh；EC 这次充到真满并把满容量从 3758 更新为 3850，所以单凭这一点还不能证明是补丁的作用）。合盖 2 小时 53 分，中间 0 次唤醒，两个闹钟都不再登记（详见 §1.1）。装之前的整个 ESP 已备份。

先确认 Windows 的“快速启动”已关闭（要写 ESP）。
```bash
sudo sh Tools/power/sync-esp-s4-alarms.sh --apply
```
1. 重启，接着 AC 充到停充，然后看 `ioreg -rn AppleSmartBattery | grep FullyCharged`：应为 `Yes`。
2. 接 AC 合盖至少 2.5 小时，再看 `pmset -g log | grep -E "Wake Requests|Wake from"`：不应再有 `GaugingMitigationActions` 和 `CSPNEvaluation` 引起的唤醒。

回滚：同一脚本 `--rollback`，然后重启。

### 第 3 轮：显示驱动（FlipTrace、暗屏 Stage 1；外接显示器的代码也在里面）
> **🧪 2027-01-02 09:41 已安装，第 1 步通过。** 09:42 重启后新驱动已加载（UUID 与安装包一致），三项新功能都关着，120 Hz、用户确认显示正常。暗屏待测。
>
> **✅ FlipTrace 09:49 通过。** 滚动 20 秒（AC、120 Hz）：送出 1804 帧，显示 1775，28 帧（1.6%）刚送出就被下一帧替换，上下错位、迟到、显示中被改写均为 0；最后 2.3 秒的帧间隔 p50 8.3 ms、p99 41.7 ms、最大 58.3 ms。120/48 Hz 切换只发生在画面静止超过 120 ms 时。用户感觉正常。原始数据：`~/Documents/phxaccel-trace-dark/flip-trace-0949.txt`。
>
> **⚠️ 暗屏 09:55 第一次：唤醒正常，但功能没起到作用（B-86）。** 熄屏后不到 2 秒就恢复取数：macOS 让屏幕单独熄灭时也会调用驱动的断电接口，驱动误当成整机睡眠。已修正并测试，新包 `~/Documents/phxaccel-dark-fix/`（09:41 那一版之上）。
>
> **✅ 暗屏修正版 10:02 已安装，前 3 次通过。** 分别黑屏 32、130、54 秒，`dark_state` 全程为 1，唤醒 64～75 ms，`lit_timeouts` 0，用户确认画面正常。省了多少电还没测。
>
> **✅ 暗屏门禁 10:30 通过。** 自动 17 次短暗屏加一次 300 秒长暗屏，`dark_state` 全程为 1，唤醒 55～72 ms，`lit_timeouts`、`phx_hang_kills`、零拷贝回退均为 0，IOSurface 数量稳定（112～120）。日志：`~/Documents/phxaccel-dark-fix/darktest.log`。
> **省电量实测（14:10–14:20，电池，4 次熄屏各 130 秒，顺序 暗/普/普/暗）**：封装 4.36 对 4.42 W，省 0.06 W；整机 6.81 对 6.86 W，省 0.05 W。两次相同设置之间的差别就有 0.05 W（封装）与 0.2～0.3 W（整机），所以整机数字落在误差之内，量级与 §5 估算的 0.05～0.1 W 相符。熄屏续航约 9 小时，只多几分钟。**结论：保持默认关闭，不再为它做 S4 测试**；代码保留，可手动开启。脚本与日志：`~/Documents/phxaccel-dark-fix/darkpower.py`、`darkpower.log`。

```bash
sudo bash ~/Documents/phxaccel-trace-dark/accel.sh install
```
1. 重启，先正常用一会儿：三项新功能都默认关闭，表现应与之前一样，仍是 120 Hz。
2. FlipTrace：运行下面这条后立刻去滚动网页，一直滚到命令结束；然后 `sysctl -n debug.phxfb_flip_trace`（不需要 root）读出计数和最后 256 帧。
   ```bash
   sudo sh -c 'sysctl debug.phxfb_flip_trace_on=1; sleep 20; sysctl debug.phxfb_flip_trace_on=0'
   ```
3. 先装修正版（B-86），重启：
   ```bash
   sudo bash ~/Documents/phxaccel-dark-fix/accel.sh install
   ```
   然后测暗屏：接着电源，运行下面这条，屏幕 3 秒后熄灭；等 30 秒再按键唤醒，2 分钟后功能自动关闭，命令结束才做下一次。
   ```bash
   sudo sh -c 'sysctl debug.phxfb_dark_blank=1; sleep 3; pmset displaysleepnow; for i in $(seq 60); do sleep 2; sysctl -n debug.phxfb_dark_state; done | uniq -c; sysctl debug.phxfb_dark_blank=0 debug.phxfb_dark_n debug.phxfb_lit_ms debug.phxfb_lit_timeouts' | tee -a ~/Documents/phxaccel-dark-fix/dark.txt
   ```
   然后看 `sysctl debug.phxfb_dark_state debug.phxfb_dark_n debug.phxfb_lit_ms debug.phxfb_lit_timeouts`：`dark_n` 应为 1，`lit_timeouts` 应为 0；命令会每 2 秒记一次 `dark_state`，黑屏那 30 秒应记到约 15 次 `1`。
4. 前 3 次都正常，再自动做 17 次加一次 5 分钟长暗屏（约 15 分钟，期间别碰键盘和触控板，遇到异常自动停止并关闭功能）：
   ```bash
   sudo bash ~/Documents/phxaccel-dark-fix/darktest.sh
   ```
   有花屏或黑屏就停：合盖再开，或重启，开关会回到 `0`。

回滚：先 `sudo bash ~/Documents/phxaccel-dark-fix/accel.sh rollback`（回到 09:41 的版本），还要更早的再 `sudo bash ~/Documents/phxaccel-trace-dark/accel.sh rollback`，然后重启。

### 第 4 轮：电池态 S4 开不了机
> **⏹ 2027-01-02 结束：** 测试 1 通过，其余由用户决定不做，见 §1.1。

按 §1.1 的区分测试表，从测试 1 开始。第 2 轮已通过，可以做了。

测试 1：保存工作 → 拔掉电源 → 等 30 秒 → 合盖 → 10 分钟后开盖，10 秒内不亮就按一次电源键。仍不亮：等 30 秒再按一次，然后接上电源再按。记下是哪一步才亮的。**✅ 2027-01-02 14:06 通过。**

测试 2：接上电源 → 保存工作 → 运行下面的命令（设一个 7 分钟后的闹钟）→ 马上合盖 → 1 分钟后拔掉电源 → 合盖满 12 分钟后开盖，不亮就按上面的顺序处理。
   ```bash
   sudo bash ~/Documents/s4-battery-test/alarm.sh
   ```

### 第 5 轮：外接显示器（需第 3 轮已装好；HDMI 线和一台支持 1080p60 的显示器）
先保存好手头的工作：点亮这一步从未在真机上跑过，最坏情况要长按电源键。
1. 接上显示器，接着电源，屏幕亮着，只查看：
   ```bash
   sudo sysctl debug.phxfb_ext=1; sysctl -n debug.phxfb_ext_state
   ```
   应看到 `monitor 1`、`EDID 256 bytes (ok)`、`1080p60 1`。保存这一整行，再导出日志：
   ```bash
   sudo dmesg | grep "PhxFB: ext" > ~/Desktop/phxfb-ext.txt
   ```
2. 该行末尾是 `; ok` 才继续。是 `firmware can't switch the PHY` 就到此为止：需要先解决固件。
3. 点亮：
   ```bash
   sudo sysctl debug.phxfb_ext=2; sysctl -n debug.phxfb_ext_state
   ```
   外接屏应出现彩条、灰阶和一圈白边。看内屏有没有闪动或花屏。
4. 关闭：`sudo sysctl debug.phxfb_ext=0`。内屏应完全照旧。

内屏熄灭时外接屏也会关闭，唤醒后要重新执行第 3 步。内屏异常时先执行第 4 步，不行就重启，开关会回到 `0`。这一轮先不要用 `debug.phxfb_hdmi=1`。

### 第 6 轮：NVMe 省电（需应急 U 盘，单独一天做）
先确认 Windows 的“快速启动”已关闭。**一步一次重启，不要连做两步。**
```bash
sudo sh Tools/power/sync-esp-pcie-pm.sh --nvme-step1
```
重启，正常用几小时，做一次休眠唤醒，没问题再执行：
```bash
sudo sh Tools/power/sync-esp-pcie-pm.sh --nvme-step2
```
再重启，重复同样的检查，并比较电池功耗。

回滚：`sudo sh Tools/power/sync-esp-pcie-pm.sh --nvme-rollback`，然后重启（不要用 `--rollback`，它会连 Wi-Fi 的设置一起去掉）。开不了机就用应急 U 盘启动，再执行回滚。

### 可选：`PhxBringup` build 45（B-81，每约 1000 次分配有一次失败）
```bash
sudo bash ~/Documents/phxbringup-b45/esp.sh install
```
它在启动早期加载，请单独一轮，并备好应急 U 盘。回滚：同一脚本 `rollback`。
