# Power Optimization Toolkit for Redmi Book Pro 15 2023 (Ryzen 7 7840HS + nullarc)

借鉴 `UniXNU-xiaomipad8pro` 在非苹果移动硬件上运行 macOS Tahoe 的功耗治理架构，这套工具把**可立即在 macOS 用户态落地、完全可回滚、零轮询唤醒**的优化打包在一起，配合 OpenCore `config.plist` 的电源与调试清理项使用。

## 已对 `EFI/OC/config.plist` 做的改动

1. **重新启用 `ECEnabler.kext`（并调整加载顺序到 `SMCBatteryManager.kext` 之前）**
   * 之前排障启动卡顿时关闭了它（后来确认真正根因是 AMD xHCI 中断，已由 `XHCILagFix.kext` 解决）。
   * 确保 `SMCBatteryManager` 能完整读取 EC 的 16-bit 电池字段，让 macOS `powerd` / `dasd` 准确识别 **Battery Power**（否则系统误以为一直插电，后台任务永不节电推迟）。
2. **去除运行期调试日志开销（保留 `phxdebug=1`）**
   * `boot-args` 移除了 `msgbuf=1048576`、`debug=0x100`、`keepsyms=1`、`-v` 与重复的 `revpatch=`（保留在 NVRAM `4D1FDA02:revpatch`），当前为：`ipc_control_port_options=0 amfi=0x80 amfi_get_out_of_my_way=0x1 -amfipassbeta phxdebug=1 -itlwmhe -itlwmbf shdaid=21 hbfx-ahbm=65`。
   * **注意**：`phxdebug=1` **不可移除**——`PhxBringup.kext` 将所有 `phxctl`/`mesboot`/`bringup5.sh` GPU 启动、S4 固件快照与 SMU 调频接口都门控在 `phxdebug=1` 下，移除会导致 GPU 初始化失败（`0xe00002c7`）并触发 `phxboot.sh` 回退至固件帧缓冲。
   * `Misc -> Debug -> AppleDebug = false`、`Target = 0`（OpenCore 1.0.8 `RELEASE`，关闭写盘日志）。
3. **ACPI 清理未驱动/空载 PCIe 端点 (`SSDT-PCI-PM.aml`) 与合盖 S4 休眠底座**
   * 经本机 28 张 OEM ACPI 表与实机 `IOACPIPlane` 逐项审计，`EFI/OC/ACPI/SSDT-PCI-PM.aml` 仅在 `_OSI("Darwin")` + Apple `_DSM` UUID 校验下屏蔽 4 个无驱动或空载 PCIe 端点（`GP17.MP2C`、`GP19.XHC4`、`GP17.HDAU`、`GP17.ACP`；`GPP7.DEV0` 已恢复给 `RealtekCardReader` 0.9.8，`GP17.XHC1` 已配合 `XHCILagFix` 0.2.0 恢复内置摄像头）。
   * 配合 `HibernationFixup.kext` 1.5.4（`hbfx-ahbm=65`）、1 字节 `AppleACPIPlatform` `_S4` 补丁、`PhxBringup` build 44 内核 GPU 冷重建与 `PhxAccel` 120 Hz 面板恢复，默认支持真硬件 **ACPI S4 休眠**（电池态唤醒 `~2.4 s`）。
   * `GPP6/WLAN`（Intel AX210）已在 `DeviceProperties` 开启 `CLKREQ#` + LTR + 8 B **ASPM L1.2**（统一 `T_PON=150µs`）；`GPP8/NVME` 保持 ASPM L1。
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
* **`pmset -b` 电池档与 S4 休眠优化**：开启原生低电量模式（`lowpowermode 1`）与真硬件 ACPI S4 休眠（`hibernatemode 25 standby 1 autopoweroff 0`），关闭电池下 `powernap`、`tcpkeepalive`、`proximitywake`、`ttyskeepawake`、`womp`，3 分钟息屏 + 降低亮度。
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

## 下一阶段：驱动与硬件级深省电路线（详见 `NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md`）

前述 EFI、ACPI（`SSDT-PCI-PM` / `SSDT-BATT-BIX` / `SSDT-FN-KEYS`）、真硬件 S4 休眠（`PhxBringup` b44 + `HibernationFixup` 1.5.4）、`VoodooGPIO` 1.2.0 触控板 0 Hz 原生 GPIO 中断、`XHCILagFix` 0.2.0 0 Hz USB 等时传输、`SimpleHDA` 1.0.3、`GPP6/WLAN` ASPM L1.2、SDMA0 空闲降频（`800 MHz / 0.70 V`）及 `PhxDRR` 电池 60 Hz 封顶已将拔电轻载静置压至 **`-7.61 ~ -8.07 W`**；剩余可深挖的高收益方向如下：

1. **排查 `nullarc` B-73 GFXOFF 导致 CPU Core 0/1 C0 升高问题**
   * `PhxBringup` 已实现引用计数 GFXOFF，且修好 SDMA0 后硬件 GFXOFF 可达 `0.06 V` / `~92%` 驻留（GPU 省 `0.47 W`），但实测会令 CPU Core 0/1 硬件 C0 从 `~9%` 升至 `~90%`（CC6 跌至 `86.9%`），故当前默认 `gpu_gfxoff=0`；定位根因后可释放纯待机净收益。
2. **暗屏 DCN 3.1.4 停止内存取数与链路深省电（Phase 2）**
   * 当前息屏（48 Hz DRR + 2 Hz VBL）下 DCN 仍以 `1.23 GB/s` 扫描内存，片外功耗约 `~3.38 W`；按 `NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md` Stage 1→3 推进暗屏黑帧停扫与 eDP 快速唤醒。
3. **电池/插电 CPU CPB 睿频控制与 SMU 功耗墙（`AMDRyzenCPUPowerManagement` 3.52.1，已落地实测通过）**
   * `redmibook-amd-cpu-pm` 已内置 `pmtable`（`0x004C0007` 分域遥测）、`cpb [0|1]` 与 `stapm [5000..65000|--nowait]`，并在 `battery-saver-agent` 中提供默认 opt-in 配置（`cpu_cpb=0`/`cpu_stapm=0`）与 S4 唤醒自动重同步。
4. **`GPP8/NVME`（KIOXIA BG5 启动盘）PCIe ASPM L1.2 分步验证**
   * `GPP6/WLAN` L1.2 已稳定转正；待日常 S4 跑稳后，可通过 `Tools/power/sync-esp-pcie-pm.sh --nvme-step1` → `--nvme-step2` 谨慎分步测试启动盘 `CLKREQ#` + LTR + ASPM L1.2；只撤回 NVMe 用 `--nvme-rollback`（`--rollback` 会连 WLAN 一起撤回）。
