# Power Optimization Toolkit for Redmi Book Pro 15 2023 (Ryzen 7 7840HS + nullarc)

借鉴 `UniXNU-xiaomipad8pro` 在非苹果移动硬件上运行 macOS Tahoe 的功耗治理架构，这套工具把**可立即在 macOS 用户态落地、完全可回滚、零轮询唤醒**的优化打包在一起，配合 OpenCore `config.plist` 的电源与调试清理项使用。

## 已对 `EFI/OC/config.plist` 做的改动

1. **重新启用 `ECEnabler.kext`（并调整加载顺序到 `SMCBatteryManager.kext` 之前）**
   * 之前排障启动卡顿时关闭了它（后来确认真正根因是 AMD xHCI 中断，已由 `XHCILagFix.kext` 解决）。
   * 确保 `SMCBatteryManager` 能完整读取 EC 的 16-bit 电池字段，让 macOS `powerd` / `dasd` 准确识别 **Battery Power**（否则系统误以为一直插电，后台任务永不节电推迟）。
2. **去除运行期调试日志开销（保留 `phxdebug=1`）**
   * `boot-args` 移除了 `msgbuf=1048576`、`debug=0x100`、`keepsyms=1`、`-v`，保留 `revpatch=cpuname,sbvmm ipc_control_port_options=0 amfi=0x80 amfi_get_out_of_my_way=0x1 -amfipassbeta phxdebug=1`。
   * **注意**：`phxdebug=1` **不可移除**——`PhxBringup.kext` 将所有 `phxctl`/`mesboot`/`bringup5.sh` GPU 启动与 SMU 调频接口都门控在 `phxdebug=1` 下，移除会导致 GPU 初始化失败（`0xe00002c7`）并触发 `phxboot.sh` 回退至固件帧缓冲。
   * `Misc -> Debug -> AppleDebug = false`、`Target = 0`（关闭 OpenCore 写盘日志）。
3. **ACPI 清理未驱动/空载 PCIe 端点 (`SSDT-PCI-PM.aml`)**
   * 经本机 28 张 OEM ACPI 表（DSDT + SSDT-1..27）与实机 `IOACPIPlane` 逐项审计，`EFI/OC/ACPI/SSDT-PCI-PM.aml` 仅在 `_OSI("Darwin")` 下零冲突屏蔽 6 个无驱动或空载 PCIe 端点（Windows/Linux 不受影响）：
     * `\_SB.PCI0.GPP7.DEV0`（Realtek RTS525A 读卡器 `10ec:525a`）与 `\_SB.PCI0.GP17.MP2C`（AMD Sensor Fusion Hub MP2 `1022:164a`）：无 OEM `_STA`/`_DSM`，注入 `_STA = 0` + `_DSM (#disabled)`。
     * `\_SB.PCI0.GP17.XHC1`（`1022:15ba`）、`\_SB.PCI0.GP19.XHC4`（`1022:15c1`，均为 `UTBMap` 中 0 端口但原会卡在 `AppleUSBXHCIPCI` 100% ON 的 USB 控制器）、`\_SB.PCI0.GP17.HDAU`（AMD HDMI/DP 音频 `1002:1640`）与 `\_SB.PCI0.GP17.ACP`（AMD Audio CoProcessor `1022:15e2`）：因 OEM SSDT-21/22 已定义 `_STA` 且无 OEM `_DSM`，仅注入 `_DSM (#disabled)`（全部收口在 SSDT 中，无需额外写 `DeviceProperties`）。
     * `GP17.AZAL` 未在 DSDT 中定义（仅在 OEM SSDT-22 中外部引用），刻意省略以防 `AE_NOT_FOUND`。
4. **集成 AMD Zen 4 Phoenix CPU 电源管理 (`AMDRyzenCPUPowerManagement.kext` 3.52.1 + `SMCAMDProcessor.kext` 3.52.1)**
   * 来自 `DrogaBox/ryzenstatus-utils v1.98.0`（支持 macOS 26 Tahoe 与 Phoenix 19h/74h APU，启动默认保持保守 `hlt`，与 `PhxBringup` 的 GPU BAR5 SMU 邮箱完全物理隔离）。
   * 配合 `Tools/power/amd-cpu-pm.c`（`/usr/local/libexec/redmibook-amd-cpu-pm`），在桌面就绪后由 `battery-saver-agent` 自动开启 **CC6 深休眠** 与 **CPPC EPP 动态调优**。

> **提示**：更新 ESP 前务必保留一份可启动的旧 EFI 在 U 盘上。如更新后需排查启动问题，只需临时在 `boot-args` 加回 `-v keepsyms=1 debug=0x100`。

## 使用顺序（先测基线，再套优化，最后做 A/B 对比）

把最新 `EFI/` 同步到 ESP（记得保留你自己的 SMBIOS）并重启进入 macOS 后：

### 1. 拔掉电源，静置 1–2 分钟，抓优化前基线
```bash
sudo bash Tools/power/power-audit.sh
```
报告会自动保存在 `~/Documents/power-audit-<时间>.log`，包含：
* 实时电池电压/电流/瓦数（`W`）以及 `ExternalConnected` 异常预警
* 是否仍在使用 4K 动态航拍壁纸（无 VCN 硬解时的 CPU 软解大户）
* Radeon 780M SMU / GC 11.0.1 时钟门控寄存器（`0x16600`、`0xec48`、`0xee6b`）、`debug.phxfb_vbl_staged` / `debug.phx_hang_kills` 与 `AMDRyzenCPUPowerManagement` 遥测（封装功耗、Tctl、CC6、CPPC/EPP）
* `NVMeFix` APST 状态、USB 控制器功耗状态、`VoodooI2C` 轮询状态、`awdl0` 接口状态
* 唤醒大户（`top -o idlew`）、CPU 大户、`powermetrics` 功耗与中断分布
* 最近 3 分钟 `launchd` 崩溃/10 秒重启风暴扫描

### 2. 预览并一键应用 macOS 节电优化
```bash
# 先 dry-run 预览
sudo bash Tools/power/tune-macos-power.sh --dry-run

# 正式应用（全部修改均自动保存回滚凭证到 /private/var/db/redmibook-power/receipt/）
sudo bash Tools/power/tune-macos-power.sh --apply
```
这会自动完成：
* **`pmset -b` 电池档优化**：开启原生低电量模式（`lowpowermode 1`），关闭电池下 `powernap`、`tcpkeepalive`、`proximitywake`、`ttyskeepawake`、`womp`、`standby`、`autopoweroff`、`hibernatemode`，3 分钟息屏 + 降低亮度。
* **静态 3200×2000 壁纸**（`still-wallpaper.sh`）：将登录界面与桌面壁纸替换为静态 `DefaultDesktop.heic`，停止 4K Aerial 视频的 CPU 软解。
* **静默遥测、OTA 自动下载与 Siri 后台**（保留 XProtect 安全更新）。
* **安装事件驱动、零轮询守护进程 `com.redmibook.battery-saver`**（`battery-saver-agent.sh` + `panel-rate.c` + `amd-cpu-pm.c`）：
  * 通过 `notifyutil -w` 监听电源切换、低电量模式与熄屏/亮屏事件（`com.apple.iokit.hid.displayStatus`），插电或亮屏 **0 秒即时恢复**；
  * **GC 11.0.1 MGCG + FGCG 硬件时钟门控**（`gpu_cg=1`）：经 RLC Safe Mode 清除 `0xec48` 掩码 `0x0726`（`0x000607ff -> 0x000600d9`），实测不降频即省约 **15.5 W / -10.5 °C**，Metal 3 计算零性能损耗；
  * **SMU 13.0.4 三时钟协同降压**（`gpu_smu=1`、`dark_smu=1`）：拔电/低电量自动压低共享供电轨 `GFX<=800 / FCLK<=800 / SOC<=400 MHz`，熄屏进一步进入深待机 `800/400/400 MHz`（实测叠加降幅 **18–25 W / -14~16.5 °C**），亮屏/插电秒恢复 `2700/1600/1200 MHz`；
  * **非分阶段 VBL 定时器**（`vbl_unstaged=1`）：节电/熄屏态切换 `debug.phxfb_vbl_staged=0`，减少约 140 次/秒 TMR 中断；
  * **AMD Zen 4 CC6 深休眠 + CPPC EPP 联动**（`cpu_cc6=1`、`cpu_epp=1`）：当检测到 `AMDRyzenCPUPowerManagement.kext` 已加载时，自动开启 CC6 并在拔电/熄屏切换 `EPP=240/255`、插电恢复 `EPP=0`；未加载时自动静默跳过；
  * 拔电 / 低电量模式将 `photoanalysisd`、`mediaanalysisd`、`mds_stores`、`mdworker_shared`、`backupd`、`bird`、`cloudd` 等后台进程放入 Darwin Background 档位（`taskpolicy -b`），并在多刷新率面板下自动降频；
  * 仅在登录窗口无人登录时监控 `audiomxd` 是否空转（≥40% CPU 连续 3 次则暂挂，登录后秒恢复）。

### 3. 可选进阶项与实时控制
* **如果 `power-audit.sh` 发现 `fairplayd` / `lskdd` / `prngseedd` / `AppSSODaemon` 在每 10 秒重启**：
  ```bash
  sudo bash Tools/power/tune-macos-power.sh --apply --quiet-respawn
  ```
* **如果 `awdl0` 导致 `AirportItlwm` 高频唤醒**：编辑 `/private/var/db/redmibook-power/conf`，将 `awdl=0` 改为 `awdl=1`。
* **随时查看状态 / 紧急总开关 / 完整回滚**：
  ```bash
  sudo /usr/local/libexec/redmibook-battery-saver --status
  sudo touch /private/var/db/redmibook-power/off     # 立即恢复全部状态并暂停守护进程
  sudo bash Tools/power/tune-macos-power.sh --rollback # 一键还原全部修改
  ```

---

## 下一阶段：驱动与硬件级深省电路线（需在 `Yiozolm/nullarc` 与外设驱动上跟进）

前述 EFI、ACPI（`SSDT-PCI-PM`）、AMD CPU CC6/EPP 以及用户态 `phxctl` GC 11.0.1 MGCG+FGCG 时钟门控与 SMU 三时钟降压已经覆盖了最大的一波功耗；要进一步向 Windows 续航靠拢，剩余的高收益方向如下：

1. **`PhxBringup.kext` / `nullarc` 补齐真正的 AMD Phoenix GFXOFF 与息屏联动**
   * 目前已通过 `phxctl` 打开了 GC 11.0.1 MGCG+FGCG **时钟门控**和 SMU 13.0.4 三时钟降压；但真正能让 GFX 供电轨在帧间/息屏时断电归零的 **GFXOFF**（对应 UniXNU Adreno 830 的 IFPC 帧间断电）仍需在 `PhxBringup` / `nullarc` 驱动层（参考 Linux `amdgpu` `smu_v13_0_4_ppt.c` / `gfx_v11_0.c`）安全接入并做好 MMIO 访问保护。
   * 在 `PhxBringup::setPowerState(0)`（息屏）中实现类似 UniXNU `PianoDarkIdle` 的内核态息屏联动：息屏强制 GFXOFF + 停掉无任务时的 `hangTick` 轮询与 `PhxAMDFB` 空闲 VBL 定时器。
2. **电池/插电 CPU CPB 睿频控制与 SMU 功耗墙（`AMDRyzenCPUPowerManagement` 3.52.1，已落地实测通过）**
   * `redmibook-amd-cpu-pm` 已内置 `cpb [0|1]`（sel 11/12，`MSR 0xC0010015[25]` 睿频开关）与 `stapm [5000..65000|--nowait]`（sel 41 Phoenix RSMU `0x31/0x32/0x33` 功耗墙 + PM Table `0x004C0007` 实读），并在 `battery-saver-agent` 中提供默认 opt-in 配置（`cpu_cpb=0`/`cpu_stapm=0`，可按需在 `/private/var/db/redmibook-power/conf` 开启分档或插电静音封顶）。
3. **触控板 `VoodooI2C` 轮询退避或修复 `VoodooGPIOAMD`**
   * 当前 `SSDT-TPD0` 走纯轮询，持续打断已开启的 AMD CC6 深休眠。短期可借鉴 `UniXNU` 的 `PianoPollBackoff.h` 给 `VoodooI2CHID` 轮询加空闲退避（无触摸退避到 40–50 ms，息屏停扫）；长期修复 Phoenix `AMDI0030` GPIO 中断。
4. **外设 PCIe D3hot / ASPM 核查与 `ACAD._PSR`**
   * 核查被 `SSDT-PCI-PM` 屏蔽的外部 PCIe 端点（尤其是 `GPP7.DEV0` Realtek RTS525A 读卡器）与暂未启用驱动的 `00:08.1/00:00.6`（Senary SN6140 HDA）是否停留在 D0/非 ASPM 状态从而阻碍更深 Package C-state。
   * 若拔电后 `power-audit.sh` 仍显示 `ExternalConnected = Yes`，参考 `EFI/README.md` 为 `\_SB.ACAD` 添加对应的 `SSDT-ADP1`（修复 `_PSR` 返回值）。
