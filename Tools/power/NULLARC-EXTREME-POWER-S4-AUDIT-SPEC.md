# `nullarc` 极致功耗压榨与合盖 S4 休眠底层技术方案（v2，已合并审阅意见）

> **文档日期：** 2026-12-31（v2；v1 为同日早间的送审稿）  
> **文档状态：** 已按两轮审阅修订，**尚未落盘任何代码改动**，睡眠与断电路径均未实测  
> **目标平台：** Redmi Book Pro 15 2023（AMD Ryzen 7 7840HS / Phoenix / Radeon 780M `1002:15BF`，512 MiB UMA carve-out，Tianma `TL156MDMP31-0` 3200×2000 120 Hz eDP，16 GB LPDDR5，BIOS `XMCC2209`）  
> **软件基线：** macOS Tahoe 26.7.3（Build `25G342`），OpenCore 1.0.8 `RELEASE`，SMBIOS `MacBookPro16,1`，EFI 仓库分支 `nullarc-native-mode` @ `fbf4b65`  
> **源码基线：** `nullarc` 分支 `redmibook-15bf` @ `c596cbb`（内核侧等于实机 build 41）。下文所有 `文件:行号` 均指该提交  
> **关联文档：** [`EFI-DEVICE-OPTIMIZATION-TODO.md`](../../EFI-DEVICE-OPTIMIZATION-TODO.md)（第 9 项）、[`POWER-OPTIMIZATION-TODO.md`](POWER-OPTIMIZATION-TODO.md)、[`AGENT-FIX-RUNBOOK-R2.md`](AGENT-FIX-RUNBOOK-R2.md)

---

## 0. 证据标签与 v2 修订摘要

### 0.1 证据标签

- **`[实机已验证]`**：取自本机 2026-12-30/31 运行中的二进制、`ioreg` / `sysctl` / `/Users/Shared/gpu/*` 或本仓库 `Tools/power/*`。
- **`[源码已核实]`**：在上述源码基线中逐行读到。
- **`[上游原文]`** / **`[上游摘要]`**：来自 Linux `amdgpu` 上游。前者读到了函数原文，后者只有网页摘要，编码前须再读一次原文。
- **`[上游参考 / 须核实]`**：按上游流程推出的步骤，没有逐条对照原文，也没有在本机验证。
- **`[推断 / 须实测]`**：由前几类证据推出，但没有在本机验证。
- **`[估算]`**：按参数计算，不是测量值。

### 0.2 v1 → v2 主要修订

| 位置 | v1 的说法 | v2 的结论 |
| :--- | :--- | :--- |
| 发现 B | 补 `makeUsable()` 即可修好 B1 | 不够。`PhxBringup` 根本不在电源平面里（新增 **B3**） |
| 发现 D（新增） | — | 实机启动脚本与仓库不一致，74 MiB TMR 修正只在实机上；内核 TMR 上限仍是 64 MiB |
| §2.1 | 控制结构到 `+0x255FFFF` 为止 | 漏了 GFX 队列、CSB 与 GFX fence，实际到 `+0x2580007` |
| §2.3 / §2.4 | Gate 放在 `gpuSubmit()`；直接预写 `fence = gSeq` | Gate 移到 `externalMethod()` 入口；仅在确认排空后复用 `adoptQueue()` |
| §2.6 Blocker 3 | 须为 `_pat_init()` 另补补丁 | 现有补丁已覆盖；但它把 PAT 全设为 WB，验收标准要改 |
| 优化 1 Stage 1 | 断电 DSC0/1，零重训 | 链路带宽不允许。改为保留 ODM、DSC 与链路，只黑屏并停取数 |
| 优化 1 Stage 1 | 暗屏 VBL 停到 0 Hz | 撤回。`b55302b` 正是因此让 WindowServer 死锁 |
| 优化 2 | 单管线可同时降低 `DISPCLK` | 不成立，单管线 60 Hz 与现状所需时钟基本相同；且须先修 DSC0 误断电 |
| 优化 3 | 直接改为常驻 `AllowGfxOff` | 先做低风险的“排空即 Allow”，常驻模型列为后续实验 |
| 优化 4 | 补 6 个 IP | 只剩 NBIO、HDP、ATHUB、IH 四项 |
| 优化 5 | 64 KiB 连续分配 | 降为最低优先级；`doBoCreate()` 注释记录过连续分配的失败 |
| 各处收益 | 暗屏 `-2.5 ~ -4.5 W`、亮屏 `-1.5 ~ -3.0 W` | 缺少依据，全部撤回，改为先测基线再立目标 |

### 0.3 实机二进制与遥测快照

| 组件 | 实机路径 | 大小 / 修改时间 | 关键实测状态 |
| :--- | :--- | :--- | :--- |
| `PhxBringup.kext` | `EFI/OC/Kexts/PhxBringup.kext/Contents/MacOS/PhxBringup` | `120,544 B` / `2026-12-30 18:19` | `phx-build = 41`，含 CGPG + GFXOFF + IH v6.0 MSI + async BO retire + `PTE_FRAG` |
| `PhxAccel.kext` | `/Library/Extensions/PhxAccel.kext/Contents/MacOS/PhxAccel` | `404,128 B` / `2026-12-30 17:10` | 含 `PhxDRR` (48..120 Hz) + DCN PG + Slot-1 2 Hz VBL + Zero-Copy mode 3 |
| `NVMTLDriver.bundle` | `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver` | `1,599,440 B` / `2026-12-30 18:29` | Metal 用户态驱动 |
| 启动脚本 | `/Users/Shared/gpu/{phxboot.sh,full.sh,bringup5.sh}` | — | 开机加载 17 份 FW + MES，并调 `edp-dsc120-test.py --mode odm2 --hz 120`；**与仓库版不同，见发现 D** |
| 亮屏功耗 | `POWER-OPTIMIZATION-TODO.md` | 2026-12-30 21:42 | 拔电 50% 亮度、60 Hz 封顶静置：`-7.61 W` 瞬时 / `-8.07 W` 均值 |
| 暗屏功耗 | `phase0d-baseline-awake-20261231-090438.log`（`t=190..460s`，`displaysleep 3` 自动暗屏段 + `WLAN` L1.2 生效） | 2026-12-31 | **首份有效暗屏电池基线**：整机 **`-8.19 ~ -8.78 W`**（库仑计 `-35 mAh / 230 s ≈ -8.76 W`），SoC **`4.81 ~ 5.07 W`**（`cores=0.11~0.25 W`、`noncore=1.85 W`、`soc=0.91 W`、`sr=0.24 W`、`other=1.68 W`），**片外功耗仍占 `~3.38 W`**（无背光下 eDP TCON/DSC + LPDDR5 + 外设）；同盘亮屏稳态段（`t=50..180s`）SoC **`4.74 W`**、整机 `-13.93 ~ -14.69 W`（偏高亮度）。*（注：还须补 2 轮严格独立 ≥10 min 暗屏/亮屏静置以满足 Phase 0d 三次 <5% 门禁）* |

**实机硬件地址布局（`ioreg -r -c PhxBringup -d 1` `[实机已验证]`）：**
- `phx-fb-mc-base` = `0x80_0000_0000` (`549755813888`)
- `phx-fb-phys` = `0x4_8000_0000` (`19327352832`)
- `phx-fb-size` = `0x2000_0000` (`512 MiB`)
- `phx-fb-aper-phys` = `0x4_D000_0000` (`20669530112`, BAR0 物理地址)
- `phx-fb-aper-len` = `0x1000_0000` (`256 MiB`, BAR0 CPU 可见窗口)
- `phx-bootfb-width × height` = `3200 × 2000`，`phx-bootfb-bytes` = `25,600,000` (`24.41 MiB`)
- `phx-pci-cmd-before` / `after` = `6` (`MemoryEnable | BusMaster`)
- 面板时序：`H_TOTAL = 3360`、`V_TOTAL = 2100`、`120.000 Hz`，即像素时钟 `846.72 MHz`

---

## 1. 关键基线发现

### 发现 A：`[源码已核实]` 用户图形资源与 GPUVM 页表都在系统内存，不在 512 MiB UMA carve-out

1. `doBoCreate()`（`PhxBringup.cpp:2862`）：无论请求 `VRAM` 还是 `GTT` 域，都用 `IOBufferMemoryDescriptor` 在系统内存按页分配；
2. `doBoImportHost()`（`PhxBringup.cpp:3108`）：直接 wire 用户进程页；
3. 96 套 `VmCtx::chunk[]` 四级页表由 `ptTablePhys()`（`PhxBringup.cpp:1473`）在系统内存分配；
4. `PhxAMDFB::poolInit()` / `vramAlloc()`（`phxfb.cpp:275` / `:307`）的“family VRAM”池 `fPool` 同样是系统内存。

**对 S4 的意义：**
- XNU 休眠按原物理页号恢复 wired 页，因此不需要像 `amdgpu`/TTM 那样在挂起前迁出 VRAM BO。
- 断电丢失的只有 carve-out 里的驱动控制结构（§2.1），都可以在内核中重建。
- 最新源码中没有新增放在 carve-out 里的持久用户 BO。Zero-Copy 扫描的也是系统内存页，carve-out 里只有它的页表。

### 发现 B：PM 状态机的 3 个 Bug，必须一起修

**B1 — 漏调 `makeUsable()`。** `[源码已核实]` `[实机已验证]`
- `start()` 只调用 `PMinit()`、`joinPMtree()`、`registerPowerDriver()`（`PhxBringup.cpp:525-531`）。
- 实机 `CurrentPowerState = 0`、`CapabilityFlags = 0`。

**B2 — `setPowerState(1)` 不恢复 fence 中断。** `[源码已核实]`
- `setPowerState(0)`（`PhxBringup.cpp:767`）清掉 `gFenceIrq` 并关闭 IH；`setPowerState(1)` 不再调用 `setFenceIrqEnabled(true)`。
- 后果是一次 `0 → 1` 之后，fence 等待退化为轮询。

**B3（v2 新增，最关键）— `joinPMtree` 方向写反，`PhxBringup` 不在电源平面里。** `[源码已核实]` `[实机已验证]`
- `PhxBringup.cpp:526` 写的是 `this->joinPMtree(provider)`。Kernel 头文件 `IOService.h` 说明，应由驱动对给它供电的 nub 调用，参数传自己，即 `provider->joinPMtree(this)`。
- 实机电源平面：

  ```text
  PhxBringup                inPowerPlane=0，无父节点，无子节点
  VGA@0 的父节点            IOPP 桥，以及 VGA@0 自己
  VGA@0 的子节点            VGA@0 自己，以及 PhxAMDFB
  ```

- 那条自环连接的注册表 ID（`0x1000002c8`）紧跟在 `PhxBringup`（`0x1000002c7`）之后，与这次反向调用吻合。
- **来历：** `4459c40` 最初写法正确，`b55302b` 当作“倒置”改反，对应 nullarc `BUGS.md` 的 B-36。该条没有记录任何故障现象。
- **后果：** 只补 `makeUsable()`，`PhxBringup` 大概率仍收不到系统睡眠的 `setPowerState(0)`。`VGA@0` 的自环是否会卡住睡眠，尚未实测 `[推断 / 须实测]`。

**修法：** `PMinit()` → `provider->joinPMtree(this)` → `registerPowerDriver()` → `makeUsable()`，并让 `setPowerState(1)` 按挂起前的值恢复 fence 中断。B3 修好后，`setPowerState(0)` 才会第一次真正被系统调用，所以三处要在同一个 build 里完成。

> 排查提醒：B3 修好之前，不要在本机运行 `ioreg -p IOPower`。自环会让它几乎无限展开，查询单个节点即可。

### 发现 C：`displayPower(false)` 暗屏仍在全链路运行 `[源码已核实]`

`PhxAMDFB::displayPower(false)`（`phxfb.cpp:1379`）只做 3 件事：
1. `zcReturnHomeLocked(true)`：切回 GOP 帧缓冲，停 Zero-Copy；
2. `backlightWrite(0)`：关背光；
3. `drrApplyTargetLocked()`：把刷新率降到 `gDrrMinHz`（默认 48 Hz）。

因此暗屏时：
- ODM 2:1 双管线、`DSC0/1`、`OPTC0`、`DIG0/DP0`、4-Lane HBR2 与面板 TCON 仍在工作；
- DCN 仍以 `3200 × 2000 × 4 B × 48 = 1.2288 GB/s` 读取内存；
- `battery-saver-agent.sh`（L552–L557）检测到 ODM，只下发 `Z9|Z10`（`0x0600`）；
- `vblFire()` 保留 2 Hz 心跳。这是有意设计，不能去掉（见优化 1）。

### 发现 D（v2 新增）：启动脚本漂移与 TMR 上限 `[实机已验证]` `[源码已核实]`

- 实机 `bringup5.sh` 用 `LOAD_TOC` 返回的大小建立 TMR（`0x4A00000`，74 MiB），并检查 17 份固件是否全部加载成功。
- 仓库 `tools/phxctl/bringup5.sh` 仍写死 `0x4000000`（64 MiB），也没有 17 份固件的检查。`full.sh`、`phxboot.sh` 同样有差异。
- 内核 `PHX_VRAM_TMR_CAP` 也是 64 MiB（`PhxNativeABI.h:118`），`pspCtl(1)`（`PhxBringup.cpp:2348`）会**静默截断**更大的值。
- 实机 `fwaddr.log` 显示，固件最高装到 TMR 内 `70.3 MiB` 处。脚本注释记录，2026-11-20 用 64 MiB 时 PSP 拒载 `IMU_I`（`0xffff000b`），SMU 随后不再响应 `EnableGfxImu`。

**结论：** 修正同步回仓库之前，不要用仓库脚本覆盖实机脚本；在内核中重放固件之前，必须先提高 TMR 上限。

---

## 2. 主线一：合盖 S4 休眠（Hibernation）

> **前置背景（`EFI-DEVICE-OPTIMIZATION-TODO.md` 第 9 项已核实）：** BIOS `XMCC2209` 仅暴露 `S4 S5`，无 `_S3`、无 `\_SB.LPS0`。只有 `hibernatemode 25`（全内存写入 `sleepimage` 后断电）具备硬件可行性。

### 2.1 断电后丢失的 carve-out 区域

依据：实机 `bringup5.sh` / `fwaddr.log`、`tools/phxctl/mesboot.c`（关键偏移已与实机二进制反汇编对上）、`PhxBringup.cpp:88-92`、`phxfb.cpp:224-226`。

| # | VRAM 偏移（相对 `fbMcBase`） | 大小 | 用途 | 冷唤醒重建方式 |
| :-: | :--- | :--- | :--- | :--- |
| 1 | `+0x0000000` | `24.41 MiB` | UEFI GOP 帧缓冲（Zero-Copy 的 HOME） | BIOS 重建，内容由 WindowServer 重绘 |
| 1a | `+0xF9F000` | `4 KiB` | `mesboot.c:94` 的缺页与越界默认页 `SCRATCH` | 重写相关寄存器。**注意：** 3200×2000 下它落在 GOP 帧缓冲内部，GPU 缺页会写花画面，建议顺手移走 |
| 2 | `+0x1A00000` | `36 KiB` | PSP KM Ring + Cmd + Fence | `pspRing(1)` |
| 3a | `+0x2400000` | `256 KiB` | GART 页表（覆盖前 128 MiB） | 按 `gart()` 重填 |
| 3b | `+0x2500000..+0x2503FFF`、`+0x2510000..+0x2513FFF` | 各 `16 KiB` | KIQ、调度队列的 Ring / WB / MQD / EOP | 按 `mesboot` 重建 |
| 3c | `+0x2520000`、`+0x2530000..+0x2533FFF` | — | 测试缓冲与 MEC 测试队列 | 无需保留 |
| 3d | `+0x2540000..+0x2543FFF`、fence `+0x2550000` | `16 KiB` + `8 B` | Compute 队列 | `ADD_QUEUE` 后 `adoptQueue()` |
| 3e | `+0x2570000`（Ring 8 KiB）、`+0x2574000`（WB）、`+0x2575000`（MQD）、`+0x2576000`（CSB）、fence `+0x2580000` | — | **GFX 队列与 clear-state 缓冲（v1 遗漏）** | 写 CSB 与 `RLC_CSIB_ADDR_HI/LO/LENGTH`，在 Ring 开头重放 clear-state 前导包，再 `ADD_QUEUE` 与 `adoptQueue()` |
| 4 | `+0x4000000` | `16 MiB` | PSP 固件 staging（`FWBUF`） | 临时复用，无需保存 |
| 5 | `+0x5000000..+0x5040FFF` | `260 KiB` | Zero-Copy 页表（256 KiB）+ 空白页（4 KiB，`+0x5040000`，v1 误写为页目录） | `zcInitHwLocked()` |
| 6 | `+0x5050000..+0x5060FFF` | `68 KiB` | IH v6.0 Ring（64 KiB）+ WPTR 回写页（4 KiB） | `setFenceIrqEnabled(true)` |
| 7 | `+0x8000000` | `74 MiB`（`0x4A00000`） | PSP TMR | `LOAD_TOC` + `SETUP_TMR` + 17×`LOAD_IP_FW`（**须先提高 TMR 上限，见发现 D**） |

**实机 17 份 FW 加载明细（`/Users/Shared/gpu/fwaddr.log` 精确汇总 `[实机已验证]`）：**
- 17 份微码去 256 B 头部后有效载荷总计 **`1,618,592 B` (`1.544 MiB`)**，加 `psp_13_0_4_toc.bin`（`2,304 B`）合计 **`1,620,896 B` (`1.546 MiB`)**；
- 17 次 `LOAD_IP_FW` 实测总耗时 **`315,000 µs` (`315.0 ms`)**（其中 `pfp/me/mec` 各 ~48 ms，`mes_2/mes1` 合计 ~82 ms，`imu` 30 ms，`rlc` 6 段合计 46 ms，`sdma` 2 段合计 12 ms）。

### 2.2 内核态固件快照（无需把专有固件编入 kext）

S4 唤醒时驱动在内核中恢复，用户态尚未解冻，无法调用 `phxboot.sh`。

- 开机阶段 `bringup5.sh` 推送固件时，`PhxBringup` 在 `fwStage()` 阶段累积一份副本，按顺序记录 `{fwtype, fwbuf_offset, size, bytes[]}`，连同 `toc` 共约 `1.55 MiB`，放在 wired 内存。在写入时累积，可以避免事后经 BAR0 回读。
- 只有 17 份全部返回 `status 0` 且 `EnableGfxImu` 成功后，才把快照标为有效。快照无效时禁止进入 S4 路径。
- `adoptQueue()` 时缓存两条队列的参数。
- 快照随内核内存写入 `sleepimage`，不增加仓库体积，也不涉及固件分发。

### 2.3 Suspend 状态机

**前提：** 发现 B 的三处修复已上线，并用调试入口验证过 `1 → 0 → 1`。

**1. 建立电源顺序。** `[推断 / 须实测]`
- 现在 `PhxAMDFB` 是 `VGA@0` 的电源子节点；B3 修好后 `PhxBringup` 会成为它的同级，同级之间没有顺序保证。
- 建议让 `PhxAMDFB` 成为 `PhxBringup` 的电源子节点：断电时子先父后，上电时父先子后，正好满足“先退 Zero-Copy 再停 GPU，先恢复 GPU 再恢复显示”。
- `makeUsable()` 不能省，否则息屏可能连带把 `PhxBringup` 降到状态 0。

**2. 提前排空。**
- 在 `kIOMessageSystemWillSleep` 阶段先等队列排空。这时 WindowServer 的最后一次 flush 仍能提交，可避免互相等待。
- 排空条件：`gpuRetiredLocked() >= gSeq`，且 `async_pending == 0`。

**3. 关闭 Gate。** 在 `setPowerState(0)` 开始时执行：
- Gate 放在 `externalMethod()`（`PhxBringup.cpp:2728`）入口、`beginAccess()` **之前**。
- 不能放在 `gpuSubmit()` 里：`IOLockSleep(gpuLock)` 只释放 `gpuLock`，线程仍占着 `lifecycleLock` 读锁和客户端 `lock`，同一客户端的 `WAITSEQ` 等调用会一起卡住，`stop()` 也拿不到写锁。
- 等待使用 `THREAD_ABORTSAFE`，让被杀的进程能退出。
- 置位后短暂获取一次 `lifecycleLock` 写锁再释放，确认先前进入的调用都已离开。`WAITSEQ` 单次最长 2 s（`PHXN_WAIT_CAP_NS`）。
- `clientClose()` 与 `reapClients()` 不经过 `externalMethod()`。为此让 `gpuRetiredLocked()` 在睡眠期间返回**挂起前保存的值**，不再读 BAR0；否则断电后读到全 1 会被当成全部完成，提前释放 BO。

**4. 排空失败的处理。** 不能把 fence 直接写成 `gSeq`，那等于谎报完成。
- 顺序为：`killWaves()` → 再等一次 → 仍失败则把相关 context 标记为丢失，唤醒后向客户端返回错误。
- WindowServer 的 fence 等待满 50 s 会判设备丢失（`nvmtl_vk.c`，预算 5 s × 10），它用的 `CLOCK_MONOTONIC_RAW` 会计入睡眠时间。所以带着未完成的 fence 睡眠，醒来基本等于设备丢失。

**5. 清理队列软件状态。**
- 确认排空后，对每条队列置 `head = tail`、`doneEnd = wptr`，保存参数，再置 `ready = false`。
- 原因：`head` 只在 `gpuSubmit()` 里前进（`PhxBringup.cpp:1951`）。不清理的话，断电后 fence 丢失；只要读到的值小于旧序列号（例如 0），`adoptQueue()` 就会认为仍有未完成任务并返回 `kIOReturnBusy`。
- 同时修掉 `doSubmit()` 的旧路径：`gpuReady()` 为假时它会**立即报告完成**（`PhxBringup.cpp:3415`）。GPU 曾经就绪过之后，这里应返回 `kIOReturnNotReady`。

**6. 硬件下电。** `[上游参考 / 须核实]`
- 先 `gfxOffDisallow()`，确认 GC 唤醒，再碰任何 GC 寄存器。
- 保存 `gFenceIrq`、CGPG、GFXOFF 状态，然后 `ihDisableLocked()`。注意该函数在 `isSleeping` 为真时会跳过 GC 侧的中断关闭（`PhxBringup.cpp:1100`），顺序要相应调整。
- 取消 `hangCall` 与 `gfxOffCall`。等待它们结束时不能持有 `gpuLock` 或 `gfxOffLock`，因为这两个回调都会取锁。
- MES `REMOVE_QUEUE` → 停 CP / MES → `PSP_CMD_DESTROY_RINGS`。
- **默认不发** `PrepareMp1ForUnload`（opcode `0x0C`，`[上游原文]`）。S4 会完全断电，没有证据表明需要它；且 `smu_v13_0_4_ppt.c:233-244` `[上游原文]` 明确注明 S4 下直接发 `PrepareMp1ForUnload` 前须先发 `GfxDeviceDriverReset(MODE_2)` 防止 GC/RLC/PMFW 进入非法状态。

**7. 清绑定，留真值。**
- 清空 `hwv[]`，把所有 `vm[c].hw` 置 0。
- 保留 96 套页表与 `gSeq`，不归零。

### 2.4 Resume 状态机

**1. 预检，不一致就拒绝恢复。**
- 恢复并核对 PCI `MemoryEnable` / `BusMaster`。
- 重新读取 `fbPhys`、`fbMcBase`、`fbSize`、BAR0 物理地址，与挂起前逐一比较。任何一项变化都停止重放，防止 GPU 写错物理内存。

**2. 复位一次性软件状态。** 以下标志在 S4 之后都会与硬件不符：`[源码已核实]`

| 状态 | 位置 | 不复位的后果 |
| :--- | :--- | :--- |
| `ringMc` | `pspRing(1)` | 非零时返回 `kIOReturnExclusiveAccess`，须先 `clearRing()` |
| `gCgPgState` | `setGfxOffEnabled()` | 非零时跳过 CGPG 重配，时钟门控实际没恢复 |
| `gDrrDcnPg` | `phxfb_dcn_pg` | 仍显示 1，`battery-saver-agent.sh` 不会重新下发 |
| `fMsaIgnoreSet` | `setDrrEnabled()`（`phxfb.cpp:670`） | 仍为真时不再写 `DPCD 0x107`，面板可能不接受变 V_TOTAL |
| `fZcSavedOrig` | `zcInitHwLocked()`（`phxfb.cpp:922`） | 沿用旧的 HUBP/DPP 原始配置 |
| `fZcFbPhys` 等 5 项 | `zcReadBringupLayoutLocked()`（`phxfb.cpp:810`） | 只读取一次，不会发现地址变化 |

**3. 重放 bring-up。**
- PSP Ring → `LOAD_TOC` → 取返回的 TMR 大小 → `SETUP_TMR` → 17×`LOAD_IP_FW`（实测合计 `315 ms`），逐份检查 `status` → `AUTOLOAD_RLC`。
- SMU `0x03`、`0x02`、`0x16 (EnableGfxImu, 1)`。
- 实机脚本在这里固定 `sleep 2`。内核中应改为带超时地轮询 **`0xEE7E`**（`RLC_RLCS_BOOTLOAD_STATUS`，2026-12-31 实机已核实 `0xEE7E = 0xC000001F` 而 `0xEE82 = 0x00000000`，见 §7 第 5 条） `[实机已验证]`。
- 开门铃（`0xDE0 = 1`）、释放 CP（`0xA802 = 0`、`0xA803 = 0x01000000`）。
- GART、L2、失效引擎、`SH_MEM_BASES` → MES Pipe0/1 → KIQ 与调度队列。
- 写 CSB 与 `RLC_CSIB_*` → `ADD_QUEUE(compute)`、`ADD_QUEUE(gfx)`（含 clear-state 前导包）。
- 对两条队列调用现有的 `adoptQueue()`（`PhxBringup.cpp:1666`）。它本身就会把 fence 写成当前 `gSeq`，不必另写一份。

**4. 恢复电源特性。**
- CGPG → SMU `0x30`（`IspStutterOff_MmhubPgEn`）/ `0x25`（`AllowZstates`）`[上游原文]` → fence 中断 → GFXOFF。

**5. 打开 Gate。**
- 清 `isSleeping`，唤醒等待者。
- `vm[c].hw` 已清零，各客户端首次提交时由 `vmBind()` 自动重建绑定。

**时间目标：** v1 的 `360–500 ms` 没有计入 `EnableGfxImu` 之后的等待。固件重放约 `315 ms` 是已知项，其余要在 Phase B 中实测后再定目标。

### 2.5 `PhxAMDFB` 内核化 DSC 1.1 + ODM 2:1 重建

- **问题：** 120 Hz 模式由用户态 `edp-dsc120-test.py` 建立。S4 之后硬件回到 BIOS 的 GOP 模式，用户态补跑会有竞态。
- **基础：** `auxXfer()`（`phxfb.cpp:533`）已提供内核态 DP AUX。
- **设计：** 把脚本中已验证的 `odm2` 路径下沉为 `reprogramEdpModeLocked(ModeProfile)`。`single` / `uncompressed` 档位要等优化 2 的 A/B 通过后再加入。
- **唤醒顺序：** 等 `PhxBringup` 就绪 → 重建模式 → `recalibrateBase()` → 恢复 `dcn_pg` 与 `VBIOSSMC` → DRR → Zero-Copy → `familyDidWake()`。
- `displayPower(false/true)` 已经负责退出并续接 Zero-Copy（`fZcResumeOnWake`），模式重建必须在它续接之前完成。

### 2.6 EFI / XNU 前置依赖（Phase 3A & Phase 3B 实机通过并转正进默认 `EFI/OC/`，2026-12-31）

建议先在 `-phxbringupoff -phxacceloff` + `/Users/Shared/gpu/phxboot-off`（由 `PhxAMDFB` 接管纯 UEFI GOP 48 Hz，**不加 `-phxfboff`**，原因见第 5 项实机发现）下跑通系统层 S4，再与 `nullarc` 联调。Phase 3A 不依赖 780M 渲染/固件带起，已于 **2026-12-31 完成实机首轮真硬件 ACPI S4 断电唤醒验证**。以下 6 项结论均已对本机 Tahoe 26.7.3（`25G342`）`BootKernelExtensions.kc`、`SystemKernelExtensions.kc`、实时 `ioreg`、OpenCore `AppleHibernate.c`/`KernelSupport.c`、Lilu `kern_rtc.cpp`/`kern_nvram.cpp`、`HibernationFixup 1.5.4` 源码及实机 S4 运行日志完成核实：

1. **Blocker 2a — `AppleACPIPlatform` 无 `_S3` 门控（须 1 字节内核补丁，绝不伪造 `_S3`）：** `[实机已验证]`
   - 反汇编 `RootDomainUserClient::secureSleepSystem` → `sleepSystemOptions` → `privateSleepSystem` → `dispatchPowerEvent(8)`（`0xffffff8000b4f4e6`）→ `evaluatePolicy` → `checkSystemSleepAllowed()`（`0xffffff8000b4b588..0xb4b644`）：普通 `hibernatemode 25` **不置位** `mustHibernate()`（`0x1ef & 0x04` / `0x1f0 & 0x08` 仅限紧急低电/过热），因此所有常规睡眠/合盖都会在调用睡眠策略之前先查 `AppleACPIPlatformExpert::queryPlatformCanSleep()`（`0xffffff800147d90a`）。
   - `resolveSystemStateSupport()`（`0xffffff800147eb89`）仅以 `shrb $0x3, %cl` 检查 `_S3`（bit 3）和 `\_SB.LPS0`（bit 0），导致 `fCanSleep (0x16c) = 0` 并直接返回 `0xe00002e2`。
   - **最小修法**：对 `com.apple.driver.AppleACPIPlatform` 施加 1 字节 OpenCore `Kernel → Patch`（`Count = 1`，`MinKernel = 25.0.0`，该 20 B 序列在 67 MB `BootKernelExtensions.kc` 中唯一命中 1 次）：`89c1c0e90380e101a8010fb6c9ba010000000f44d1` → `89c1c0e90480e101a8010fb6c9ba010000000f44d1`（`shrb $0x3 → $0x4`，允许真 `_S4` 置位 `fCanSleep = 1`，不在 ACPI 中注入假 `_S3`）。
2. **Blocker 2b — `X86PlatformPlugin` 已占槽 + `MacBookPro16,1` `SLPT` 陷阱（必须设 `standby 1`！）：** `[实机已验证]`
   - `kmutil showloaded` 确认 **`X86PlatformPlugin`（id 145）与 `X86PlatformShim`（id 187）已加载**，且已占据 `IOPMrootDomain` 全局唯一的 `IOPMSystemSleepPolicyHandler` 槽位（`callPlatformFunction @ 0xffffff8000b46515` 重复注册直接返回 `0xe00002c5 kIOReturnExclusiveAccess`）。因此 `nullarc` `KNOWN_ISSUES.md` §4 的独立注册方案**无法生效**；要么直接走 `MacBookPro16,1` 原生 `SLPT` 表，要么像 `HibernationFixup` 一样经 Lilu hook `X86PlatformPlugin::sleepPolicyHandler`。
   - 解码本机实时 `IOPlatformSystemSleepPolicy`（`SLPT` 328 B，10 条规则）并反汇编 `evaluateSystemSleepPolicy`（`0xffffff8000b4c326..0xb4c34b`）：
     - **`hibernatemode 25` + `standby 0`（致命暗坑）**：XNU 置位 `kIOPMSleepFactorHibernateForced (0x10000)`，但 `MacBookPro16,1` 的 10 条 `SLPT` 规则**均不匹配 `0x10000`** → 落入兜底项 `[9]` 返回 `DeepIdle (7)` → 降级为 `NormalSleep (2)` → `evaluateSystemSleepPolicyEarly()`（`0xffffff8000b50637..0xb50658`）置位 `fSkipHibernate` → `getHibernateSettings()`（`0xffffff8000b5e752`）**将 `hibernatemode` 清零** → 不写 `sleepimage` 并直接撞不存在的 `_S3`！
     - **`hibernatemode 25` + `standby 1` + `autopoweroff 0`（正确路径）**：XNU 置位 `kIOPMSleepFactorStandbyForced (0x20)` → **无条件命中 `SLPT` Entry `[2]`**（`pmMask=0x20, ppMask=0`，不看 AC/电池/USB/WOMP）→ 返回 `kIOPMSleepTypeStandby (5)` → `getSystemStateForSleepType(5)`（`0xffffff8001480102`）映射为 **真 ACPI S4 (`4`)** → `sleepPlatform()` 调 `_AcpiEnterSleepStatePrep(4)` → `_hibernate_write_image()` 写盘返回 `2`（`kIOHibernatePostWriteHalt`）→ `_PE_halt_restart(0)` → `platformHaltRestart(0)`（`0xffffff8001480d3d..0xd48`：`cmpl $4, 0x10c; sete; xorl $5` → `4`）调 **`_AcpiEnterSleepState(4)` 真 S4 断电，全程零触碰 `_S3`**。
3. **Blocker 2c — 本机 128 B 单 Bank RTC 与 `HibernationFixup 1.5.4` 的 `hbfx-ahbm=65` 必需参数：** `[实机已验证]` `[上游原文]`
   - 本机 `RTC`（`PNP0B00`）实时 `ioreg` 仅暴露 `IODeviceMemory = ({"address"=112,"length"=2})`（`0x70..0x71`，长度 2 < 4）。`AppleRTC::start()`（`0xffffff8001c266b6..0x1c266cf`）据此置 `fRtcMemorySize = 128`，故 `AppleRTC::setHibernateState()`（`0xffffff8001c281d8`）直接返回 `0xe00002db`：**既不写 CMOS Bank 2（零 CMOS 破坏风险），也不写 `/options` NVRAM**。
   - `Lilu` `RTCStorage::checkExtendedMemory()`（`kern_rtc.cpp:41-46`）经 `AppleRTCUserClient` 读偏移 `0xB4`，在 128 B RTC 下必返回 `false`，可触发 `HibernationFixup` 通过 `IODTNVRAM::setProperty` + `IODTNVRAM::sync()` 将 `IOHibernateRTCVariables` 刷入原生 SPI Flash NVRAM。
   - **源码暗坑（`HibernationFixup` `kern_hbfx.cpp:668-674`）**：`HBFX::IOHibernateSystemSleep` 钩子位于 `if (autoHibernateModeEnabled || ...)` 内，**默认 `hbfx-ahbm=0` 时根本不挂钩**，会导致 128 B RTC 机器 100% 变冷启动！必须传 **`hbfx-ahbm=65`**（`EnableAutoHibernation (1) | DoNotOverrideWakeUpTime (64)`）：激活 NVRAM 写入与默认 `IOPCIBridge::restoreMachineState` PCIe `MemorySpace` 补丁、跳过 RTC 闹钟改写，且因 `isStandbyEnabled()`（`kern_hbfx.cpp:1210`）要求 `latestHibernateMode == 3`，在 `hibernatemode 25` 下不会干扰 `SLPT[2]`。
   - `HibernationFixup 1.5.4`（2025-07-07，支持 `KernelVersion::Tahoe`）全部 **11/11** 目标符号已核实存在于本机 Tahoe `25G342` `BootKC`/`SysKC`。
4. **Blocker 3 — XNU S4 唤醒 CPU / MSR / PAT / TSC 路径：全部核实干净。** `[实机已验证]`
   - 反汇编 `_hibernate_machine_entrypoint`（`0xffffff80001000f0`）→ `_acpi_sleep_kernel` 恢复路径（`0xffffff80004e3d55..0x4e3fed`）及 AP 唤醒 `_i386_init_slave`（`0xffffff80004c79c0`）：
     - **`_pat_init` (`0x4e5830`)**：已被实时 ESP 启用的 `Shaneee / Zormeister Fix PAT 15.0+`（`Count = 0`，`phase0d-probe.sh` 已核实 ESP == 仓库）同时命中 `_mtrr_update_all_cpus+0x27c` 与 `_pat_init+0x6a`，冷唤醒后会将 `IA32_PAT (0x277)` 恢复为开机一致的 `0x06060606_06060606`（全 WB，验收改为**唤醒前后 `0x277` 与 MTRR 一致**）。
     - **`_mtrr_update_cpu` (`0x4e52c0`)**、**`_mca_cpu_init` (`0x4ce450`)**：仅访问标准 x86 MTRR/MCA MSR，与开机路径一致。
     - **`_ucode_update_wake_and_apply_cpu_was` (`0x4e78e0`)**：`_global_update == NULL` 跳过 `wrmsr(0x79)`，尾调 `_cpuid_do_was` 受 CPUID 特性位门控；**`_xcpm_init` (`0x4f3b60`)** 首指令判 `_xcpm_mode == 0` 直接返回；**`_rtc_nanotime_init` (`0x4d3b20`)** 用 `lfence; rdtsc` 重建 TSC 基准并更新 `commpage`，消除 S4 断电 TSC 归零。
5. **OpenCore、`IONDRVFramebuffer` `.Display_boot` 阻塞发现与纯 GOP 隔离配置：** `[实机已验证]` `[上游原文]`
   - OpenCore：`Misc → Boot → HibernateMode = NVRAM`、`HibernateSkipsPicker = True`；`Kernel → Quirks → DisableRtcChecksum = True`（预防性保护）；`NVRAM → WriteFlash = True` 与 16 MB SPI Flash `MmioWhitelist` 已就绪且不清除 `boot-image`/`IOHibernateRTCVariables`；OpenCore `AppleHibernate.c:171-206` 读取 `IOHibernateRTCVariables` 后立即从非易失 NVRAM 删除并写入仅本次有效的易失性 `boot-image-key`/`boot-signature`，具备单次自愈防死循环保护。
   - **`DiscardHibernateMap` 实测确认**：依 OpenCore `KernelSupport.c:456-505` 与 `Configuration.tex`，实机 **`DiscardHibernateMap = False`（Route 2）首测即稳定通过**，无需退回 `True`。
   - **实机新发现 — 裸 `.Display_boot`（`-phxfboff`）硬编码阻塞系统睡眠**：首次加 `-phxfboff` 退回 Apple `IONDRVFramebuffer`（`.Display_boot`）后，`pmset sleepnow` 在 `darkwakelinger` 结束时停在 DarkWake 拒绝进 S4；`pmset -g assertions` 抓出唯一阻塞 `System sleep preventers: .Display_boot`。反汇编 `SystemKernelExtensions.kc` 中 `IONDRVFramebuffer::initForPM()`（`0x14d3ebe0`）证实：只要 `OSDynamicCast(IOBootNDRV, fNDRV) != nullptr`，Apple **无条件向所有电源态硬编码 `kIOPMPreventSystemSleep`（`CapabilityFlags = 0x8010`）**。
   - **零 hack 隔离方案**：去掉 `-phxfboff`，以 **`hbfx-ahbm=65 -hbfxdbg -phxbringupoff -phxacceloff`** + `/Users/Shared/gpu/phxboot-off` 启动（脚本 `Tools/power/sync-esp-phase3a-s4.sh` + 暂存官方 `HibernationFixup 1.5.4` RELEASE `Tools/power/phase3a/HibernationFixup.kext`）。`PhxBringup`/`NMXAccel`/PSP/RLC/SMU/SDMA/DSC120 全关，仅 `PhxAMDFB` 在纯 UEFI GOP 48 Hz 软件模式接管显示（`CapabilityFlags = 0x8000` 无 `kIOPMPreventSystemSleep`，自带 `setPowerState()` + `familyDidWakeGated()`）；系统侧设 `sudo pmset -a hibernatemode 25 standby 1 powernap 0 proximitywake 0 tcpkeepalive 0 womp 0`（实机 `pmset -g cap` 不支持 `autopoweroff` 可省略）。*注：因 `phxboot-off` 早于 AuxKC 加载 `PhxAMDFB` 退出，纯 GOP 测试冷启动会触发 `PhxAMDFB` 120 s 安全持有（`busy 120031 ms`），不影响 S4 唤醒；回滚至 780M M2 时需补 `nvram phxfb-boot=1` 并 force-sync。*
6. **Phase 3A 实机首轮 S4 实测结果（2026-12-31 `15:21:56 → 15:23:39`）：** `[实机已验证]`
   - **真 S4 断电与恢复**：`kern.hibernatecount: 0 → 1`，`IOHibernateState = <02000000>`，写入 `/var/vm/sleepimage`（`1.54 GB`），真硬件 ACPI S4 完全断电 `103 s`，按电源键后 OpenCore 自动跳过 picker 交接 `boot.efi`（`Wake from Standby [CDNVA]`，`hibmode=25`，`rd=122 ms`，**`WakeTime: 2.453 sec`**），唤醒后 `boot-image` 与 `IOHibernateRTCVariables` 均已自动清空，`HBFX` 零报错。
   - **非 GPU 外设唤醒全在线**：`en0` Intel AX210（`status: active`、IP 正常、`GPP6/WLAN` ASPM L1.2 属性完整）、Intel BT（`State: On`、`v12490 c12490`、`BluetoothTransportConnected=Yes`）、`SimpleHDA`（`AppleHDACodecGeneric`/`AppleHDADriver` 及内建输出/麦克风/线路输入在线）、`VoodooGPIOAMD` + `VoodooI2CHIDDevice` 触控板、`ApplePS2Controller` 键盘、`XHC0/1/3`、`NVMe`、`SMCBatteryManager`（`CycleCount=73`）、`AMDRyzenCPUPowerManagement`（`cc6_on=1`、`cppc_active=1`）、`PhxAMDFB` 画面完整恢复。
   - **回滚核验**：执行 `sync-esp-phase3a-s4.sh --rollback` + 删除 `phxboot-off` + 重置 `phxfb-boot=1` 与 `pmset` 后，780M 120 Hz M2（`agdc=1`、`zerocopy=3`、`drr_cur_hz=120`、`phx_pm_state=1`）干净复原。
   - **Phase 3B 满血 780M 120 Hz 电池态实机 S4 实测结果（2026-12-31 `17:57:35`）与转正落地：** `[实机已验证]`
     - 同步 `PhxBringup` b44（UUID `FAB60E62…`，`nullarc@5f72796`/`431038d`）+ `PhxAccel` 面板冷恢复（`nullarc@f167b89`/`809e8ee`）+ `battery-saver-agent.sh` `resync_after_hibernate()`，在满血 780M 120 Hz M2 拔电电池态下一次通过真断电 ACPI S4：`kern.hibernatecount: 0 → 1`，`Wake from Standby [CDNVA] (BATT 100%)`，`hibmode=25`，`rd=114 ms`，**`WakeTime: 2.368 sec`**；`debug.phx_gpu_rebuilds=1`（17 步 **`703 ms`**，`phx_irq_count 17683 → 25884`，`phx_hang_kills=0`，PM Table 实时 `age_ms=868`、`socket=6.79 W`、`34.5°C`、`gfx=800 MHz/0.700 V`、`fclk/uclk/mclk=400 MHz`、`dcf=200/131 MHz`、`vdd=0.731 V`）；`debug.phxfb_panel_restores=1`（`step=0`，**`93 ms`**，`dsc120=1`、`drr=48..60 Hz`、`zerocopy=3`、`zc_flips 3096 → 4324`）；`AMDRyzenCPUPowerManagement` 重同步至 `cc6_on=1`/`cppc_active=1`/`epp=240`/`cppc_lim=16..75`；Wi-Fi（含 L1.2）、BT（`v12490`）、`SimpleHDA`/`AppleHDADriver`、`VoodooGPIO`（`10440/10440`）全部在线。
     - **转正入库**：已将 `HibernationFixup 1.5.4` 移入 `EFI/OC/Kexts/HibernationFixup.kext`，将 1 B `AppleACPIPlatform` `_S4` 补丁 + `DisableRtcChecksum=True` + `HibernateMode=NVRAM` + `HibernateSkipsPicker=True` + `hbfx-ahbm=65`（去掉 `-hbfxdbg`）写入默认 `EFI/OC/config.plist`，`Tools/power/tune-macos-power.sh` 电池 `pmset` 对齐 `hibernatemode 25` + `standby 1`，`Tools/power/sync-esp-phase3a-s4.sh` 增补 `--promote` / `--apply-phase3b`。*（合盖触发与醒后扬声器播放由日常使用顺手复验。）*

---

## 3. 主线二：不依赖 S3 的暗屏与亮屏优化

> **先测基线，再谈收益。** v1 各项瓦数没有实测支撑，已全部撤回。下文只保留能算出来的部分，并标为 `[估算]`。

### 优化 1：暗屏分阶段断电

**v1 的 Stage 1 为什么不可行：**
- 它要断电 `DSC0/1` 又保持链路不变。当前模式不压缩需要 `846.72 MHz × 24 bpp = 20.32 Gbps`，而 HBR2×4 的净带宽只有 `17.28 Gbps`。关 DSC 就必须同时降像素时钟并改 `DPCD 0x160`，不再是“零重训”。
- 引用的 `phx_dcn314_blank.h` 在注释中写明，只适用于单管线 HDMI/DVI，且没有 ODM。

**v1 的 0 Hz VBL 为什么撤回：** `phxfb.cpp:488-490` 记录，CoreDisplay 的断电 flush 最晚会在 `displayPower(false)` 之后约 15 s 到达。VBL 回调停掉会让 WindowServer 永久死锁（`b55302b` 回归）。暗屏保留 2 Hz 心跳，它本身的功耗可以忽略。

| 阶段 | 操作 | 代价与风险 | 状态 |
| :--- | :--- | :--- | :--- |
| **Stage 1**（链路不动） | 1. 持 `OTG_MASTER_UPDATE_LOCK`（`0x504A`），两个 OPP 都切到 DPG 纯黑；<br>2. 等 VBLANK 锁存后，停 `HUBP0/1` 取数；<br>3. **保留** ODM、`DSC0/1`、OTG、链路与 2 Hz VBL；<br>4. 稳定后再单独试 `Z8`（`0x0700`）与更低的 `DCFCLK`。 | 低。DPG 写序列要按 ODM 双段（宽度与偏移）重写。省下 `1.23 GB/s` 读取，仅 DRAM 部分约 `0.05–0.1 W` `[估算]`，主要看能否进入更深的 Z-state | 待实现 |
| **Stage 2**（面板休眠） | `dp_blank()` 后写 `DPCD 0x0600 = 0x02`（Sink D3），关面板 TCON 与 DSC 解码。先只读查询 `DPCD 0x0003` bit 6。 | 中。唤醒后可能要重写 `DPCD 0x107`、`0x160` 并重训链路，注意 `fMsaIgnoreSet` | 待 Stage 1 通过 |
| **Stage 3**（全 DCN 断电） | 加载 `dcn_3_1_4_dmcub.bin`，停 OTG0、关 UNIPHY、断面板 VCC、PGFSM 关断全部 DCN 域。 | 高。eDP 面板断电后通常要等约 500 ms 才能重新上电（凭规范记忆，须核实），v1 的 200–400 ms 偏乐观；DMCUB 归属冲突见 §6 第 10 问 | 待 §2.5 完成 |

### 优化 2：电池 60 Hz 与 Z-state

**先修 DSC0 误断电。** `[源码已核实]`
- `setDcnUnusedPg()`（`phxfb.cpp:777`）只判断 ODM。非 ODM 时它会关掉 `0x3549`，而这正是 `DSC0`（`edp-dsc120-test.py:61`）。
- 因此 `--mode single`（单管线 + DSC0）下只要写入 `phxfb_dcn_pg=1`，屏幕就会断流。会这样写的有两处：`battery-saver-agent.sh`（L571–L576）和脚本自身的 `--persist --recalibrate`（L902）。
- 修法：断电前判断每个 DSC 是否在用，只关未使用的。

**三个候选方案：**

| 方案 | 链路需求 | 每帧消隐 | 说明 |
| :--- | :--- | :--- | :--- |
| **A. 保留 ODM，仅开 Z8** | 不变 | `8.73 ms`（60 Hz） | 改动最小，**先试这个**。禁用 Z8 的理由是 120 Hz 下 `268 µs` 退出延迟会 underflow；电池已封顶 60 Hz，这个理由可能不再成立 `[推断 / 须实测]`。**注意（2026-12-31 实机新发现）**：接电下 `SMU 0x12 (GetEnabledSmuFeatures)` 返回 `0xF3FBFFFD`，其中 **`bit 27 (FEATURE_ZSTATES_BIT) = 0`**；测试方案 A 前务必先在**拔电态**复查 `SMU 0x12` bit 27 是否置 1，确认 BIOS `XMCC2209` 是否允许 Z-states |
| **B. 单管线不压缩** | `10.16 Gbps` | `0.79 ms` | 链路够用，且不涉及 DSC0 误断电。可关 `HUBP1/DPP1` 与全部 DSC |
| **C. 单管线 + DSC0** | 更低 | `0.79 ms` | 须先修 `setDcnUnusedPg()`，收益预计不如 B |

- **单管线不会降低 `DISPCLK`。** 60 Hz 单管线的像素时钟是 `423.36 MHz`，与现在 120 Hz ODM 下每条管线相同。按脚本规则需 `≥ 463 MHz`，现状是 `480 MHz`。
- 单管线把消隐从 `8.73 ms` 缩到 `0.79 ms`，可能抵消少一条管线省下的功耗，所以 A 与 B 必须实测对比。
- v1 称单管线“已在本机验证通过”，依据只是脚本的命令行参数定义，仓库里没有测试记录。现改为**待验证**。
- 运行期切换管线的步骤：`zcReturnHomeLocked(true)` → 切模式 → 清 `fZcSavedOrig` → `recalibrateBase()` → 恢复 DRR 上限 → 重新启用 Zero-Copy。
- `phxfb_boost_hz` 会直接改像素时钟，但不检查 ODM（`phxfb.cpp:693`）。ODM 模式下不要使用。

**下探 DRR 下限：**
- 内核下限是 30 Hz，但以 120 Hz 为基准时，`V_TOTAL` 上限 `8192` 会把 30 Hz 截成约 `30.8 Hz`（`2100 × 4 = 8400`）。
- 按 40 → 36 → 30 Hz 逐级试，每级看闪烁、亮度漂移与 underflow。

**PSR：**
- `amdgpu.dcdebugmask=0x410` 会同时禁用 PSR1、PSR-SU 与 Panel Replay，所以社区的这个用法**不能证明 PSR1 安全**。
- 本方案不启用任何 PSR。

### 优化 3：更快进入 GFXOFF

**问题属实。** `[实机已验证]` 接电使用中连续 6 分多钟，`gfxoff_entries` 停在 6653 没有变化。当前延时 80 ms，30–60 Hz 的持续更新会让 GPU 一直进不了 GFXOFF。

**步骤一（推荐先做）：排空即 Allow。**
- 保留 `gpuSubmit()` 的 Disallow。fence 中断确认两条队列都排空后，经 `2–5 ms` 防抖立即 Allow，不再固定等 80 ms。
- 每次进出都有 SMU 邮箱往返，要同时记录提交延迟与 `entries` 增速，防止来回抖动。

**步骤二（实验项）：常驻 Allow，由门铃唤醒。**
- Linux 提交时不发 Disallow，`amdgpu_gfx_off_ctrl()` 服务于直接访问寄存器的路径，且自带 100 ms 延迟。方向合理，但本驱动要先补三个条件：
  1. **中断使能：** `gfxOffDisallow()`（`PhxBringup.cpp:847`）退出 GFXOFF 后会检查 EOP 中断使能位，缺失才补写。目前没有计数，不能断定是否真的会丢。先加计数器，确认为 0 再走这一步。
  2. **`vmBind()`：** 它的 GC 写入目前靠 `gpuSubmit()` 的 Disallow 保护，移除后要自行包裹。
  3. **未保护的路径：** `stop()` → `ihDisableLocked()` 会写 GC 寄存器；`PhxAccel` 会直接写 MMHUB（`0x1A7xx` / `0x1A8xx`，`phxfb.cpp:862`、`:897`），而且不处理刷新超时。
- 完整的 GC / MMHUB 访问清单见 §6 第 7 问。

### 优化 4：补齐时钟门控

**A. b41 已覆盖的寄存器** `[源码已核实]`

| dword 偏移 | 名称 | 写入 |
| :--- | :--- | :--- |
| `0xec48` | `RLC_CGTT_MGCG_OVERRIDE` | 清 `0x7BE` |
| `0xec49` / `0xecc5` | `RLC_CGCG_CGLS_CTRL` / `_3D` | CGCG + CGLS |
| `0xec43` / `0xec78` | `RLC_PG_CNTL` / `RLC_PG_DELAY_3` | CGPG 使能 / `0x1388` |
| `0x21c2` | `CP_RB_WPTR_POLL_CNTL` | `0x00900100` |
| `0x3049` / `0x306a` | `CP_INT_CNTL` / `CP_INT_CNTL_RING0` | 置 `0x3C0000` |
| `0x304b` | `CP_DEVICE_ID` | `1` |
| `0x305c` / `0x305d` | `CP_MEC_DOORBELL_RANGE_LOWER` / `UPPER` | `0` / `0x450` |
| `0x12bc` | `SDMA0_RLC_CGCG_CTRL` | 置 `0x2` |
| `0x1a6cd` | `MM_ATC_L2_MISC_CG` | 置 `0xC0000` |

**B. 真正剩下的 4 项**

| 顺序 | IP | 上游函数与寄存器 | 风险 |
| :-: | :--- | :--- | :--- |
| 1 | **ATHUB 3.0.1** | `athub_v3_0_*`：`ATHUB_MISC_CNTL_V3_0_1` 的 `CG_ENABLE`（`0x40`）与 `CG_MEM_LS_ENABLE`（`0x80`）`[上游原文]` | 低 |
| 2 | **HDP 5.2.1** | `hdp_v5_2_update_clock_gating()`：`HDP_CLK_CNTL` 清 6 个 `SOFT_OVERRIDE`；`HDP_MEM_POWER_CTRL` 的 LS / DS / SD `[上游原文]` | 中。BAR0 写入依赖 HDP flush，先只开 MGCG |
| 3 | **NBIO 7.7** | `nbio_v7_7_*`：`BIF0_CPM_CONTROL` 动态门控与 Light Sleep `[上游原文]`。文件中**没有** LCLK Deep Sleep | 中。关注 MSI 延迟 |
| 4 | **IH 6.0.1** | `ih_v6_0_update_clockgating_state()`：`IH_CLK_CTRL` 清 5 个 `SOFT_OVERRIDE` `[上游原文]` | 中。直接影响 fence 中断，放最后，盯 `phx_irq_polls` |

**从 v1 清单中删除：**
- **MMHUB `DAGB0_CNTL_MISC2`：** `mmhub_v3_0_1.c` 中没有这个寄存器。MGCG 与 Light Sleep 都只写 `MM_ATC_L2_MISC_CG`（`ENABLE_MASK` / `MEM_LS_ENABLE_MASK`），b41 已写 `[上游原文]`。
- **SDMA：** 上游没有 `sdma_v6_0_update_medium_grain_clock_gating()`，`sdma_v6_0_set_clockgating_state()` 直接 `return 0;` `[上游原文]`。
- **跳过 SDMA 固件：** 是否被 RLC autoload 依赖未知，收益也不明，不做。
- **读取 SMU HardMin：** `SetHardMin*`（`0x1C` / `0x23` / `0x13`）是写命令，不能用来“只读核查”。只保留 `GetEnabledSmuFeatures`（`0x12`）的读取。

### 优化 5：可观测性优先，`vmMap()` 靠后

1. **SMU PM Table（提前到 Phase 0）：** 读取 `SmuMetrics_t`，得到 CPU / GFX / SOC / FCLK 分域功耗与 GFXOFF 驻留率。没有它，后面每一项都难以验收。`AMDRyzenCPUPowerManagement` 实测 `caps = 0x3c02`，具备 PM Table 能力。
2. **`bat_wait_spin_us` 从 10 降到 0：** 纯配置改动，可随时试。目前约 96% 的等待由中断唤醒（`wakeups = 317724`、`polls = 13168`、`overflows = 0`）；改后若 `polls` 占比上升就退回。
3. **`vmMap()` 开销降为最低优先级：**
   - v1 引用的 `44.8 s` 是开机约 10 小时的累计值。08:16 时累计 `58.9 s`，平均约占单核 `0.16%`，每页约 `0.25 µs`。
   - 它是突发型的：07:55–08:16 约占单核 `1.1%`，另一次 40 s 采样只有 `0.06%`。
   - 所以先查**是谁在反复映射**，按客户端统计映射量，再决定是否优化。
   - **不做大块连续分配。** `doBoCreate()` 注释记录（2026-10-21）：物理连续分配在内存碎片化后，会先搜索 400 ms 再失败，每个 Metal 应用启动多花约 0.8 s，因此才改回按页分配。
   - 可以做的低风险项：`fPool` 本身连续，映射它时尝试 `PTE_FRAG`；未绑定 VMID 的 context 现在已经不做 TLB flush。

---

## 4. 与 EFI 侧外部 PCIe ASPM L1.2 的协作边界（摘要）

本部分归口 EFI 仓库 `config.plist`（独立于 `nullarc` kext，但与第 9 项 NBIO 内部桥深睡形成完整闭环，详见 `EFI-DEVICE-OPTIMIZATION-TODO.md` 第 9 项）：
- **`GPP6 (0:2:2) ↔ WLAN AX210 (1:0:0)`**：硬件全支持 L1.1/L1.2 + ClockPM + LTR；因 Tahoe `IOPCIBridge::calculateL1PMParameters()` 存在 `T_PON` 未取 `max` 缺陷，**严禁使用 4 B `pci-l1ss-enable`**，必须分步验证 `pci-aspm-default = <02010000>`（开 `CLKREQ#`）→ `pci-max-latency = <03100310>` + 8 B `pci-l1pm-control`（`GPP6=<0f1e0041 79000000>`，`WLAN=<0f000041 79000000>`，统一 `T_PON=150µs`）。
- **`GPP8 (0:2:4) ↔ NVME KIOXIA BG5 (3:0:0)`**：系统启动盘风险较高，待 `WLAN` 稳定后再分步测试 `<02010000>` → `<073c0041 79000000>` / `<07000041 79000000>`。
- **`GPP7 (0:2:3) ↔ DEV0 RTS525A (2:0:0)`**：BIOS 根端口锁死 ASPM/L1.2，不强配 L1.2（交由 `RealtekCardReader 0.9.8` 自身管 idle/D3），顺手清理 `config.plist` 中无效的 `GPP7/DEV0` `pci-aspm-default`。

---

## 5. 实施路线图与验收门禁

每一步单独开机、单独验收，通过后才进入下一步。每个新功能都要有独立开关，沿用 `phxboot-no-*` 的做法。

| 阶段 | 任务 | 归属 | 验收门禁 | 回退 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase 0a** 同步 | 实机启动脚本的 TMR 与固件检查同步回仓库；`PHX_VRAM_TMR_CAP` 提高到能容纳 `0x4A00000`，超限改为报错而不是截断（**2026-12-31 `nullarc` `8de5a43` b42 已落地，仓库 `PhxBringup.kext` 已同步至 b43**） | nullarc | 仓库与实机脚本 diff 只剩有意差异；17 份固件 `status 0` | 保留实机脚本备份 |
| **Phase 0b** PM | B1 + B2 + B3 一起修；加调试入口强制 `1 → 0 → 1`；修 `doSubmit()` 的假完成路径（**2026-12-31 `nullarc` `8de5a43` b42 已落地**：消除 `VGA@0` 自环，21 次 `phx_pm_cycle` + 20 次息屏通过；`ccad24f` b43 + `0c44b3f` `mesboot` B-73/74/75 同步完成 SDMA 启动与空闲 800 MHz/0.70 V） | `PhxBringup` | `PhxBringup` 父节点为 `VGA@0`，自环消失，`CurrentPowerState = 1`；强制循环后 `phx_irq_count` 继续增长；息屏唤醒 20 次正常 | 换回 build 41 |
| **Phase 0c** DSC0 | `setDcnUnusedPg()` 只关未使用的 DSC（**2026-12-31 `nullarc` `8de5a43` B-68 代码已落盘，待单管线实机复测**） | `PhxAccel` | ODM 模式行为不变；`single` 模式下 `dcn_pg=1` 不断流 | `phxfb_dcn_pg=0` |
| **Phase 0d** 基线 | 接入 SMU PM Table（**2026-12-31 工具已落盘**：`amd-cpu-pm pmtable` 读 `0x004C0007` + `power-audit.sh` + `phase0d-probe.sh`）；测电池暗屏与亮屏静置，每次 ≥ 10 min、各 3 次；只读探测 DPCD、`0x277` 与 MTRR | `Tools/power` | 同条件三次结果相差 < 5% | 只读 |
| **Phase 1** 亮屏 | ① ATHUB → HDP → NBIO → IH 逐项开（b43 `debug.phx_ip_cg` + `debug.phx_gfxoff_drain_us` 已落盘实测，省电 ≤0.2 W 默认关）；② 方案 A（ODM + Z8）与 B（单管线不压缩）对比；③ 排空即 Allow GFXOFF | `PhxBringup` + `PhxAccel` | 每项 10 min 轻负载 + Metal 压测：0 `phx_hang_kills`、0 `0xFFFFFFFF`、`phx_irq_polls` 占比不升、功耗下降超过测量误差 | 各项独立开关 |
| **Phase 2** 暗屏 | Stage 1 → 2 → 3 | `PhxAccel` + 启动脚本 | 每阶段 20 次息屏唤醒，含 5 min 长暗屏；0 黑屏、花屏、WindowServer 崩溃 | 退回仅关背光 |
| **Phase 3A** 系统 S4 | `PhxAMDFB` 纯 GOP 下用 `AppleACPIPlatform` 1 B `_S4` 补丁 + `HibernationFixup 1.5.4`（`hbfx-ahbm=65`）+ `HibernateMode=NVRAM` + `DiscardHibernateMap=False` + `pmset -a hibernatemode 25 standby 1` 跑通真 S4（**2026-12-31 实机通过**：`kern.hibernatecount=1`、`WakeTime=2.453 s`、非 GPU 外设全在线） | EFI | 真断电恢复，非 GPU 外设全在线 | `sync-esp-phase3a-s4.sh --rollback` |
| **Phase 3B** GPU S4 | §2.2–§2.5 + `battery-saver-agent.sh` 唤醒重同步 + S4 底座转正默认 `EFI/OC/`（**2026-12-31 实机通过并转正**：`PhxBringup` b44 `703 ms` + `PhxAMDFB` `93 ms`，电池态 `WakeTime=2.368 s`，`phx_gpu_rebuilds=1`、`phxfb_panel_restores=1`，外设与 CPU/SMU 省电全恢复） | 全部 | 满血 780M 120 Hz + 外设 + CPU/SMU 断电冷恢复（已实机通过，合盖/耳听留作日常顺手复测） | `sync-esp-phase3a-s4.sh --rollback` / `-phxbringupoff` |
| **Phase 4** 收尾 | 定位反复映射的客户端；常驻 `AllowGfxOff` 实验 | nullarc | 映射量或提交延迟有可测改善 | 各项独立开关 |

---

## 6. 12 个审计问题的结论

| # | 问题 | 结论 | 状态 |
| :-: | :--- | :--- | :--- |
| 1 | 源码差异 | B1、B2 仍在，并新增 B3。没有用户 BO 放进 carve-out，发现 A 成立 | 已核实 |
| 2 | Gate 与休眠看门狗死锁 | 风险真实。`WillSleep` 阶段先放行最后一次 flush 并排空，到 `setPowerState(0)` 再关 Gate；用电源父子关系保证显示侧先退出 | 设计，须实测 |
| 3 | 客户端超时与丢唤醒 | 内核等待每 `2 ms` 重查一次，不会永久丢唤醒。`WAITSEQ` 单次上限 2 s，BO 释放等待上限 5 s，WindowServer 累计 50 s 判设备丢失且计入睡眠时间。关键是睡前必须排空 | 已核实 |
| 4 | wired 内存的物理地址 | 休眠按物理页号恢复 wired 页，前提成立。要核对的是所有 GPU 可见页在睡眠时确实处于 wired 状态，包括 `doBoImportHost()` 的用户页 | 机制成立，须实测 |
| 5 | `PrepareMp1ForUnload` | opcode `0x0C`；`0x30` 是 `IspStutterOff_MmhubPgEn`，`0x25` 是 `AllowZstates`。S4 默认不发 `0x0C` | opcode 已核实 |
| 6 | 地址与 PAT | 地址可能变化，必须比对，不一致就拒绝恢复。`_pat_init()` 已被现有补丁覆盖 | 部分核实，见 §2.6 |
| 7 | GC MMIO 漏网路径 | 见下方清单 | 已核实 |
| 8 | 运行期切换管线 | 必须先退出 Zero-Copy，切换后重新保存原始配置并校准 DRR，步骤见优化 2 | 设计，须实测 |
| 9 | Stage 1 时序 | v1 的操作内容本身不可行，已重写 | 已修订 |
| 10 | DMCUB 固件冲突 | 冲突风险存在。背光（`0x63d4` / `0x63d9`）、AUX、`V_TOTAL` 目前都由 CPU 直写，加载 DMCUB 前要逐项确定唯一的控制方 | 未决 |
| 11 | 逐项门控风险 | 只剩 4 项。HDP 影响 BAR0 写入一致性，NBIO 与 IH 影响中断延迟，按优化 4 的顺序逐项开 | 须实测 |
| 12 | 64 KiB 连续分配 | 不做，见优化 5 | 已定 |

**第 7 问：GC / MMHUB 访问清单** `[源码已核实]`

| 路径 | 是否有 `gfxOffDisallow()` 保护 |
| :--- | :--- |
| `gpuSubmit()` → `vmBind()` → `vmFlushTlb()` | 有，由 `gpuSubmit()` 提供 |
| `vmMap()`、`vmUnmap()`、`vmidFree()` 的 TLB flush | 有 |
| `killWaves()`、`setCgPgEnabled()`、`setFenceIrqEnabled()` | 有 |
| `readRegs()`、`writeReg()`（含 `phxctl`） | 有，按 `isGcRegRange()` 判断 |
| `gpuRetiredLocked()`、`queueFence()` | 不需要，只读 BAR0 |
| `ihFilter()` | 不需要，只碰 BAR0 与 IH 寄存器 |
| `stop()` → `ihDisableLocked()` | **没有**，会写 `CP_INT_CNTL` 等 |
| `PhxAccel` 的 `zcFlushTlbLocked()`、`zcInitHwLocked()` | **没有**，直接写 MMHUB，与 `PhxBringup` 无协调 |

锁顺序（由外到内）：`lifecycleLock` → 客户端 `lock` → `gpuLock` → `gfxOffLock` → `smuLock`；`waitLock` 是独立的叶子锁。持 `lifecycleLock` 写锁等待回调时，回调内不能再取 `lifecycleLock`（build 39 Fix 2A）。

---

## 7. 尚未核实的事项

编码前或实测时需要逐项关闭：

1. ~~`VGA@0` 的电源自环对系统睡眠的实际影响。~~ **（2026-12-31 已关闭 `[实机已验证]`）**：`nullarc` `PhxBringup` b42/b43（`8de5a43`，已同步至本仓库 `EFI/OC/Kexts/PhxBringup.kext`）已修复 `B-67` 电源树父子关系并通过 21 次 `phx_pm_cycle` 与 20 次息屏验证。
2. 让 `PhxAMDFB` 成为 `PhxBringup` 的电源子节点后，息屏、唤醒的回调顺序。
3. 实际 ESP 中的 PAT 补丁与仓库配置是否一致；当前 `IA32_PAT` 与 MTRR 的真实值。**（2026-12-31 部分关闭 `[实机已验证]`）**：`phase0d-probe.sh` 只读挂载 `disk0s1` 核对确认 `PAT patches match repo == live ESP: True`，实时启用的 `Shaneee / Zormeister | Fix PAT | 15.0+`（`Count=0`，`Replace=89c0b806060606ba060606060f309090` → 写 `0x06060606_06060606` 至 `IA32_PAT 0x277`）与仓库一致；仅剩 Phase 3A 实测唤醒前后实时 MTRR 读数。
4. ~~上游 SDMA 与 MMHUB 门控函数只有摘要，未读到函数原文。~~ **（2026-12-31 已关闭 `[上游原文]`）**：已核对 `torvalds/linux/master` 原文，`mmhub_v3_0_1.c` 的 MGCG/LS 仅读写 `regMM_ATC_L2_MISC_CG`，`sdma_v6_0.c` 的 `sdma_v6_0_set_clockgating_state()` 为空实现 `return 0;`。
5. ~~RLC 就绪寄存器的偏移：`bringup5.sh` 读 `0xEE7E`，`phxctl` 的名称表写 `0xEE82`。~~ **（2026-12-31 已关闭 `[实机已验证]`）**：`phase0d-probe.sh` 实机读取 **`0x0EE7E = 0xC000001F`**（bits 31:30 + `0x1F` 就绪）、`0x0EE82 = 0x00000000`，确证 `0xEE7E` 为真 `RLC_RLCS_BOOTLOAD_STATUS`，`phxctl` 名称表 `0xEE82` 有误。
6. 方案 A 中，`V_TOTAL` 拉长出来的消隐是否真的允许进入 Z8。**（2026-12-31 电池态实机复核高危线索 `[实机已验证]`）**：拔电进入完整 `save` 档（`ExternalConnected=No`、`fclk=400`、`gfx=800`、`epp=240`、`cppc_lim=16..75`、`dcf=200/128MHz` 证实 `DeepSleep=100` 生效）后，`SMU 0x12` 仍返回完全一致的 **`0xF3FBFFFD`（bit 27 `FEATURE_ZSTATES_BIT = 0`）**；这意味着 BIOS `XMCC2209` 可能在 SMU 固件层直接禁用了 Z-states（与 ACPI 无 `\_SB.LPS0` 吻合），实测方案 A 与暗屏 Stage 1 时需用 PM Table（以及 `smu_v13_0_4_pmfw.h` 中的 `MP1_EXT_SCRATCH1.ZstateStatus`）验证硬件 Z8/Z9/Z10 是否实际发生进入，切勿默认 Z-state 必然带来省电。
7. eDP 面板断电后的最短重新上电时间，以及面板从 Sink D3 恢复时是否需要重训链路。**（2026-12-31 DPCD 只读能力已核实 `[实机已验证]`）**：`TL156MDMP31-0` 上报 DPCD 1.4 / **eDP 1.4b**（`0x0700=0x05`）、HBR2×4（`0x0001=0x14`, `0x0002=0xC4`）、DSC 1.1 1/2/4 slices（`0x0060..0x0064=01 11 00 76 0b`）、**`0x0003=0xC1`（bit 6 = 1，硬件支持 `NO_AUX_HANDSHAKE_LINK_TRAINING` 快速唤醒，且支持 TPS4）**、`0x0007=0xC0`（MSA ignore）、`0x0107=0x90`、`0x0160=0x01`、`0x0600=0x01`、`0x0070..0x0071=01 3a`（仅 PSR1、无 PSR2/SU 且退出须重训，进一步支持禁用全部 PSR）；实际 Sink D3 唤醒保留状态与断电 T12 时长仍须 Stage 2/3 实测。
8. 单管线两个档位在本机上的稳定性。
