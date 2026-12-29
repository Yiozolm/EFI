# Power Optimization Toolkit for Redmi Book Pro 15 2023 (Ryzen 7 7840HS + nullarc)

借鉴 `UniXNU-xiaomipad8pro` 在非苹果移动硬件上运行 macOS Tahoe 的功耗治理架构，这套工具把**可立即在 macOS 用户态落地、完全可回滚、零轮询唤醒**的优化打包在一起，配合 OpenCore `config.plist` 的电源与调试清理项使用。

## 已对 `EFI/OC/config.plist` 做的改动

1. **重新启用 `ECEnabler.kext`（并调整加载顺序到 `SMCBatteryManager.kext` 之前）**
   * 之前排障启动卡顿时关闭了它（后来确认真正根因是 AMD xHCI 中断，已由 `XHCILagFix.kext` 解决）。
   * 确保 `SMCBatteryManager` 能完整读取 EC 的 16-bit 电池字段，让 macOS `powerd` / `dasd` 准确识别 **Battery Power**（否则系统误以为一直插电，后台任务永不节电推迟）。
2. **去除运行期调试日志开销**
   * `boot-args` 移除了 `phxdebug=1`、`msgbuf=1048576`、`debug=0x100`、`keepsyms=1`、`-v`，保留 `revpatch=cpuname,sbvmm ipc_control_port_options=0 amfi=0x80 amfi_get_out_of_my_way=0x1 -amfipassbeta`。
   * `Misc -> Debug -> AppleDebug = false`、`Target = 0`（关闭 OpenCore 写盘日志）。

> **提示**：更新 ESP 前务必保留一份可启动的旧 EFI 在 U 盘上。如更新后需排查启动问题，只需临时在 `boot-args` 加回 `-v keepsyms=1 debug=0x100 phxdebug=1`。

## 使用顺序（先测基线，再套优化，最后做 A/B 对比）

把最新 `EFI/` 同步到 ESP（记得保留你自己的 SMBIOS）并重启进入 macOS 后：

### 1. 拔掉电源，静置 1–2 分钟，抓优化前基线
```bash
sudo bash Tools/power/power-audit.sh
```
报告会自动保存在 `~/Documents/power-audit-<时间>.log`，包含：
* 实时电池电压/电流/瓦数（`W`）以及 `ExternalConnected` 异常预警
* 是否仍在使用 4K 动态航拍壁纸（无 VCN 硬解时的 CPU 软解大户）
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
* **安装事件驱动、零轮询守护进程 `com.redmibook.battery-saver`**（`battery-saver-agent.sh` + `panel-rate.c`）：
  * 通过 `notifyutil -w` 监听电源切换与低电量模式（防抖 30s，插电秒恢复）；
  * 拔电 / 低电量模式自动将内建屏幕刷新率从 120 Hz 降到 **60 Hz**（显示扫描内存带宽直接砍半）；
  * 将 `photoanalysisd`、`mediaanalysisd`、`mds_stores`、`mdworker_shared`、`backupd`、`bird`、`cloudd` 等后台进程放入 Darwin Background 档位（`taskpolicy -b`，不卡死 XPC 客户端），插电自动恢复；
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

## 下一阶段：驱动与硬件级深省电路线（需在 `Yiozolm/nullarc` 与 DSDT 上跟进）

用户态与 EFI 清理通常可砍掉 2–6 W 的无效消耗并消除后台空转；要让 7840HS + 780M 接近 Windows 续航，还需解决以下硬件层根因：

1. **`PhxBringup.kext` / `nullarc` 补齐 AMD GFXOFF + SMU 功耗墙**（最大收益，预计再省 4–10 W）
   * `PhxBringup` 已具备 `PhxBringup::smuMessage` 与 `setPowerState`，但尚未开启 Phoenix (SMU 13.0.4 / gfx1103) 的 **GFXOFF**（对应 UniXNU Adreno 830 的 IFPC 帧间断电）和 RDNA3 时钟门控（MGCG/CGCG）。
   * 可参考 Linux `amdgpu` 的 `smu_v13_0_4_ppt.c` / `gfx_v11_0.c`，在 `bringup5.sh`/`PhxBringup` 中允许 GFXOFF，并增加通过 `notifyutil` 联动的 SMU 功耗墙（拔电/低电量限制 STAPM / Fast PPT / Slow PPT 至 12–18 W，限制 GFXCLK 上限）。
   * 在 `PhxBringup::setPowerState(0)`（息屏）中实现类似 UniXNU `PianoDarkIdle` 的息屏联动：息屏强制 GFXOFF + 停掉无任务时的 `hangTick` 轮询与 `PhxAMDFB` 空闲 VBL 定时器。
2. **触控板 `VoodooI2C` 轮询退避或修复 `VoodooGPIOAMD`**
   * 当前 `SSDT-TPD0` 走纯轮询，持续打断 CPU 深休眠（C6/PC6）。短期可借鉴 `UniXNU` 的 `PianoPollBackoff.h` 给 `VoodooI2CHID` 轮询加空闲退避（无触摸退避到 40–50 ms，息屏停扫）；长期修复 Phoenix `AMDI0030` GPIO 中断。
3. **ACPI 屏蔽未驱动的 PCIe 孤儿设备（防止卡死 Package C-states）**
   * 根据本机 DSDT 路径，为无驱动的 **Realtek RTS525A 读卡器**、暂未启用的 **Senary SN6140 HDA 音频** 以及空载的 **`XHC1`/`XHC4`** 添加 `_OSI("Darwin")` 下的 `_STA = 0` / `_PS3` 屏蔽 SSDT，避免它们卡在 D0 态拖垮整机待机功耗。
4. **若拔电后 `power-audit.sh` 仍显示 `ExternalConnected = Yes`**
   * 参考 `EFI/README.md` 为 `\_SB.ACAD` 添加对应的 `SSDT-ADP1`（修复 `_PSR` 返回值）。
