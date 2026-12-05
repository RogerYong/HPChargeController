# HP Charge Controller 80-50

适用于 **HP ENVY 13-ad105tx（主板 83A9 / BIOS F.32，SKU 2SK79PA）** 的 Windows 电池充电控制器。电量达到 80% 时通过 HP 固件 WMI 接口停止充电，低于 50% 时恢复充电；50%–79% 保持上一次策略，避免在阈值附近反复切换。

> **安全警告**：本项目会写入电池/固件控制接口，且开发过程中遇到过鼓包电池。请先处理或更换鼓包电池，并确认机器适合继续使用。脚本会校验主板型号和 BIOS 版本，不匹配时拒绝运行，但这不是电池安全检测。使用风险自负。

## 控制规则

| 电量 | 动作 |
| --- | --- |
| ≥ 80% | Inhibit：停止充电 |
| < 50% | Auto：恢复充电 |
| 50%–79% | 保持上一次策略（迟滞） |

- 每 30 秒采样一次。
- 仅在接通 AC 时写固件；电池供电时只读。
- 写入后回读固件模式验证；写入失败或回读不符时退出，不自动重试写入。
- 策略保存到 `state.json`，重启后继续生效。

## 工作原理

通过 `root/wmi` 的 `hpqBIntM` / `hpqBIOSInt4` 与 HP BIOS 邮箱通信（`CommandType = 0x2B`）：

- `Command = 1`：读取当前充电模式。
- `Command = 2`：写模式。`00 05 00 00` = Inhibit，`00 00 00 00` = Auto。
- 固件模式 `4/5/6` 视为停充；`0/1/3` 视为自动；`2` 常见于电池供电状态。

## 文件

| 文件 | 说明 |
| --- | --- |
| `controller.ps1` | 主控制器。`-EnableControl` 运行，`-SelfTest` 离线自测 |
| `install.ps1` | 管理员安装：复制运行文件并注册 SYSTEM 开机任务 |
| `disable.ps1` | 禁用并停止任务（不改变固件当前模式） |
| `test-charge-control.ps1` | 手动 `Status` / `Inhibit` / `Restore` 测试 |
| `使用说明.md` | 完整中文操作说明 |
| `HANDOFF-AUDIT.md` | EC/DSDT/WMI 逆向和实机验证记录 |
| `task-backup.xml`、`task-check.json` | 计划任务配置备份与核查结果 |
| `charge-tests/`、`evidence/` | 实机测试日志 |

## 安装

1. 先处理鼓包电池并确认安全。
2. 在**管理员 PowerShell** 中进入仓库目录：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -ConfirmBatterySafe
```

安装脚本会：

- 复制 `controller.ps1` 到 `C:\Program Files\HPChargeController\`
- 创建 `C:\ProgramData\HPChargeController\`
- 注册计划任务 `HP Charge Control 80-50`：SYSTEM 账户、开机后延迟 30 秒、隐藏运行
- 立即启动控制器

## 验证

```powershell
Get-ScheduledTask -TaskName 'HP Charge Control 80-50' | Select-Object TaskName,State
Get-ScheduledTaskInfo -TaskName 'HP Charge Control 80-50' | Select-Object LastRunTime,LastTaskResult
Get-Content "$env:ProgramData\HPChargeController\state.json"
Get-Content (Get-ChildItem "$env:ProgramData\HPChargeController\controller-*.jsonl" |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName -Tail 10
```

正常运行时任务状态为 `Running`；到 80% 后日志应出现 `Mode` 为 4/5/6、`Charging=false`、容量保持稳定。

## 停用与手动恢复

停用（保留文件和任务，不改变固件模式）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\disable.ps1
```

手动恢复 Auto（先停用控制器，避免电量仍 ≥80% 时再次停充）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\test-charge-control.ps1 -Action Restore -BatterySafe
```

## 状态文件可靠性

早期版本每 30 秒重写一次 `state.json`。在一次异常关机后，文件变成 86 个全零字节，控制器启动时 JSON 解析失败并退出，导致 80% 停充保护失效。现已做如下修复：

- **只在策略变化时写入**：正常使用每天只写几次，不再每 30 秒写一次。
- **持久化落盘**：`FileStream` + `FileOptions.WriteThrough` + `Flush(true)`，数据写盘后再替换文件。
- **原子替换**：使用 `File.Replace` 替换 `state.json`，并保留 `state.json.bak`。
- **损坏自愈**：启动时如果 `state.json` 无效，自动改名为 `state.json.corrupt-<时间>`，记录 `StateRecovered`，然后按固件当前模式继续，不再退出。
- **非致命 I/O**：状态或日志写入失败只记录 `StateWriteError`，不中断充电控制。
- **固件为准**：`state.json` 只是迟滞缓存；固件当前模式才是最终事实来源。

离线自测（不访问硬件）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\controller.ps1 -SelfTest
```

## 已知限制

- 仅在 HP ENVY 13-ad105tx（83A9 / BIOS F.32）上验证；其他机型/BIOS 会拒绝控制。
- 睡眠或关机期间不监控电量，无法保证全天候精确维持在 80%。
- 写固件失败、回读不符或连续 10 次读取失败时，控制器会退出，不自动重试写入。
- 计划任务没有配置失败自动重启；进程异常退出后需手动启动任务，或重新登录/重启系统。
- 日志按天追加，不自动清理。

## 验证记录

- **2026-11-10**：实机验证 80% 自动停充，`Mode=4`、`Charging=false`、容量稳定。
- **2026-12-06**：修复 `state.json` 全零损坏；实机重新验证 80% 停充，`Mode=4`、`Charging=false`。

更多细节见 `使用说明.md`、`HANDOFF-AUDIT.md`、`charge-tests/` 和 `evidence/`。
