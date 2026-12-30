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
  - [ ] **路线 A（继续禁用，纯省电）**：删掉 `SSDT-PCI-PM.dsl` 中 `GPP7.DEV0` 和 `GP17.MP2C` 的 `_STA=0`（只保留 `_DSM (#disabled)`），用 `iasl` 重编译 `SSDT-PCI-PM.aml`；同时测试在 `config.plist` 为 `PciRoot(0x1)/Pci(0x2,0x3)` 及下属 `Pci(0x0,0x0)` 注入 `pci-aspm-default = <02000000>`（或排查 ACPI `_PS3` / D3hot）。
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
  - [ ] （单独隔离测试）另行测试 `Kernel → Quirks → LapicKernelPanic = False`（保留回退 U 盘）。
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

### 9. PCIe ASPM L1.2 深度验证 & 合盖 S4 休眠（Hibernation）
- **实机现状**：
  - `GPP6`/AX210 和 `GPP8`/KIOXIA BG5 均已生效 `pci-aspm-default = 2` (L1)，且两端都具备 `L1PMSubstatesCapability`，但尚未验证 L1.2 是否真正激活。
  - 当前 `pmset` 禁用系统睡眠（`sleep = 0`），`Misc → Boot → HibernateMode = None`，合盖仅息屏。
- **待办**：
  - [ ] 验证 `GPP6`/`WLAN`、`GPP8`/`NVMe`（以及处理后的 `GPP7`）的 L1.2 驻留情况与功耗变化。
  - [ ] 待 `nullarc` 侧完成唤醒/恢复支持后，测试 OpenCore **S4 休眠**（`HibernateMode = Auto` + `hibernatemode = 25`）。

### 10. 蓝牙 Continuity、电池循环次数、传感器与键盘快捷键
- **待办**：
  - [ ] **蓝牙 Continuity**：将 `Kernel → Quirks → ExtendBTFeatureFlags` 改为 `True`，测试 Handoff / 通用剪贴板等特性（以及按需精简 AC 模式下的 `womp` / `powernap` / `proximitywake` 减少 `en0 MAGICWAKE` 持有）。
  - [ ] **电池循环次数 (`CycleCount = 0`)**：核对 DSDT `BATT._BIX` 与小米 EC 偏移，评估是否补齐循环次数和真实 PD 适配器功率（当前固定 `60W`）。
  - [ ] **假光感 `SSDT-ALS0.aml`**：确认 `PhxAMDFB` 亮度记忆是否依赖它；若不依赖且无需假光感，测试关闭以省去 `AppleSMCLMU`（`87 ms` 启动开销）。
  - [ ] **CPU 温控与风扇监控**：评估 `AMDRyzenCPUPowerManagement` 的 `CPB` / `PPT/STAPM` 限功耗控温（与 `Tools/power/POWER-OPTIMIZATION-TODO.md` Track 3 对齐），并调研 `EC0` 寄存器读取风扇转速的可行性。
  - [ ] **键盘 Fn 定制键位**：若小米专属 Fn 键（麦克风静音、触控板开关、截屏、性能模式等）未生效，开启 `VoodooPS2Keyboard` 的 `LogScanCodes` 抓码后配置 `Custom PS2/ADB Map`。
