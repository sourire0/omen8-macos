# 2026-11-29 变更与双烤验证记录（待审稿）

> 状态：本文件、源码同步和数据附件仅在本地仓库准备，尚未提交或推送到 GitHub。请先审阅；1401 EFI 的静态配置已校验，但修改后的实际启动效果尚待从 1401 启动后确认。

## 本次变更范围

| 子系统 | 变更后的版本/状态 | 验证状态 |
| --- | --- | --- |
| 1401 OpenCore EFI 调试输出 | `Misc → Debug` 已关闭日志目标与 Apple 调试/崩溃日志；启动参数删除独立 `-v`、`debug=0x100` 和 `keepsyms=1`。保留触控板所需 `-vi2c-force-polling` 及其他功能参数。 | OpenCore 1.0.9 `ocvalidate` 和 `plutil` 均通过；尚未重启从 1401 实际启动验证。原配置备份留在 U 盘 `EFI/OC` 目录，仓库不包含带 SMBIOS 的完整实机配置。 |
| OMEN MUX 应用和固件驱动 | 应用 0.3.6（build 11），`OmenMuxProbe.kext` 0.1.10。 | 档位切换、固件读回及不同性能策略的运行态测试通过；当前 MUX 模式为独显直连。 |
| P/E 核频率策略驱动 | `OmenHwpProbe` / HybridPM 0.1.7，运行态已加载。 | 运行时 `debug.omen_hwp.autonomous=1`；P 核自动选频路径已做 A/B 对照。 |
| 双烤 | `stress-ng` 16 个 CPU worker + 两个 Metal GPU worker（RTX 3060），CPU `int64` 方法，最大风扇。 | 7200 个遥测采样轮完成；实际墙钟 7802 秒（约 2 小时 10 分钟）。未触发温度停测条件，也未检测到新增 panic/GPU/WindowServer 崩溃报告。 |

## OMEN MUX 与系统性能策略

### 档位、频率策略与持久化

- **性能**：OMEN 固件性能档 + P 核 HWP 自动选频。自动续档只在接通 AC 且温度读数有效时运行；每 90 秒重新提交一次固件性能请求，避免其回退。
- **温度门槛**：当前 OMEN MUX 续档策略是：CPU 温度 **连续 ≥98°C 达 15 秒**后暂停续档；温度 **低于 98°C** 后恢复，计时也清零；若温度采样中断超过约 3 秒，连续计时重新开始。这个 98°C 策略与本次压力测试“CPU ≥100°C 连续 30 秒才停测”的独立保护条件不是同一项设置。
- **平衡与低温**：关闭 HWP P 核自动选频，让 macOS/XCPM 使用系统选频；相应固件档位按所选项设定。
- **保存当前档位**：确认固件写入并读回后，将最后确认档位保存到 `local.omen.Mux` 用户偏好。`local.omen.ProfileService` LaunchAgent 在用户登录时启动无界面恢复服务，使档位不依赖 MUX 窗口是否打开。
- **不自动打开主窗口**：OMEN MUX 图形应用未设为登录启动项。后台恢复服务是单独的无界面 LaunchAgent；它在登录时恢复档位，不显示 MUX 窗口。机器当前保存的档位是性能。
- **无需重复输管理员密码**：图形界面通过应用内 `omen-profile-service` helper 操作；HWP 开关采用非交互 `sudo -n`。系统授权文件仅允许 `sysctl -w debug.omen_hwp.autonomous=0` 和 `=1` 两个固定操作（`NOSETENV`），不把系统授权规则或账户名放入仓库。部署时必须维持精确命令白名单，不能改成通配的全命令免密授权。
- **MuxProbe 固件写入守卫**：0.1.10 增加对 Intel Alder Lake Host Bridge 与 HP 子系统 `103C:8A13` 的识别校验；仅在匹配该平台时发出游戏/性能档位固件请求，并记录固件返回码。其他机型默认不能据此直接复用写操作。

### 当天的 P 核自动选频对照

A1（系统选频）—B（自动选频）—A2（系统选频）短时交替测试中，RAPL 封装功耗均值分别为 44.859 W、45.015 W、45.067 W；B 阶段的吞吐比 A1/A2 均值约高 **6.8%**，能效约高 **6.68%**。P 核忙碌采样中位数：系统选频 A1/A2 为 3.299/3.334 GHz，自动选频 B 为 3.135 GHz；E 核约为 2.546 GHz（系统）与 2.449 GHz（自动）。因此吞吐提升与所采样的 P 核频率中位数并不一致；每阶段仅 10–15 秒，需把结果视为方向性微基准并继续复测，不能当成普遍加速承诺。

额外的 180 秒性能档持续负载中，固件持续确认性能档请求，CPU 封装功耗峰值 70.425 W；后段功耗约 61.3 W，MSR 状态出现 `EDP_OTHER`。这与本次双烤的高负载结果分开记录，不用平台标称功率替代实测功耗。

### 98°C 续档规则更新与 2 分钟 CPU 复测

OMEN MUX 0.3.6（build 11）把性能档续档暂停条件更新为 **CPU 温度连续 ≥98°C 达 15 秒**。任何有效温度读数低于 98°C 时，暂停状态立即解除、连续计时清零并恢复续档；温度采样中断超过约 3 秒时会重置“连续达到阈值”的计时。此处低温恢复行为保留。该次复测温度未达到 98°C，因此代码路径已部署，但无法在本次低温测试中实热触发并验证暂停/恢复。

随后以性能档、P 核自动选频、交流供电及最大风扇，运行 `fma_probe` 16 线程 120 秒。CPU 温度由 55°C 升至峰值 83°C，结束时 80°C；未触及 98°C 续档暂停条件，也未触及压力测试的 100°C/30 秒停止条件。RAPL 封装功耗按测试窗口加权均值 **79.19 W**、峰值 **82.69 W**。P 核有效频率样本均值/峰值为 **4.209/4.213 GHz**，E 核为 **3.050/3.104 GHz**。`MAX_TURBO` 出现在 596 个样本中的 595 个；未见 `THERMAL`、`PROCHOT` 等状态标记。PL1/PL2 的 MSR 与 MMIO 配置均为 115 W，属于限值寄存器，不是实测封装功耗。任务满 120.1 秒完成；测试前风扇为自动，测试后已恢复自动。

这轮数据说明在指定 16 线程负载下，CPU 未达到之前某些更高读数；它并不能单独判定平台固件限功耗，且受具体负载、温度、实时风扇状态与采样定义影响。该次运行不等同于 2 小时 CPU/GPU 双烤，也未采集 GPU 功耗。原始数据见 [CPU 功耗](../results/2026-11-29-cpu-single-120s/cpu-power.csv.gz)、[P/E 核频率](../results/2026-11-29-cpu-single-120s/cpu-frequency.csv.gz)、[温度/风扇](../results/2026-11-29-cpu-single-120s/temperature-fans.csv) 和 [测试摘要](../results/2026-11-29-cpu-single-120s/test-summary.md)。

## 2 小时 CPU + GPU 双烤

### 负载和停测规则

- CPU：`stress-ng --cpu 16 --cpu-load 100 --cpu-method int64`，16 个 worker。
- GPU：两个 Metal 压力进程明确选用 NVIDIA GeForce RTX 3060 Laptop GPU。测试期间 GPU 平均利用率约 91%。按用户要求不读取/报告 GPU 瓦数。
- 风扇：测试时切到最大风扇；正常结束后恢复自动。结束时 `OmenFanMaxState=0`。
- 停测条件：仅当 CPU 封装温度 **连续 ≥100°C 达 30 秒** 时停止；其他情况持续测试。GPU 温度不作为停测条件。
- 测试持续约 7802 秒，超过 7200 秒；监控每轮传感器读取耗时使墙钟测试时间长于 2 小时。`stress-ng` 报告 16/16 CPU worker 通过、失败 0、指标可信度问题 0。

### 汇总结果

| 指标 | 全程结果 |
| --- | ---: |
| CPU 封装温度 | 均值 96.63°C；最高 100°C；最高连续达到/超过 100°C 为 1.1 秒 |
| CPU 封装功耗 | 均值 80.27 W；峰值 83.22 W |
| P 核平均频率 | 4.178 GHz；采样峰值 4.214 GHz |
| E 核平均频率 | 3.109 GHz；采样峰值 3.110 GHz |
| GPU 温度 | 均值 65.92°C；最高 67°C |
| GPU 利用率 | 均值 91.06%；峰值 99% |
| PL1 / PL2 寄存器 | MSR 与 MMIO 读数均为 115 W；这表示配置限值，不表示实际封装功耗达到 115 W |
| RAPL 热状态 | `THERMAL` 状态标志出现在约 72.68% 功耗样本中；长时间 CPU 热负载下散热/热限制仍值得关注 |
| 新增崩溃报告 | 测试时段未发现新 `.panic`、GPU 或 WindowServer `.ips` 报告 |

遥测记录的最高温度虽触及 100°C，但最长连续时间仅 1.1 秒，符合 30 秒规则，因此未因温度而停测。测试期间没有复现崩溃。此结论表示机器通过了这次指定负载与时长的稳定性验证，不构成对所有场景绝对稳定的保证。

结束阶段功耗/频率采样器先按自身采样时长正常退出（返回码 0），监督脚本又将其拉起以覆盖遥测实际运行时间；事件记录没有 CPU/GPU 压力 worker 异常退出。公开 CSV 已将墙钟时间改成从零开始的相对秒数，并清除自动重启时重复写入的表头，不包含本机绝对路径或账户名。

### 可复核数据

- [温度、风扇、GPU 利用率遥测](../results/2026-11-29-dual-soak/telemetry.csv.gz)
- [CPU 封装功耗与 RAPL/限速寄存器](../results/2026-11-29-dual-soak/cpu-power.csv.gz)
- [逐逻辑 CPU P/E 核频率采样](../results/2026-11-29-dual-soak/cpu-frequency.csv.gz)
- 本地测试使用的采集脚本：`work/stability-dual/stressng_metal_soak.py` 与 `read_hwp_soak.py`。完整工作目录包含个人本机路径和非必要构建产物，未整体复制进公开仓库。现有 GitHub release 附件仍是历史版 v0.1.1；本地待审更新尚未构建新 release 包，也未覆盖该附件。

## Cinebench 2026 Single Core 项目状态

截图中 Cinebench 2026 的 `CPU (Single Core)` 灰色、`CPU (Single Thread)` 可启动。Maxon 将前者定义为单颗支持 SMT 的物理核心同时使用两个逻辑线程以观察 SMT 提升；后者是单一执行线程测试。Maxon 2026.0.0 更新说明记载该 SMT 单核测量选项先加入 Windows 版；因此在当前 macOS 26.7.3 版上禁用更符合平台功能限制，不代表 i5-12500H 缺少 HT 或 EFI 有故障。此机的传统单线程指标使用 `CPU (Single Thread)`；若要测 Cinebench 的 SMT 单核项目，应使用 Windows 版。 [Maxon 测量方法](https://www.maxon.net/zh/how-we-measure-in-cinebench) · [2026.0.0 更新说明](https://support.maxon.net/hc/en-us/articles/30533288167836-Cinebench-2026-0-0-December-29-2025)

## 1401 EFI 日志设置

本次只修改 `EFI/OC/config.plist` 的调试/启动输出相关字段：

- `Misc → Debug → AppleDebug=false`、`ApplePanic=false`、`DisplayLevel=0`、`LogModules=""`、`Target=0`。
- 启动参数删除独立 `-v`、`debug=0x100`、`keepsyms=1`。
- 保留 `-vi2c-force-polling`（VoodooI2C 触控板强制轮询参数）以及其余显卡、I2C、音频等参数。
- 1.0.9 `ocvalidate` 与 macOS `plutil -lint` 验证通过；本记录写作时仍未收到从 1401 启动后的确认，所以尚未验证开机跑码是否消失或系统能否正常进入。
- 原始 config 备份留在 U 盘本地 `EFI/OC`，不随公开项目提交。公开项目继续只提供不含机器标识的 EFI 参考片段。

## 隐私和发布边界

本地待审稿保留型号/CPU/GPU/设备 ID等复现所需硬件资料，但不含序列号、SMBIOS UUID、账户名、个人目录、EFI 原始整盘备份、私有固件或本地授权文件。经你确认后，才会将该文档、更新后的源代码和相对时间 CSV 数据提交/推送到 GitHub；不会现在发布或创建 release。
