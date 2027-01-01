# 非 GPU 设备 EFI 优化待做清单（Redmi Book Pro 15 2023）

> **记录日期：** 2026-12-30  
> **目标机型：** Redmi Book Pro 15 2023（AMD Ryzen 7 7840HS / Phoenix / macOS Tahoe 26.7.3 `25G342`）  
> **基线：** `EFI` 分支 `nullarc-native-mode` @ `93af6c1` + 本机实测 `ioreg` / `sysctl` / `system_profiler`  
> **范围说明：** 本清单聚焦 **非 `nullarc`（非 GPU / 显示框架）** 的 EFI 设备与系统配置优化，避免与另一个正在优化 `nullarc`（`PhxBringup` / `PhxAccel`）的 agent 冲突。功耗专项另见 [`Tools/power/POWER-OPTIMIZATION-TODO.md`](Tools/power/POWER-OPTIMIZATION-TODO.md)。

---

## 安全红线（动手前必看）

1. **绝不泄露或覆盖私有 SMBIOS**：改动实时 ESP 的 `config.plist` 前先备份，且原位保留 `SystemSerialNumber` / `MLB` / `SystemUUID` / `ROM`；提交到 git 仓库的 `EFI/OC/config.plist` 必须保持 SMBIOS 为空（遵循 `Tools/git/` 过滤器）。
2. **一次只动一个子系统**：每改完一项就重启验证实机 `ioreg`、功能与稳定性，始终保留可启动的回退 U 盘 EFI。
3. **不要碰这些正常关键项**：
   - `AppleMCEReporterDisabler.kext`：AMD 在 macOS 12.3+ 必需，删除会导致 panic。
   - `MacBookPro16,1` SMBIOS：`nullarc` 的 `AGPM` / `PhxAMDFB` / `X86PlatformPlugin` 依赖它。
   - `SSDT-CPUR.aml`：本机 CPU 在 `\_SB.PLTF.C000..C00F`，`AppleACPICPU` 和 `AMDRyzenCPUPowerManagement` 依赖 `PR00..PR15`。
   - `EC0` + `SSDT-EC.aml`（`ACID0001`）：`AppleACPIEC` 挂在 `EC0` 读电池，`EC` 无冲突。

---

## P0 — 明确的 Bug 修复与低风险快赢（优先）

### 1. 修复 `SSDT-PCI-PM.dsl` 漏关设备 Bug（Realtek RTS525A 读卡器 & AMD MP2C/SFH）
- **实机现状**：
  - `EFI/OC/ACPI/SSDT-PCI-PM.dsl` 给 `GPP7.DEV0`（`2:0:0`，Realtek RTS525A `10ec:525a`）和 `GP17.MP2C`（`4:0:7`，AMD SFH `1022:164a`）同时定义了 `_STA = 0` 与 `_DSM (#disabled)`。
  - 在 macOS 上 `_STA = 0` 会隐藏 ACPI 节点，导致 `IOPCIFamily` 直接按原始 PCI 枚举、**完全不执行 `_DSM (#disabled)`**（实测 `2:0:0` 和 `4:0:7` 的 `acpi-path` 为空、`IOName` 仍是原始 ID；而未设 `_STA=0` 的 `HDAU`/`XHC1`/`ACP`/`XHC4` 均已正常变为 `#disabled`）。
  - 外置 PCIe 读卡器链路 `GPP7@2,3` → `pci10ec,525a@0`（Gen2×1）当前无驱动、无 `pci-aspm-default`、长期停留在 D0（`CurrentPowerState=2`），会阻碍 SoC 深睡。
- **待办（路线 A/B 二选一）**：
  - *(不采用，已走路线 B)* ~~路线 A（继续禁用，纯省电）~~：删掉 `SSDT-PCI-PM.dsl` 中 `GPP7.DEV0` 和 `GP17.MP2C` 的 `_STA=0`（只保留 `_DSM (#disabled)`），用 `iasl` 重编译 `SSDT-PCI-PM.aml`；同时测试在 `config.plist` 为 `PciRoot(0x1)/Pci(0x2,0x3)` 及下属 `Pci(0x0,0x0)` 注入 `pci-aspm-default = <02000000>`（或排查 ACPI `_PS3` / D3hot）。
  - [x] **路线 B（恢复 SD 卡槽功能 + 正常电源管理）**：已从 `SSDT-PCI-PM.dsl` 解除 `GPP7.DEV0` 屏蔽并重编译 `.aml`，升级 `RealtekCardReader.kext` 至 v0.9.8 RELEASE（含 Tahoe 适配与 idle ASPM/LTR/L1SS 修复）、新增 `RealtekCardReaderFriend.kext` v1.0.5 RELEASE，并为 `PciRoot(0x1)/Pci(0x2,0x3)` 及下属 `Pci(0x0,0x0)` 注入 `pci-aspm-default = <02000000>`。已同步 ESP 重启实测：`DEV0@0` 恢复 `acpi-path` 与 `acpi-pci-pm=Yes`，两款 kext 正常加载（`17 ms` 挂载完整存储栈），`SPCardReaderDataType` 原生识别为 Built in SD Card Reader（BIOS `GPP7` 根端口 `LCap` 未开 ASPM，由 `RealtekCardReader` v0.9.8 自身管理 idle/CLKREQ/D3 delink）；待后续手头有 SD 卡时补测物理读写与热插拔（`GP17.MP2C` 的 `_STA=0` 暂保留不动以便单子系统隔离验证）。
- **验证方式**：
  ```bash
  ioreg -r -c IOPCIDevice -w0 | grep -E 'pci10ec,525a|pci1022,164a|GPP7|DEV0|MP2C|IOName|acpi-path|pci-aspm-default'
  ```

### 2. 消除 USB 控制器启动 4 秒卡顿 & 清理重复 ACPI
- **实机现状**：
  - 启动耗时中除 `PhxAMDFB` 外最慢的是 `XHC4@0,4`（`2005 ms`）和 `XHC1@0,4`（`2004 ms`）。
  - 虽然 `SSDT-PCI-PM.aml` 已禁用它们，但 `EFI/OC/Kexts/UTBMap.kext/Contents/Info.plist` 里仍保留了 `XHC1`、`XHC4` 两个 0 端口 personality，`USBToolBox` 每次开机仍会强行匹配并各阻塞 2 秒。
  - `EFI/OC/ACPI/SSDT-USB-Reset.aml`（禁用 `GP17.XHC1.RHUB`）与 `SSDT-PCI-PM.aml`（禁用 `GP17.XHC1`）功能完全重叠。
- **待办**：
  - [x] 从 `EFI/OC/Kexts/UTBMap.kext/Contents/Info.plist` 移除 `XHC1` 和 `XHC4` 的 `IOKitPersonalities` 条目（仅保留 `XHC0` 5 端口与 `XHC3` 2 端口；`Tools/usbmap/UTBMap-full-Info.plist` 归档副本未动）。
  - [x] 在 `config.plist` 中停用冗余的 `SSDT-USB-Reset.aml`（保留文件与禁用条目便于后续按需回退）。
  - [x] （顺手补强）完善 `EFI/OC/ACPI/SSDT-USBX.dsl` 并重编译 `SSDT-USBX.aml`（补齐 `kUSBSleepPowerSupply` / `kUSBWakePowerSupply = 0x13EC` (5100 mA)、保留 `0x0BB8` (3000 mA) 单口限流、加入 `_OSI("Darwin")` 与 Apple `_DSM` UUID 校验）。
- **验证结果（2026-12-30 重启实测通过）**：
  - `XHC1@0,4`：`2007 ms → 9 ms`（`IOName = #disabled`，无 `USBToolBox` / `AppleUSBXHCIPCI`）；`XHC4@0,4`：`2011 ms → 3 ms`（合计消除 ~4.0 s 启动阻塞，`GP19` 同步降至 `1019 ms`）。
  - `USBX@0` 与 `AppleUSBHostResources` 均正常生效 `kUSBSleepPowerSupply = 5100`、`kUSBWakePowerSupply = 5100`、`kUSBSleepPortCurrentLimit = 3000`、`kUSBWakePortCurrentLimit = 3000`。
  - `XHC0`（`port-count=7`，外接 U 盘与 AX210 蓝牙 `8087:0032` 正常在线）与 `XHC3`（`port-count=2`）均无回退。

### 3. Intel AX210 解锁 Wi-Fi 6 (802.11ax) + 移除冗余 `NullEthernet`
- **实机现状**：
  - 原 `AirportItlwm.kext`（kgp-macPro 2.0.0，`KGP_RX_EXPERIMENT = AirportItlwm-Tahoe-AX-P10-HE`）默认 `ItlwmAxHeSetup = "off:no-opt-in"`，仅开启 `a/b/g/n/ac`。反汇编 `ItlIwx::iwx_setup_he_rates` 确认：AX210 已通过 `iwx_p10_ax_he_target` 与 NVM 11ax 检查，加入 `-itlwmhe`（`ic_userflags` bit 31）解锁 HE/11ax，`-itlwmbf`（bit 6）在 HE 下启用 SU-Beamformee。
  - `en0`（`AirportItlwmInterface`）已自带 `IOPrimaryInterface = Yes` 且 `IOBuiltin = Yes` 且排在网络服务第 1 位；`NullEthernet.kext` + `SSDT-RMNE.aml` 仅多出一个断线且持续发 link-local 广播（`169.254.x.x`）的假 `en1`（`Ethernet 2`）。
- **待办**：
  - [x] 在 `boot-args` 中加入 `-itlwmhe -itlwmbf`（保留 `phxdebug=1` 等全部既有参数），同步 ESP 并重启实测。
  - [x] 在 `config.plist` 中禁用 `NullEthernet.kext` 与 `SSDT-RMNE.aml`（保留文件作切回 `itlwm` 回退），同步 ESP 并重启核对网络接口与服务。
  - [x] 评估 `awdl0` 后台扫描唤醒开销：实测 `ifconfig awdl0` 无 `UP`/`RUNNING` 标志（`flags=8802`），`netstat -I awdl0 -b` 收发均为 `0` 包；反汇编 `AirportItlwm::setSYNC_ENABLED` 确认 AWDL IOCTL 仅为纯软件存根（不触发硬件射频扫描），无需额外处理。
- **验证结果（2026-12-30 重启实测通过）**：
  - `nvram boot-args` 已生效 `-itlwmhe -itlwmbf`；`WLAN@0` 上报 `ItlwmAxHeSetup = "on"`（`ic_caps = 0xB2700001`，`IEEE80211_C_HE` bit 31 已置位），`SPAirPortDataType` 中 `Supported PHY Modes` 由 `a/b/g/n/ac` 升级为 **`802.11 a/b/g/n/ac/ax`**。
  - 当前所在路由器为 5 GHz 40 MHz Wi-Fi 5 AP，向下兼容稳定协商在 `802.11ac` / MCS 9 / `400 Mbps`（0% 丢包、网关最小延迟 `1.7 ms`）；接入 Wi-Fi 6 AP 时将自动协商 `802.11ax`（待后续连 Wi-Fi 6 路由器时可补看 `PHY Mode: 802.11ax` 与 `ItlwmHeLink`）。
  - `NullEthernet.kext` 未加载、`RMNE` 已从 ACPI/IOReg 消失，`networksetup -listallhardwareports` 仅剩 `Wi-Fi (en0)`，`en0` 保持 `IOBuiltin = Yes`、`IOPrimaryInterface = Yes` 且排服务第 1 位（系统设置中如残留灰色的 `Ethernet 2` 服务，可按需手动删除）。
- **验证方式**：
  ```bash
  system_profiler SPAirPortDataType | grep -E 'PHY Mode|Channel|Transmit Rate|MCS'
  networksetup -listallhardwareports
  ioreg -r -c IOEthernetInterface -w0 | grep -E 'BSD Name|IOBuiltin|IOPrimaryInterface'
  ```

### 4. 同步 ESP 定制版 `VoodooI2CHID.kext` 回仓库（防覆盖丢失）
- **实机现状**：
  - 本机实时运行的 `VoodooI2CHIDDevice` 已包含 AMD GPIO pin 8 门控与两级轮询退避补丁（`vi2c-amd-gate = Yes`、`vi2c-amd-verified = Yes`、`vi2c-amd-pin = 8`），此前仓库中的 `EFI/OC/Kexts/VoodooI2CHID.kext` 仍是原版二进制（UUID `92D5DDB4-D6CC-3D21-892D-DD1BDFF81676`）。
- **待办**：
  - [x] 已从内置 ESP（`disk0s1`）只读同步定制版 `EFI/OC/Kexts/VoodooI2CHID.kext` 回仓库并校验一致（UUID `2E449861-B4A6-3083-97E9-DCB7109049CC`，SHA-256 `be12c980b064956d9d02ac332c02aa647c22eb7e6cee4f2e2c7556ef50af550d`，`193,456 B`，ad-hoc 签名通过；`Info.plist`、`CodeResources`、`VoodooI2C.kext`、`SSDT-TPD0.aml` 均与 ESP 完全一致）。
  - **已核实的定制逻辑（反汇编确认，未在本机找到对应源码）**：
    - `initAmdGpioGate()` 只读映射 AMD FCH GPIO MMIO `0xFED81500`（`0x400` 字节，默认 pin 8），经首次 I2C 读取自校验 bit 16 ActiveLow 后开启 `simulateInterrupt()` 跳过门控（引脚高电平时直接跳过 I2C 读取并累加 `vi2c-skips`，引脚拉低时单次最多连读 4 帧；每 200 tick 刷新一次 IOReg 统计）。
    - 内置两级空闲退避：活动态 **`8 ms`（125 Hz）**，无触摸超过 **`1.5 s`** 降为 **`40 ms`（25 Hz）**。
    - 支持 `boot-args`：`-vi2c-no-amd-gate`（禁用门控回退）、`vi2c_amd_pin=<0..255>`（覆盖 GPIO 引脚号）。

### 5. 替换 OpenCore `DEBUG` 构建为 `RELEASE` 版 & EFI 卫生清理
- **实机现状**：
  - 实机 NVRAM 显示 `opencore-version = DBG-108-2026-09-27`（DEBUG 构建）。
  - `EFI/OC/Kexts/` 原存在约 ~23 MB 禁用/孤立 kext（含 15 MB 备用 `itlwm.kext`）；`EFI/OC/Resources/` 占 3.6 MB 但未加载 `OpenCanopy.efi`（`PickerMode=Builtin`）；`HoRNDIS.kext` 常驻启用；`revpatch` 在 `4D1FDA02` 与 `boot-args` 中重复配置。
- **待办**：
  - [x] 已完成 OpenCore 1.0.8 `RELEASE` 替换与 EFI 卫生清理，通过 OpenCore 1.0.8 官方 `ocvalidate`（0 错误，磁盘与 `config.plist` 1:1 对应，`EFI/` 体积 `61 MB → 36 MB`，减少 ~25 MB），已同步 ESP 并重启实测通过：
    - `EFI/BOOT/BOOTx64.efi`、`EFI/OC/OpenCore.efi`、`EFI/OC/Drivers/OpenRuntime.efi`、`EFI/OC/Drivers/ResetNvramEntry.efi` 全部替换为上游 OpenCore 1.0.8 `RELEASE` 构建（`HfsPlus.efi` 保持不动）。
    - 将备用 `itlwm.kext`（15 MB）、`NullEthernet.kext`、`SSDT-RMNE.{aml,dsl}` 移至 `Tools/backup/` 并同步适配 `Tools/apply-airportitlwm-tahoe.py --revert`。
    - 删除未使用的 `EFI/OC/Resources/`（3.6 MB，保持 `PickerMode=Builtin`）、`HoRNDIS.kext`、废弃/孤立 kext（`NootedRed`、`AppleALC`、`Rtl89Driver`、`SMCLightSensor`、`USBPorts`、`UTBDefault`）、废弃/孤立 ACPI（`SSDT-PLUG-ALT`、`SSDT-CPUR.hex`、`SSDT-Disable_Network_GPP6`、`SSDT-PNLF`）及 `.DS_Store`。
    - 从 `boot-args` 移除重复的 `revpatch=cpuname,sbvmm`（保留 `NVRAM 4D1FDA02:revpatch = sbvmm,cpuname` 及 `Delete` 项）。
  - [x] （单独隔离测试 / 2026-12-31 重启实测通过）`Kernel → Quirks → LapicKernelPanic = False` 已同步实机 ESP 与仓库 `EFI/OC/config.plist`：一次正常启动，`hw.ncpu = 16` / `hw.physicalcpu = 8`（`cpu 0..15` LAPIC ID `0x00..0x0F` 全核上线）、内核日志 0 LAPIC/NMI 异常，`HibernationFixup 1.5.4` + `PhxBringup` b44 + `PhxAccel` 120 Hz Zero-Copy 全正常。
- **验证结果（2026-12-30 重启实测通过）**：
  - `nvram 4D1FDA02:opencore-version` = **`REL-108-2026-09-27`**（已由 `DBG-108` 切换为 `RELEASE`）。
  - `boot-args` 已去除重复的 `revpatch=`；`4D1FDA02:revpatch = sbvmm,cpuname` 与 `machdep.cpu.brand_string`（`AMD Ryzen 7 7840HS w/ Radeon 780M Graphics`）正常生效。
  - `HoRNDIS` / `NullEthernet` / `itlwm` 均未加载；`PhxBringup` (build 41) + `PhxAccel`、`AirportItlwm` (`en0`, `IOBuiltin=Yes`, `ItlwmAxHeSetup="on"`, `pci-aspm-default=2`)、`BlueToolFixup` / `IntelBTPatcher`、`RealtekRTS525AController`、`VoodooI2CHID` (`vi2c-amd-gate=Yes`, pin 8)、`ECEnabler` + `SMCBatteryManager`、`AMDRyzenCPUPowerManagement`、`NVMeFix` 均正常无回退。
- **验证方式（重启后执行）**：
  ```bash
  nvram 4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102:opencore-version
  nvram 4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102:revpatch 7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args
  sysctl -n machdep.cpu.brand_string
  kmutil showloaded --list-only | grep -Ei 'RestrictEvents|AirportItlwm|HoRNDIS|PhxBringup|RealtekCardReader'
  ```

---

## P1 — 核心缺失功能补齐（中高价值）

### 6. 板载声卡恢复（Senary/Conexant SN6140 / CX8070 `14F1:1F86` @ `4:0:6 1022:15e3`）
- **实机现状（已恢复）**：全量 ACPI 审计确认本机无 I2C SmartAmp（扬声器直驱），且原厂 DSDT 未定义 `GP17.AZAL`/`HDEF` 节点（导致 EFI `DeviceProperties` 无法合并到 `4:0:6`）。
- **待办**：
  - [x] 删除 `config.plist` 中无效的 `DeviceProperties` HDA 条目，启用纯 EFI 方案 **`laobamac/SimpleHDA` v1.0.3 RELEASE**（`Lilu → SimpleHDA`，`MinKernel=25.0.0`，利用已启用的 `DisableLinkeditJettison=True`，零改动 `/S/L/E`、`/L/E` 和 `AuxKC`）+ `boot-args` 加入 **`shdaid=21`**。
  - [x] **验证结果（2026-12-30 重启实测通过）**：
    - `SimpleHDAState = "audio-engine-published"`，`SimpleHDABackend = "native"`，`SimpleHDAALCProvider = "embedded"`，`SimpleHDAControllerStarted = Yes`。
    - 实机总线上报 Codec 精确 ID **`0x14F11F86`**（`351346566`，Rev `0x00100100`），原生命中内置 `CX8070` `layout 21`（`AFGLowPowerState = 3`）。
    - **内置扬声器与 3.5mm 耳机孔均实测出声正常**；空闲时 `IOAudioEngineState = 0`、`coreaudiod`/`audiomxd` CPU 占用 `0.0%`（内置 DMIC 麦克风走 `GP17.ACP`，macOS 无驱动）。
  - [x] （可选）已安装官方 `SimpleHDA-HAL-1.0.3.pkg`（`/Library/Audio/Plug-Ins/SimpleHDA/AppleHDAHALPlugIn.bundle`，下次重启自动启用）并在拔电下跑 `power-audit.sh` 复测续航基线（`~/Documents/power-audit-20261230-195036.log`）：整机 **`-14.48 W`**（优于无声卡基线 `-15.65 W`）、SoC `8.81 W / 40.5°C`、5 s CPU 空闲 `98.5%`、HDA 空闲硬中断 **`0/s`**、`coreaudiod`/`audiomxd` 均为 `0.0%` CPU。

### 7. USB 等时传输（Isochronous）修复：`XHCILagFix` → 外接 USB 声卡 & 内置摄像头
- **根因定位（Tahoe `25G342` `BootKernelExtensions.kc` 反汇编确认）**：
  - `AppleUSBXHCIPCI::start` 硬编码单向量 MSI（`_interruptCount = 1`），AMD Phoenix 下仅 Interrupter 0 触发硬件 MSI。
  - 原版 `XHCILagFix 0.1.0` 将 Isochronous TRB 重定向到 Ring 0 后，硬件中断虽能实时抵达 `primaryInterrupt` → `IsochronousTransferRing::transferEvent` → `IsochronousRequest::update`，但 `filterOccurred` 仅对 Ring 2 置位 `_isochronousWorkFlags`，导致 `isochronousInterrupt()` 提前退出且 `primaryInterrupt()` 永不调用 `scavengeRequests()`，完成回调永远无法触发（且 `-xhciallrouteoff` 只是禁用整个 kext 的别名）。
- **待办**：
  - [x] 在 `Tools/xhcilagfix/` 从零实现并构建双模 **`XHCILagFix 0.2.0`**（零私有 `AppleUSBXHCI` 结构体偏移，通过单测 + 0 SIMD/MMX + 314 链接符号 + 15 动态符号 + 266/266 `IOService` vtable 与 Tahoe `25G342` 离线核对；原版 `0.1.0` 归档于 `Tools/backup/XHCILagFix-0.1.0.kext`）：
    - **Mode A（默认，`IsoMode = "ring0"`）**：继续走 Ring 0 真硬件 MSI，hook `filterOccurred`（无锁采集 `ml_cpu_int_event_time()`）、`IsochronousTransferRing::transferEvent`（注入新鲜 ISR 时间戳并标记 dirty ring）、`primaryInterrupt`（出栈后统一调 `scavengeRequests()`）、`AppleUSBXHCI::free`；空闲与流式均 **0 Hz 轮询**。
    - **Mode B（`-xhciisoring2`，可选 `xhciisopoll=250..4000`）**：Iso 保留在 Ring 2，按需挂 `IOTimerEventSource` 仅在 `ActiveIsoRings > 0` 时驱动 `isochronousFilterInterrupt` + `isochronousInterrupt`（空闲 **0 Hz**）。
    - **Mode C（`-xhciisofixoff`）**：仅路由非等时传输，用于 A/B 诊断。
  - [x] 从 `SSDT-PCI-PM.{dsl,aml}` 解除 `GP17.XHC1` 屏蔽并重编 `.aml`（`469 B`），从 `Tools/usbmap/UTBMap-full-Info.plist` 恢复 `XHC1/HS01`（`UsbConnector = 255`，`port-count = 1`）至 `UTBMap.kext`（`USBToolBox` 自动移除 ACPI `RHUB`，`SSDT-USB-Reset.aml` 保持禁用）。
- **验证结果（2026-12-30 两阶段重启实测通过）**：
  - **Stage 1（仅 `XHCILagFix 0.2.0`）**：一次启动，`Active = Yes`、`Failure = ""`、`Mode = "Ring 0 + Iso Scavenge"`、`IrqTsSource = "ml_cpu_int_event_time"`，内核日志 0 报错，AX210 蓝牙与 USB 存储正常。
  - **Stage 2（放开 `GP17.XHC1` + 内置 Xiaomi `2B7E:C687` 摄像头）**：无 60 s 卡顿，`XHC1` 仅 **`123 ms`** 就绪，`SPCameraDataType` 原生识别 `XiaoMi USB 2.0 Webcam`；QuickTime 实测 **720p 30 FPS**（`173/173` 帧，5 ms 解码）与 **1080p「最佳」**（`144/144` 帧，11 ms 解码）画面流畅、0 数据丢包、`IsoIrqTsHits` 100% 命中真硬件 ISR 时间戳；关闭相机后 `ActiveIsoRings = 0` / `IsoPollTicks = 0`、整机实时功耗 `-15.81 W` 无回退。（另：Photo Booth 收到 1080p 30 FPS `652/652` 帧但黑屏，日志定位为 `CIRenderDestination` 要求 `MTLTextureUsageShaderWrite`，属 `nullarc` GPU 渲染层独立问题；后续有外接 USB 声卡/麦时可顺手补测音频等时流。）

---

## P2 — 功耗、外设与细节打磨

### 8. 触控板进一步降唤醒（`25 Hz → <10 Hz / 息屏停扫` 或真 GPIO 中断）
- **根因定位（`VoodooGPIO.kext` 1.1 反汇编确认）**：
  - 原版 `VoodooGPIOAMD` 1.1 在 Phoenix `AMDI0030` 上启动卡死并非硅片问题，而是 5 个确凿实现缺陷：（1）`start()` 按线性偏移 `0x000..0x2D8` 清 bits `[15:11]`，写坏 `0xFC`（`WAKE_INT_MASTER_REG`，`kerncz_pins` 跳过 63）与固件引脚；（2）`do_amd_gpio_irq_handler()` 把 macOS 0-based `source=0` 误判为伪中断并在首帧清毁引脚；（3）ISR 内对 Level 引脚立即 `orl $0x1000` 解除屏蔽引发 IRQ 7 风暴；（4）`disableInterrupt`/`mask` 错用 `0xFFFFE000` 清毁触发模式/消抖并误关共享 IRQ 7；（5）`enableInterrupt()` 先使能后设触发模式且存在无超时忙等循环。
  - 另核实仓库原 `VoodooI2C.kext/Contents/Info.plist` 的 `OSBundleLibraries` 缺失 `org.coolstar.VoodooGPIO = 1.1`，补回后 OpenCore 可正常解析 `__ZN10VoodooGPIO9metaClassE`。
- **待办**：
  - [x] 在 `Tools/voodoogpio-amd/` 从零构建修复版 **`VoodooGPIO` 1.2.0**（修复全部 5 个 Bug + 零寄存器写入 `start()` + 中断风暴熔断器 + `-vgpioamdoff` 开关 + 零定时器 `sysctl debug.vgpio_amd_*` 遥测；通过 5/5 硬件状态机单测 + 0 SIMD/MMX + 305/305 链接符号 + 266/266 `IOService` vtable 与精确 `+0x850` 槽位离线校验；原版 1.1 归档至 `Tools/backup/`）。
  - [x] 在 `config.plist` 启用 `VoodooGPIO.kext` 1.2.0、停用 `SSDT-TPD0.aml` 与 `TPD0 _CRS → XCRS` 补丁放行原厂 `GpioInt(pin 8)`，并保留定制门控 `VoodooI2CHID` 作 `-vgpioamdoff -vi2c-force-polling` 一键回退安全网。
- **验证结果（2026-12-30 重启实测通过）**：
  - 一次启动成功：`org.coolstar.VoodooGPIO (1.2.0)`（`busy 0 ms`，`Version = "1.2.0-phoenix-fix"`，`State = "registered"`）正常挂载 `AMDI0030`；`TPD0` 切入 **`Interrupt Mode = "GPIO"`**（`gpioPin = 8`、`gpioIRQ = 8` Level-Low）；`VoodooI2CHIDDevice` 不再创建轮询定时器（`vi2c-skips` 消失）。
  - 触摸操作流畅，实机累计 **`debug.vgpio_amd_irqs = 3362`、`debug.vgpio_amd_dispatched = 3362`（100% 命中）**、`spurious = 0`、`empty = 0`、`readback_timeouts = 0`、`storm_tripped = 0`；pin 8 仅置位 `BIT(12)`（`0x08152B00 → 0x08153B00`），`WAKE_INT_MASTER_REG` 保持 `0xFF000000` 完好。
  - **5 s 静置实测**：`irqs = +0` / `dispatched = +0`（全场景 **0.00 Hz** 空闲唤醒，彻底消除 25 Hz 常驻定时器）；持续使用累计 `6079/6079` 命中、`0` 异常。
  - **拔电功耗基线复测（`~/Documents/power-audit-20261230-211259.log`，开机 3 min、`XHC1` 摄像头同步恢复、负载 `load 6.81` / `ALL_TASKS CPU 181.69 ms/s` 较前次高 +45%）**：**`Pkg idle` 唤醒降至 `95.18/s`**（对比 `19:50:36` 的 `109.73/s` 降 `-14.55/s`，对比 `16:41:44` 的 `116.29/s` 降 `-21.11/s`，首次跌破 `100/s`）、`Energy Impact` `6.89 → 6.48`、SoC `8.81 W → 8.49 W`、整机 `-14.65 W`（与前次 `-14.48 W` 持平，完全抵消 `XHC1` 恢复与高负载）、`powermetrics` 空闲 `GPIO`/`I2C` 硬中断 **`0.00/s`**。

### 9. PCIe ASPM L1.2 深度验证 & 合盖 S4 休眠（Hibernation）（2026-12-30 调研完毕）
- **调研结论（实机 `ioreg` / 启动日志 / Tahoe `25G342` `BootKernelExtensions.kc` 与已加载 kext 反汇编核实）**：
  - **PCIe ASPM L1.2 / CLKREQ / LTR（当前实测全关，已有明确技术路径）**：
    - `IOPCIBridge::setDeviceL1PMBits()`（`0xffffff80029ee7ba`）仅识别 **`pci-l1pm-control`**（`OSData` ≥8 B，`[Ctl1, Ctl2]`）或 **`pci-l1ss-enable`**（`OSData` 4 B）；若两者均不存在，会在每次 `setDeviceASPMState()` 时向扩展能力 `0x001E` `+0x08/+0x0C` **主动写入 `0x00000000`**（抹掉 BIOS 既有 L1.1/L1.2；单独加 boot-arg `pci-l1ss-override` 无效）。因此当前 `GPP6`/`WLAN` 与 `GPP8`/`NVME` 均仅停在普通 L1，L1.1/L1.2 为 0。
    - `IOPCIBridge::probeBusGated()` 按 `uint16_t` 读 `pci-aspm-default` 前 2 字节（bits `[1:0]` = ASPM，**bit `8` `0x0100` = `CLKREQ#`/ClockPM**）；当前 `<02000000>`（`0x0002`）把 `WLAN` 与 `NVME` 的 `LinkControl[8]` 显式写成了 `0`，需改为 **`<02010000>`（`0x0102`）**。
    - `probeBusGated()` 仅在存在 **`pci-max-latency`**（4 B，写入 LTR 扩展能力 `0x0018 + 0x04`）时调用 `enableLTR(dev, true)` 开启两端 `DevCtl2[10]`；`IONVMeController::SetPcieASPMState()` 仅调 `setASPMState(2)`、`NVMeFix 1.1.4` 仅管 APST、`AirportItlwm` 的 `iwx_config_ltr` 也未开启 PCIe `DevCtl2[10]`。
    - **三条外置 PCIe 链路能力与陷阱**：
      - `GPP6`（`0:2:2`，`L1PMCap=0x00791E1F`，`CMRT=30µs`，`T_PON=150µs / 0x79`）↔ `WLAN` AX210（`1:0:0`，`0x00481E1F`，`ClockPM=1`，`LTR=1`，`T_PON=18µs / 0x48`）：硬件全支持 L1.1/L1.2（交集 `0x0F`）。**关键陷阱**：反汇编 `calculateL1PMParameters()`（`0xffffff80029f469e`）发现其直接把 `remote` 的 `T_PON` 赋给 `local` 而未取 `max`——若用 4 B `pci-l1ss-enable` 会把 `GPP6` 错写成 `18µs` 导致唤醒异常，故**必须使用 8 B `pci-l1pm-control`** 显式将两端 `Ctl2` 均设为 `0x00000079`（`150µs`）。
      - `GPP8`（`0:2:4`，`0x00793C1F`，`CMRT=60µs`，`T_PON=150µs`）↔ `NVME` KIOXIA BG5（`3:0:0`，`0x00793C17`，`ClockPM=1`，`LTR=1`，`T_PON=150µs`）：硬件支持 PCI-PM L1.1/1.2 + ASPM L1.2（交集 `0x07`，缺 ASPM L1.1），两端时序一致；但为系统启动盘，风险高于 `WLAN`。
      - `GPP7`（`0:2:3`，`LinkCap=0x03737014` ASPM=0，`L1PMCap=0x00000012` 仅 PCI-PM L1.1）↔ `DEV0` RTS525A：BIOS 根端口锁死 ASPM 与 L1.2，实时 `pci-aspm-default` 已被交集清零，无需强配 L1.2（继续由 `RealtekCardReader 0.9.8` 自身管 idle/ClockPM/D3 delink，且可顺手清理 `config.plist` 中无效的 `GPP7`/`DEV0` 条目）。
    - **预期收益**：L1 → L1.2 合理预期省电约 `0.3–1.2 W`（需拔电 `power-audit.sh` 实测验证）。
  - **合盖 S4 休眠（Hibernation）（2026-12-31 满血 780M 120 Hz 真硬件 S4 已跑通并转正进默认 `EFI/OC/`）**：
    - **ACPI 基线**：启动日志明文显示 `AppleACPIPlatform: ACPI: sleep states S4 S5`（BIOS `XMCC2209` 无 `_S3`、无 `\_SB.LPS0`），常规 S3（`hibernatemode 0/3`）硬件不可用，仅 S4/S5 挂起到盘在 ACPI 层匹配；`LID`（`PNP0C0D` → `AppleACPILid`）、`AppleClamshellCausesSleep=Yes`、`FileVault=Off`、`AppleEFINVRAM WriteFlash=True` 与 APFS 剩余空间（`175.9 GB`）均已就绪。
    - **Blocker 1（已攻克）— `nullarc` GPU + 120 Hz 面板纯内核冷恢复**：100% 用户 BO、GPUVM 页表与 `fPool` 均在系统 RAM（零用户 VRAM 驱逐）；`nullarc` 侧先后完成 Phase 0a/0b/0c（b42/b43 + `mesboot` B-73/74/75 SDMA 空载 800 MHz/0.70 V）与 **Phase 3B 纯内核冷恢复**：`PhxBringup` b44（`5f72796`/`431038d`，仓库 `EFI/OC/Kexts/PhxBringup.kext` 已同步至 UUID `FAB60E62…`）将 18 份固件常驻内核快照并在断电唤醒后自动 17 步重建 GPU 与 SMU/CGPG/Fence IRQ；`PhxAccel`/`PhxAMDFB`（`f167b89`/`809e8ee`）内核化 `phx_edp_dsc120.h` 在唤醒后自动切回 120 Hz DSC 1.1 + ODM 2:1 并恢复 DRR/DCN PG/Zero-Copy/亮度。
    - **Blocker 2 — `AppleACPIPlatform` 无 `_S3` 门控 + `X86PlatformPlugin` `SLPT` 陷阱 + 128 B RTC（2026-12-31 反汇编全部核清，详见 `NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md` §2.6）**：
      - `checkSystemSleepAllowed()` 在调用睡眠策略前先调 `AppleACPIPlatformExpert::queryPlatformCanSleep()`，因 `resolveSystemStateSupport()`（`0xffffff800147eb89`：`shrb $0x3, %cl`）仅认 `_S3`/`\_SB.LPS0` 而返回 `0xe00002e2`（普通 `hibernatemode 25` 不置位 `mustHibernate()`）。需 1 字节 OpenCore `Kernel → Patch`（`com.apple.driver.AppleACPIPlatform`，`Count=1`，20 B 特征唯一命中：`03 → 04` 让真 `_S4` 置位 `fCanSleep=1`，绝不伪造 `_S3`）。
      - **关键反汇编修正**：本机 **`X86PlatformPlugin`（id 145）已加载并占据唯一 `IOPMSystemSleepPolicyHandler` 槽位**（重复注册返回 `0xe00002c5`，故无法由另一驱动直接重注册）。解码实时 `MacBookPro16,1` `SLPT`（10 条规则）确认：`hibernatemode 25` 下设 **`standby 0`** 会置位 `0x10000`（无匹配项 → 跌入 `[9]` `NormalSleep` → XNU 把 `hibernatemode` 清零并撞不存在的 `_S3`！）；必须设 **`pmset -a hibernatemode 25 standby 1 autopoweroff 0`** 才能置位 `0x20` 无条件命中 `SLPT[2]`（`Standby → getSystemStateForSleepType(5)=4 → _AcpiEnterSleepState(4)` 真硬件 S4，全程零触碰 `_S3`）。
      - **128 B RTC 与 `HibernationFixup 1.5.4` 源码暗坑**：本机 `RTC`（`PNP0B00`）仅暴露 `0x70..0x71`（`length=2`），`AppleRTC` 置 `fRtcMemorySize=128`，`setHibernateState()` 返回 `0xe00002db`（零 CMOS 风险但也零 NVRAM 写入）。需 `HibernationFixup 1.5.4`（Tahoe `25G342` 11/11 目标符号已验证存在）且**必须加 `hbfx-ahbm=65`**（`kern_hbfx.cpp:668-674` 默认 `0` 时根本不 hook `IOHibernateSystemSleep`！`65 = EnableAutoHibernation|DoNotOverrideWakeUpTime` 激活 NVRAM 同步、不改 RTC 闹钟、不干扰 `hibernatemode 25` 策略，并保留 `IOPCIBridge::restoreMachineState` PCIe 恢复）。
    - **Blocker 3 — AMD + Tahoe 26 唤醒与 OpenCore/Kext 协同：CPU/MSR 路径已全部审计干净**：
      - 反汇编 `_hibernate_machine_entrypoint` → `_acpi_sleep_kernel` 恢复段（`_rtc_nanotime_init`、`_mca_cpu_init`、`_mtrr_update_cpu`、`_ucode_update_wake_and_apply_cpu_was`、`_pat_init`、`_xcpm_init`、`_lapic_configure`）与 AP `_i386_init_slave`：全部无未打补丁的 Intel 专属 MSR 陷阱；实时 ESP 启用的 `Shaneee / Zormeister | Fix PAT | 15.0+`（`Count = 0`，`phase0d-probe.sh` 已核实 ESP == 仓库）已同时覆盖 `_mtrr_update_all_cpus+0x27c` 与 `_pat_init+0x6a`（全 WB `0x06`，验收标准为唤醒前后 `IA32_PAT 0x277` 与 MTRR 一致）。
      - **实机新发现 — 裸 `.Display_boot`（`-phxfboff`）硬编码禁止系统睡眠**：实机反汇编 `IONDRVFramebuffer::initForPM()`（`0x14d3ebe0`）及 `pmset -g assertions` 证实，`IOBootNDRV`（`.Display_boot`）无条件设置 `kIOPMPreventSystemSleep`（`0x8010`）导致卡死在 DarkWake。去掉 `-phxfboff`、仅保留 `-phxbringupoff -phxacceloff` + `/Users/Shared/gpu/phxboot-off` 由 `PhxAMDFB` 在纯 UEFI GOP 48 Hz 接管（`0x8000` 无阻塞）即可干净进入 S4。
      - OpenCore 配置：`Misc → Boot → HibernateMode = NVRAM`、`HibernateSkipsPicker = True`、`Kernel → Quirks → DisableRtcChecksum = True`（预防性保护）；**实机已验证 `DiscardHibernateMap = False`（Route 2）首测直接通过**。
    - **其余组件冷恢复就绪度（2026-12-31 Phase 3A & Phase 3B 实机真 S4 唤醒已全部实证存活）**：`RealtekCardReader 0.9.8`、`AMDRyzenCPUPowerManagement 3.52.1`（`cc6_on=1`/`cppc_active=1`/`epp=240`/`cppc_lim=16..75`）、`IONVMeController`/`NVMeFix 1.1.4`、`XHCILagFix 0.2.0`、`SimpleHDA 1.0.3`、`AirportItlwm 2.0.0`（含 `GPP6/WLAN` ASPM L1.2）、`IntelBluetoothFirmware 2.5.3`（`State: On`、`v12490`）、`VoodooGPIO 1.2.0`/`VoodooI2C`（`10440/10440` 命中）、`ApplePS2Controller`、`SMCBatteryManager`（`CycleCount=73`）在真 S4 断电唤醒后均在线；`Tools/power/battery-saver-agent.sh` 已补齐 `resync_after_hibernate()` 唤醒重同步逻辑（跟踪 `kern.hibernatecount` 递增后清空 `cpu_cc6.on`/`cpu_epp.profile`/`dcn_lp.on` 并重启 `cpu_cppc_cap`）。
- **待办（按可行性与风险排序；完整联合方案与验收门禁见 [`Tools/power/NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md`](Tools/power/NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md) v2）**：
  - [x] **[Phase 0d 工具链就绪 / 2026-12-31]** 在 `Tools/power/amd-cpu-pm.c` 接入 `AMDRyzenCPUPowerManagement` Selector 56/57 的 Phoenix SMU PM Table（`0x004C0007`，`2816 B`，fail-closed）分域功耗/时钟/核均 CC6 读数（`pmtable` 子命令，零 root 可读），并集成至 `Tools/power/power-audit.sh`；新增只读探针与 10 min 电池基线记录脚本 `Tools/power/phase0d-probe.sh`（覆盖实时 ESP PAT 一致性、`TL156MDMP31-0` DPCD、SMU `0x12`、RLC `0xEE7E`/`0xEE82` 与暗屏/亮屏可复现基线）。
  - [x] **[中 ROI / 独立可测] `GPP6/WLAN`（AX210）分步验证 CLKREQ + LTR + L1.2**：已通过保 SMBIOS 脚本 `Tools/power/sync-esp-pcie-pm.sh` 完成两步重启实测并同步仓库 `EFI/OC/config.plist`：
    - **Step 1（2026-12-31 重启实测通过）**：`GPP6/WLAN` 注入 `<02010000>`（`0x0102`）+ 清理失效 `GPP7/DEV0` 条目。反汇编 Tahoe `probeBusGated()`（`0xffffff80029f5927`）与 `IOPCI2PCIBridge::setDeviceASPMState()`（`0xffffff80029eeac7..0xffffff80029eeb04`）确认内核将 `<02010000>` 写入 `WLAN->reserved+0x14` 并经 `setDeviceCLKREQBits()` 向硬件 `LinkControl[8]` 置位 `CLKREQ#`，回写 `IORegistry` `"pci-aspm-default"` 时因与根端口 `aspmCaps`（`0x0002`）按位与故仍显示 `2`。
    - **Step 2（2026-12-31 重启实测通过）**：`GPP6/WLAN` 注入 `pci-max-latency = <03100310>` + 8 B `pci-l1pm-control`（`GPP6`: `<0f1e004179000000>`，`WLAN`: `<0f00004179000000>`，统一 `T_PON=150µs`）。一次启动成功，`ioreg` 两端精确生效，`WLAN@0` 就绪 `872 ms`，AX210 5 GHz MCS 9 / `400 Mbps`、网关 ping 10/10 0% 丢包（最小延迟 `1.899 ms`）、内核日志 0 AER/IOPCIBridge/AirportItlwm 报错（待拔电 10 min 基线复测纯电池收益）。
  - [ ] **[中低 ROI / 高风险谨慎] `GPP8/NVME`（KIOXIA BG5）分步验证 CLKREQ + LTR + L1.2**：待 `WLAN` 稳定后，按 `sync-esp-pcie-pm.sh --nvme-step1` → `--nvme-step2` 分步测试并验证磁盘读写延迟、冷暖重启与拔电功耗收益。
  - [x] **[Phase 3A & Phase 3B 满血 780M 120 Hz 真 S4 实机跑通并转正进默认 `EFI/OC/` / 2026-12-31]**
    - **Phase 3A（纯 GOP 隔离，AC 态）**：`kern.hibernatecount=1`、`sleepimage=1.54 GB`、断电 103 s 后 `Wake from Standby [CDNVA]`、`rd=122 ms`、`WakeTime=2.453 s`、非 GPU 外设全在线。
    - **Phase 3B（满血 780M 120 Hz M2，`PhxBringup` b44 + `PhxAccel` 面板冷恢复 + `battery-saver-agent.sh` `resync_after_hibernate()`，拔电电池态）**：`kern.hibernatecount=1`、`Wake from Standby [CDNVA] (BATT 100%)`、`hibmode=25`、`rd=114 ms`、**`WakeTime=2.368 s`**；`debug.phx_gpu_rebuilds=1`（17/17 步 **`703 ms`**，`phx_irq_count` 持续递增 `17683 → 25884`，`phx_hang_kills=0`，PM Table 实时 `socket=6.79 W`、`34.5°C`、`gfx=800 MHz/0.700 V`、`fclk/uclk/mclk=400 MHz`、`dcf=200/131 MHz`）；`debug.phxfb_panel_restores=1`（`step=0`，**`93 ms`**，`dsc120=1`、`drr=48..60 Hz`、`zerocopy=3`、`zc_flips 3096 → 4324`）；`cc6_on=1`、`cppc_active=1`、`epp=240`、`cppc_lim=16..75`；Wi-Fi（含 `GPP6/WLAN` L1.2）、BT（`v12490`）、`SimpleHDA`/`AppleHDADriver`、`VoodooGPIO`（`10440/10440`）全部在线。
    - **已转正进默认仓库**：`HibernationFixup 1.5.4` 正式移入 `EFI/OC/Kexts/HibernationFixup.kext`，1 B `AppleACPIPlatform` `_S4` 补丁 + `DisableRtcChecksum=True` + `HibernateMode=NVRAM` + `HibernateSkipsPicker=True` + `DiscardHibernateMap=False` + `hbfx-ahbm=65`（去除 `-hbfxdbg`）已合入默认 `EFI/OC/config.plist`；`Tools/power/tune-macos-power.sh` 电池 `pmset` 已同步改为 `hibernatemode 25` + `standby 1`；`Tools/power/sync-esp-phase3a-s4.sh` 已支持 `--promote`（生产同步）与 `--rollback`。*（注：合盖触发与醒后扬声器耳听留作日常使用顺手复测。）*

### 10. 蓝牙 Continuity、电池循环次数、传感器与键盘快捷键（2026-12-30 调研完毕）
- **调研结论（实机 `ioreg` / AppleSMC 103 键 / 原厂 `XMCC2209` DSDT+SSDT / kext 反汇编核实）**：
  - **电池循环次数 (`CycleCount = 0`) & 适配器功率 (`60W`)**：
    - `SMCBatteryManager` 读 ACPI 4.0 `BATT._BIX` Index 8 写入 SMC `B0CT`（当前 `0`）；原厂 DSDT `\_SB.BATT._BIX` **硬编码 `BPK1[0x08] = Zero`**，但同块 `EC0.ERAM`（`SystemMemory @ 0xFE0B0300`）已定义 16 位字段 **`BTCC`**（循环次数，与正常读出的 `BTFC`/`BTVT` 同区），且全文仅 1 个 `Method (_BIX)`，**可通过 `_BIX → XBIX` + 轻量 `SSDT-BATT-BIX.aml` 纯 ACPI 修复**。
    - 适配器 `60W` 与电池温度 `29.31°C` 虽在 `EC0.ERAM` 有真实寄存器（`ADPW` 瓦数、`BATT` 0.1 K 温度），但 `SMCBatteryManager` 的 `ACID::readAccess()` 硬编码 `0x431003c0453cbeba`（`0x3c = 60W`）且温度硬编码默认 `0x0b73`（`2931`），须维护魔改 kext，**ROI 低，暂不改动**。
  - **假光感 `SSDT-ALS0.aml`**：
    - 原厂全部 28 张 ACPI 表无任何 `ACPI0008` 物理光感（`SSDT-ALS0.dsl` 沿用自 `efi_firebat_u6c_simplify`）；实时 AppleSMC **`LsNM = 0`** 且无 `ALV0`/`ALRV` 键（`SMCLightSensor.kext` 已移除），`AppleSMCLMU` 空挂占 `89 ms` 启动耗时。
    - 反汇编 `/Library/Extensions/PhxAccel.kext` 确认 `PhxBacklight` 直接读写 eDP PWM MMIO 并走 `IODisplayParameterHandler` → `AppleBacklightDisplay`，零依赖 `ALS`/`LMU`，**可低风险停用测试**。
  - **蓝牙 Continuity & AC `pmset`**：
    - `OpenCore` `ExtendBTFeatureFlags` 目标符号 `IOBluetoothHostController/HCIController::SetControllerFeatureFlags` 在 Tahoe `BootKernelExtensions.kc` 已不存在（USB 蓝牙栈已迁入用户态 `bluetoothd`，仅残留 `IOBluetoothDevice::setDeviceSupportedFeature`），开启收益极低。
    - 仓库现装 `BlueToolFixup.kext` 2.7.6（`kgp-macPro`）内置 `KGPBLE` Intel AX/BE BLE 扩展广播补丁，**7/7 处特征字节全部精确命中本机 `/usr/sbin/bluetoothd`（`x86_64` slice）**，目前因未加 **`-kgpble`** 而关闭（社区偶有启动卡顿/黑屏个例，需单独留 U 盘验证）。
    - **架构上限**：`AirportItlwm` 的 AWDL IOCTL 仅为软件存根（`awdl0` 收包恒为 `0`），因此 `-kgpble` 仅有望改善 **BLE + iCloud/LAN 类接力**（Handoff、通用剪贴板、即时热点/AirDrop BLE 发现），**无法支持真 AWDL 功能**（AirDrop 传文件、无线 Sidecar/通用控制/连续互通相机、Apple Watch 自动解锁）。
    - `Tools/power/tune-macos-power.sh` 仅管理 `pmset -b`，实机 AC 侧已于 S4 推进阶段同步清零 `womp=0` / `powernap=0` / `proximitywake=0` / `tcpkeepalive=0` / `networkoversleep=0`（`ifconfig en0` 已无 `MAGICWAKE`）。
  - **CPU 温控功耗墙 & 风扇监控**：
    - 实机 `/usr/local/libexec/redmibook-amd-cpu-pm status` 报告 `caps = 0x3c02`，反汇编 `AMDRyzenCPUPowerManagement 3.52.1` 精确核实 ABI：
      - **CPB 睿频开关**：读取为 **sel 11**（`getCPBState`，注意输出为 16 B `structureOutput` `[cpb_supported, cpb_enabled]`，并非 sel 19）、写入为 **sel 12**（`setCPBState`，1 scalar `0|1`，经 `mp_rendezvous` 全核写 `MSR 0xC0010015` bit 25，持久化且内核 `reapplyPerCoreConfig()` 支持唤醒重施）。
      - **移动 APU 功耗墙**：`caps` bit 1（`0x0002`）启用 **sel 41**（`setPowerLimits`，需 3 个 scalar 均在 `[1000, 500000]` mW），在 `kSmuRembrandtPhoenix` 下经 `kRsmuApu`（`0x03B10A20/A88/A80`）将 `args[0]` 同步写入 **`0x31`（STAPM）/ `0x32`（Fast PPT）/ `0x33`（Slow PPT）**，驱动缓存读回走 **sel 36**，硬件实时值走 PM Table `0x004C0007`（含 `0x040` `tctl_lim=100°C` / `0x058` `stt_lim=60°C`）；`setCHTCLimit`（sel 46，`0x9f56=0`）与桌面 PBO/CO 均不支持。
    - 实时 SMC `FNum = 0`；`AMDRyzenCPUPowerManagement::findBoardEC()` 仅支持台式机 SuperIO 与华硕水冷主板 EC；原厂 `EC0.ERAM` 虽有 9 路温度 `TSR0..TSR8`（`TSR1` → `TZ01._TMP`，`TSR4` 机身超 `60°C` 触发 `_Q9C` 限 `5W`），但未暴露风扇 RPM 寄存器（`SSDT-9` `APX7` 写死 `0xFFFFFFFF`），需通过 `SSDT-5` `WMID.WMAA`（`MIFS` SMI `0xD0`，对应 Linux `bitland-mifs-wmi`）读取，macOS 无现成驱动，**工程量大/ROI 低，暂缓**。
  - **键盘 Fn 快捷键与 `Fn+K` 性能档**：
    - 亮度键走 `_Q04`/`_Q05` → `Notify(GP17.VGA.LCD, 0x87/0x86)` → `BrightnessKeys.kext`（已原生工作）；音量等常规多媒体键走 `KBC0` 标准 PS/2 扫描码。
    - **16 个小米专属 Fn 键**（`_Q06 / _Q10~_Q13 / _Q17~_Q18 / _Q24~_Q2E`）**不发 PS/2 码**（仅开 `LogScanCodes` 抓不到），而是调 `WMID.QV20(code)` → `Notify(WMID, 0x20)`。其中 `_Q13`（键盘背光 `KBBL`）、`_Q17`（`Fn+Esc` `FNLK`）、`_Q18`（CapsLock `CPLK`）由 EC 自控。
    - **`Fn+K`（`_Q24`）失效原因**：轮换 `EC0.STNM`（`1 均衡 45W → 3 极速 54W → 2 静谧 15W → 1`）的逻辑在 `WMID._WED(0x20) → EV20 Case 0x16` 中，macOS 无 WMI 监听者调 `_WED(0x20)`，故 `_Q24` 虽随后调 `HPTC(STNM)` 下发 AMD `ALIB(0x0C)` 但档位不变。重命名 `_Q24 → XQ24` 补调 `WMID.EV20()` 即可纯 ACPI 恢复。
    - 其余小米 Fn 键可借 `VoodooPS2Keyboard` 原生 ACPI 通知机制，在 `_Qxx` SSDT 中向 `\_SB.PCI0.LPC0.KBC0` 发送 `Notify(KBC0, 0x03xx / 0x04xx)` 合成 PS/2 按键并走 `Custom ADB Map`。
- **待办（按 ROI 排序）**：
  - [x] **[高 ROI] 电池循环次数修复**：新增 `EFI/OC/ACPI/SSDT-BATT-BIX.{dsl,aml}`（`324 B`，`iasl` 0 错 0 警 + `acpiexec` Darwin/0xFFFF/Windows 三场景仿真通过）并在 `config.plist` 添加唯一 DSDT 改名 `_BIX → XBIX`（`5F 42 49 58 00` → `58 42 49 58 00`，`Count=1`，通过 `ocvalidate` 0 错校验），已原位同步 ESP 重启实测通过：
    - `ioreg -rw0 -c AppleSmartBattery`：`CycleCount = 72`（`LegacyBatteryInfo`、`BatteryData` 同步为 `72`，`MaxCapacity=3754` / `DesignCapacity=4663`、`Manufacturer=SUNWODA`、`DeviceName=R15B06W` 均无回退）。
    - `system_profiler SPPowerDataType`：`Cycle Count: 72`、`Condition: Normal`。
    - AppleSMC 实时键：`B0CT [ui16] = 0048 (72)`；`BATTBIX` SSDT 加载正常。
  - [x] **[高 ROI] 停用并清理假光感 `SSDT-ALS0.{aml,dsl}`**：A/B 重启实测通过，已从仓库 `config.plist` 与 `EFI/OC/ACPI/` 彻底移除：
    - `ALS0` 节点已消失、`AppleSMCLMU` 不再加载（省去 `85 ms` 无用驱动挂载），`BrightnessKeys` 与 `PhxAccel` 正常，`CycleCount = 72` 无回退；亮度快捷键、控制中心滑块与息屏唤醒均正常。
    - 对照停用前后两次开机 `corebrightnessd` 日志完全一致（均报 `Found 0 useful devices: ()` / `color ALS unavailable`）；同时确认重启后亮度回 100% 属 `PhxAccel`（`PhxBacklight`）尚未读写 NVRAM `backlight-level` 的既有行为，与 `SSDT-ALS0` 无关（后续如需跨重启记忆亮度，归口 `nullarc` 侧补 `backlight-level`）。
  - [x] **[已完成核实] AC `pmset` 精简**：实机 `pmset -g custom` 已确认插电侧 `womp=0`、`powernap=0`、`proximitywake=0`、`tcpkeepalive=0`、`networkoversleep=0`（与 S4 必需项 `hibernatemode=25` / `standby=1` 一致），`en0` 无 `MAGICWAKE`，无需额外调整。
  - [ ] *(暂缓 / 按需)* **蓝牙 BLE 5.x 扩展广播（`-kgpble`）**：已离线核验 `BlueToolFixup` 2.7.6 `KGPBLE` 对 `8087:0032`（AX210）与 `25G342` `bluetoothd` 7/7 补丁唯一命中且与 `IntelBTPatcher` 2.5.3 零冲突；因手边无 Apple 设备（且后续计划使用的小米互联服务主要走标准局域网 Wi-Fi + 常规 BLE，无需实验性 `bluetoothd` 补丁），暂不启用，保留按需单测路径。
  - [x] **[中 ROI / 已完成] 键盘 `Fn+K` 硬件三档性能切换恢复 + 原厂 BIOS `SVRP` 越界 Bug 修复（2026-12-31 重启实测通过）**：
    - 新增 `EFI/OC/ACPI/SSDT-FN-KEYS.{dsl,aml}`（`577 B`，OEM Revision `0x00001001`，`iasl` 0 错 0 警 + `acpiexec -es` 28 张原厂表 Darwin / 非 Darwin 双分支仿真验证通过），并在 `config.plist` 新增两条唯一 DSDT 改名（`Count=1`、`TableSignature=DSDT`，`ocvalidate` 0 错）：
      1. `_Q24 → XQ24`（`5F 51 32 34 00 → 58 51 32 34 00`）：Darwin 下 `_Q24` 同步补调 `WMID.EV20()` 轮换 `EC0.STNM` 后执行 `HPTC(STNM)` 下发 AMD Phoenix SMU 功耗墙，非 Darwin 原样委托 `XQ24()`。
      2. `SVRP → XVRP`（`53 56 52 50 0B A0 → 58 56 52 50 0B A0`，避开 15 处调用点）：修复原厂 BIOS `EC0.SVRP` 将 17 字节载荷（3 条 5 B 记录 + 2 B 头）的 `SSZE` 误设为 `0x12` 导致 `\_SB.A032` 第 4 轮越界报错的固件缺陷（Darwin 下改为与 `SAPL` 一致的 `Buffer (0x11){}` + `SSZE = 0x11`，非 Darwin 原样委托 `XVRP()`）。
    - **实机验证结果（原装 100W USB-PD 适配器 + `PhxAMDFB` `1600×1000@120Hz`）**：
      - `Fn+K` 实测完整循环三档 `pmtable` 功耗墙：**均衡（`STNM=1`）`49.5W / 60.0W / 50.0W`** → **极速（`STNM=3`）`63.5W / 65.0W / 54.0W`（整机实跑 `54.24W`）** → **静谧（`STNM=2`）`15.0W / 35.0W / 30.0W`**。*（注：原厂 `HPTC` 仅在 `ADPW ≥ 100W` 或电池态解锁三档；实测部分 120W 手机充因标准 USB-PD 仅握手 ≤65W，硬件 EC 会按原厂保护逻辑落入 `HAC3` 40W/60W 固定档。）*
      - 新版 `FNKEYS (00001001)` 与 `BATTBIX (00001000)` 正常同载，两次重启验收自开机起内核 `AppleACPIPlatform` 的 **`AE_AML_BUFFER_LIMIT` 报错彻底清零（`0` 条）**；F1–F5 / F10 / `Fn+Esc` 与 `AppleSmartBattery` 均无回退。
      - *(其余 F6–F9 / F11 / F12 键位映射按需留待后续用 `Notify(KBC0, 0x03xx/0x04xx)` 扩展。)*
  - [x] **[中 ROI / 归口 `Tools/power/`，2027-01-01 实机写入验收通过] CPU `CPB` / `STAPM` 控温扩展**：
    - 在 `Tools/power/amd-cpu-pm.c` 接入 `cpb [0|1]`（sel 11 16 B `structureOutput` 读 / sel 12 全核 `MSR 0xC0010015[25]` 写 + 读回校验）、`stapm [5000..65000|--nowait]`（sel 62/36 + PM Table `0x004C0007` 实读 / sel 41 移动 APU RSMU `0x31/0x32/0x33` 写 + 读回校验，硬围栏 `5..65 W`）、并在 `status` 末尾追加 `cpb_on`/`cpb_supported`/`stapm_set_mw`（`clang -O2 -Wall -Wextra -Werror` 0 警，18 组非法参数与非 root `0xe00002c1` 门控通过）。
    - 在 `Tools/power/battery-saver-agent.sh` 与 `Tools/power/tune-macos-power.sh` 接入默认 opt-in（`cpu_cpb=0` / `cpu_stapm=0`，零回归且不覆写 `Fn+K`）的分档控温管理（`bat_cpb`/`dark_cpb`/`ac_cpb` 与 `bat_stapm_mw`/`dark_stapm_mw`/`ac_stapm_mw`；降限前若处于 `Fn+K` 静谧档 `<=20 W` 保留 `stapm_lim_mw` 绝不抬高，均衡/极速档则采集不随 STT 漂移的 `fast_lim_mw`；同值切换去重、支持插电安静封顶、S4 唤醒自动清缓存；通过全部状态机单测），并在 `Tools/power/bisect-power-knobs.sh` 新增 `cpb_off` 与 `stapm_15w` 隔离阶段。
    - **实机验证结果（`~/Documents/bisect-power-knobs-20270101-110947.log`，AC 态、`PhxBringup` b44、`3/3 PASS`）**：
      - 手动 `cpb 0/1` 与 `stapm 15000` 写入/读回/还原全通；隔离 bisect：`baseline` `44.14 W / 58.5°C` → `cpb_off` `43.87 W`（前次重载 `52.34 W → 45.11 W` `-7.23 W`，`cpb_on=0` 核验通过）→ **`stapm_15w` 封装精准钉死 `15.00 W`（`-29.14 W` / 前次 `-37.34 W`）、`51.3°C`（`-7.2°C`）**，SMU 自动将全开 780M + 7840HS 压入 15 W 功耗包络；0 崩溃、0 `phx_hang_kills`、`WindowServer` 存活。
      - **真机细节实证**：Phoenix PM Table `0x000`（`stapm_lim_mw`）受 STAPM 时间常数与 STT 皮肤温度缓慢调制，而 `0x008`（`fast_lim_mw`）与 `0x010`（`slow_lim_mw`）瞬时生效；还原后 `driver_set_mw = fast_lim_mw = 54789 mW`（0 mW 漂移）、`cpb_on = 1`、`cc6_on = 1`、`tctl = 42.5°C`。
  - [ ] *(暂缓 / 低 ROI)* 真实 PD 适配器瓦数 / 电池温度（需魔改 `SMCBatteryManager`）与风扇 RPM 监控（需自写 `WMID.WMAA` → VirtualSMC 插件）。
