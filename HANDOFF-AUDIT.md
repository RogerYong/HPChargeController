# EC 接手复核（2026-11-09）

已使用 ACPICA 官方 iASL 20250807 成功反编译 dsdt.bin，输出 dsdt.dsl。工具来自 https://github.com/open-acpica/acpica/releases/tag/20250807 。存在外部符号未解析警告，不能声称固件已完整解析。

## 已核实纠错
- dsdt.dsl:17419 定义 ECF2 EmbeddedControl 区域，长度 0xFF。
- 17434 起：0x58、0x59、0x60、0x64 等均有字段，原笔记“0x40–0x7d 全部未定义”错误。
- 17470：0x76 只有 Offset，无命名字段；不足以判定它是充电控制或遥测。
- 17642 起 KFCL、KSFS 方法明确向 FANS 写入参数。0x80 不是已证明的只读镜像；不要沿用原笔记的无害判断。
- 165：WGWE 是外部方法声明，本张 DSDT 未包含实现。下一步需要补齐相应 SSDT，追踪 WMI 调用。
- 18065 起 CRG0 被读取到电池信息返回缓冲区，不构成其具有停充控制能力的证据。
- 原解析脚本 Read-Len 仅支持1/2字节长度，且包终点使用 i+pkgLen（应从长度编码起点计），不能替代完整反编译器。

## 状态
80% 自动停充尚未实现，没有已验证的充电控制寄存器。本轮未执行 EC 写入，未调用未知 BIOS/WMI 方法。
尝试通过 Windows 固件表 API 枚举表的 Python 进程退出码为1，未返回有效数据；待换用正确声明 Windows API 签名的工具继续读取 SSDT。

原 NOTES.md 保留为历史记录；其中终极写入实验、直接部署循环写寄存器守护程序的建议不应作为已验证方案执行。

## SSDT 追踪结果
- acpidump -b 成功提取 38 张表（包括18张SSDT）；原始数据、逐表反编译日志和 SHA256/校验和清单位于 acpi-tables。manifest中所有表的校验和均为0。
- 联合反编译遭遇 AE_ALREADY_EXISTS，改为逐表反编译；跨表外部依赖需要人工核实。
- ssdt.dsl:4670 的 WGWE(Arg0,Arg1) 写 WEI/WED 事件数据后 Notify(WMID,0x80)，并非充电控制邮箱。
- ssdt16.dsl:3230 定义 CHRG，_STA 由 CHGE 控制。
- ssdt16.dsl:3358 的 SPPC 接受 PPSS 档位，0..7 对应3500/3000/2500/2000/1500/1000/500/0 mA；ECWT 写 CHGR 后 ECMD(0x37)。这说明表中存在充电限流方法，但不是已验证的可用接口。
- 所提取 DSDT/SSDT 中未发现 CHGR/ECWT/ECMD 实现，只有 External/引用；Windows PnP 没有列出 CHRG。不能将0x37直接当成可发给EC端口的命令，也不能把0x76当成CHGR。
- INT3400、INT3403 SEN1 的 PnP 错误码为28；这并不能解释或修补缺失的AML定义。
- HP root/HP/InstrumentedBIOS 类枚举成功，HP_BIOSSetting实例读取报“拒绝访问”。下一步为管理员只读运行 read-bios-charge-settings.ps1，输出设置名及电池相关值。不调用设置或未知BIOS命令。
- 80%自动停充仍未实现；本轮没有EC写入。

## BIOS结果与WMI新线索
管理员采集成功：79个BIOS设置实例，BatterySettings为空；空名项不能解释为充电功能不存在。
ssdt.dsl:WMAA -> WHCM -> RDCF/WRCF，CommandType 0x2B -> GBCO/SBCO。
SBCO(2491行) 根据参数第2字节向BATD写0..5，并写BATC=0x3A；其他模式写0x3C。具体每个模式的物理效果尚未验证，不执行写入。
dsdt.dsl:5876起 MAIL SystemIO 0x500/0x501，IndexField索引0x82=BATC、0x84=BATD。它们不是标准256B EC地址空间中的同名偏移。
GBCO读取BST0/BDNC/BTAP并返回4字节状态，不调用SBCO。已准备仅Command=1/Type=0x2B的read-wmi-charge-state.ps1，PowerShell语法检查通过。当前普通权限连hpqBIntM实例读取也拒绝访问，需管理员运行。
这是已定位的电池模式控制路径；仍非已验证的80%停充方案。

## 2026-11-09 23:01 实机只读验证
平台：HP ENVY 13-ad105tx（主板 83A9，SKU 2SK79PA），BIOS F.32（2020-11-17）。
读取 Command=1, CommandType=0x2B 成功：ReturnValue=true、Sign=PASS、rwReturnCode=0、Data=00 FF 01 00。
GBCO首字节来自BST0条件映射，不是纯策略寄存器；00意味着没有触发映射分支。FF/01是方法固定写入，不能解释为最大阈值或功能支持位。同期Win32_Battery为100%，BatteryStatus=2；满电本来不充，不能用当前零电流验证停充。

### 可复核控制链
root/wmi hpqBIntM -> WMAA -> WHCM -> WRCF(CommandType=0x2B) -> SBCO -> BATD/BATC。
SBCO的第2字节05对应BATD=5,BATC=0x3A；第2字节00对应BATD=0,BATC=0x3A。低字节须为0，BDNC须为0。
Linux Spectre 8C15/8C17补丁实测上述05为inhibit、00为auto，但本机83A9不在该补丁验证范围，因此只是有外部佐证的候选，不是本机实测结论。
本机DSDT _Q06在BST0 bit7置位时也写BATD=0/BATC=0x3A，支持该路径具有正常恢复用途的推断，但不能证明在所有状态下能恢复。
早期85C6 RFC使用CommandType=0x1F、mode=0恢复auto；本机SBCC没有mode=0处理分支，因此会返回而不执行写入。禁止照搬其恢复流程。
参考：https://lkml.rescloud.iu.edu/2609.3/17311.html
早期对照：https://lkml.iu.edu/hypermail/linux/kernel/2605.3/12898.html

### 完成边界
已找到本机固件实际实现的电池模式控制接口，并验证读取；未验证写入后的停充/恢复效果，未实现80%守护服务。
不再需要0x76盲写，也不需要继续尝试缺失依赖的CHRG.SPPC模板。
下一步属于实机行为测试，必须区分WMI调用成功、状态反馈变化、实际电流变化、恢复成功四层证据。现有鼓包记录未解除，且当前满电，不进行人为充放电验证或部署自动恢复充电循环。

## 手动验证脚本 test-charge-control.ps1
已准备 Status/Inhibit/Restore 三个动作；默认Status。仅允许已审计83A9/F.32；写入要求显式-BatterySafe，表示用户已处理鼓包电池且当前电池适合测试，不代表脚本能检测电池安全。
本次仅通过PowerShell语法解析，未执行任何硬件写入；停充/恢复行为仍未验证。
候选设置：Command=2,Type=0x2B,数据00 05 00 00停充；00 00 00 00恢复。两者都经过hpqBIOSInt4读取PASS/返回码；实际效果以连续采样判定。
日志：charge-tests/*.jsonl。写入前记录基线、每次WMI结果、之后每5秒采样约60秒（可用ObserveSeconds延长至300秒）。发生错误不重试、不自动恢复；Ctrl+C也不能保证撤销写入。
流程：管理员PowerShell先运行 -Action Status。仅在健康电池、AC连接、自然处于20-94%且确实充电时运行 -Action Inhibit -BatterySafe，再运行 -Action Restore -BatterySafe。满电、未在充电时无法验证抑制实际效果。
停充成功证据：PASS/code0只是请求成功；Mode持续变为4/5/6是候选反馈；还须AC保持True、Charging=False、ChargeRate降为0/接近0且不出现持续放电，多次采样稳定。
恢复成功证据：AC下Mode回到1或3、Charging=True、有效ChargeRate重新为正，并持续多个采样。Mode=0仅代表无这些状态标志，不能单独认定恢复成功。
ChargeRate/DischargeRate为Windows电池速率字段（通常mW），不是实测mA；4294967295/null或不变化等不可信值不能用于判断，数据矛盾应判不确定。电量百分比不要求在一分钟内变化。
当前无法证明冷启动/睡眠会复原状态，不可用重启代替恢复验证；恢复失败请保留日志停止实验，避免继续切换模式。

## 2026-11-10 日志核验：停充与恢复短时实测通过
证据文件：charge-tests/20261109-235714-166-Inhibit.jsonl、20261109-235835-402-Restore.jsonl；并参考同期开着的235632-Status日志。
停充：2026-11-09 23:57:16.950 +08请求PASS/code0，23:57:18.456采样Mode=4/Charging=False。后续11个样本约65秒均AC=True、Mode=4、Charging=False、Discharging=False，RemainingCapacity恒定37930，电压从13132降至12572mV。恢复前23:58:37仍为同一抑制状态。
恢复：23:58:37.468请求PASS/code0，约1.6秒后Mode=1；首次Windows Charging标志仍False，23:58:45.485（约8秒后）变True，此后保持。11个后置样本均AC=True/Mode=1，RemainingCapacity由37930升至38115，百分比89->90，电压回升至13142mV。两次操作无Error记录。
结论：软件遥测的模式、充电标志、容量趋势、电压变化共同支持本次停充与恢复实际生效，并非只有成功返回码。没有外部电流仪测量；长期、睡眠、重启、插拔电源行为尚未验证，不能据此宣称生产级80%守护功能已完成。
重要限制：ChargeRate全程0，包括明确充电期间；DischargeRate全程-2147483648。此机这两个字段不能用于本次效果判断。之前“恢复必须ChargeRate>0”的标准不适用于这些失效遥测字段，应结合容量趋势。
最后日志23:59:42为恢复充电状态（Mode1、Charging=True）；这不是对当前实时状态的读取。
本次仅分析日志，没有新的控制写入。

## 2026-11-10 自动控制脚本（仅准备，未启用）
用户明确确认鼓包电池尚未处理，要求先只准备脚本。未创建开机任务，未启动控制器，未执行任何控制写入。
charge-controller/controller.ps1：>=80%抑制、<50%恢复、50-79%保持策略；默认禁止控制，30秒轮询，策略持久化；仅AC下执行模式写入，电池供电时保留策略并在重连后协调。只允许83A9/F.32。互斥防重复实例、WMI返回码及模式回读检查；写入失败直接退出而不重试、不自动恢复。ChargeRate不参与判断。
install.ps1：需要管理员及-ConfirmBatterySafe；未来安装至Program Files，状态和日志在ProgramData，目录限SYSTEM/管理员写入；SYSTEM启动任务延迟30秒，安装后立即启动；不设置失败自动重启。现阶段禁止运行此安装动作，待电池处理好再启用。
disable.ps1：禁用并停止任务，不改变固件当前充电模式。
验证：三个文件通过语法解析；controller -SelfTest通过8个阈值边界及7步回差序列；未运行SYSTEM实机集成测试，未验证启动/睡眠/重启。与关闭电脑时的固件阈值功能不同：脚本仅Windows运行时控制，睡眠/关机不监控。

## 80%实测归档与硬盘迁移（2026-11-10）
00:32:50达到80%；00:32:52自动停充WriteIntent；00:33:00 Mode=4；00:33:32至00:39:18连续12次采样AC=True、Charging=False、80%、Mode4、容量34015稳定。已证实本次自动阈值停充，不等于低于50%自动恢复/开机/睡眠均验证完成。
用户计划将C盘系统克隆到新硬盘，不复制D盘。运行文件已位于C:\Program Files\HPChargeController，状态/日志位于C:\ProgramData\HPChargeController。源码工具、说明、手动测试及记录迁移备份到C:\Users\roger\Documents\HPChargeController。
重要纠正：非管理员Get-ScheduledTask未列出任务，schtasks直接查询返回Access is denied；不能得出任务不存在的结论。实际Action待管理员只读核实，使用说明已附核查和XML导出命令。安装脚本设定的Action完全使用C盘，不需因移除D盘重建任务。
本轮仅更新文档并复制备份，未修改任务/运行代码/固件状态。用户已明确鼓包未处理；不启用或重启任务。

## 2026-11-10 管理员任务导出核查（替代此前待核实结论）
已读取task-check.json和task-backup.xml：任务根路径\HP Charge Control 80-50，导出时Running；SYSTEM/S-1-5-18、最高权限；BootTrigger延迟30秒。Execute为C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe，Arguments指向C:\Program Files\HPChargeController\controller.ps1 -EnableControl；WorkingDirectory为空。运行脚本使用ProgramData保存日志/状态，不依赖D盘。
因此完整克隆C盘Windows及任务配置到新硬盘、保留C盘盘符时无需修改启动路径或重新授权。真正换盘后的开机效果仍需检查，配置核实不能替代重启实测。
C盘使用说明已更新过时的“账户/启动路径待核实”描述，并补充管理员只读换盘核查命令（文件、Action、账户、触发器、任务状态、启动时间与最新日志），以及任务确实缺失时从XML恢复的完整命令。
XML恢复流程：检查管理员身份、同名任务和必需文件；仅在内存中将Settings/Enabled设为false；注册为禁用，不启动，不覆盖已有任务，不修改原XML备份。启用仍需电池问题处理后单独操作。XML只恢复任务定义，不恢复代码和数据。恢复流程仅离线语法/XML检查，未执行注册。
本轮只修改C盘使用说明和本记录；没有修改现有计划任务、运行脚本或充电状态。

## 2026-12-06 state.json 损坏与修复

- 现象：控制器在 2026-12-06 01:24:57 记录 `Fatal: 无效的 JSON 原语` 后退出；`C:\ProgramData\HPChargeController\state.json` 为 86 个全零字节，80% 停充保护失效。
- 原因：异常关机/断电时，旧版每 30 秒一次的 `Set-Content` + `Move-Item` 写入没有强制落盘，留下了零填充文件。
- 修复：只在策略变化时写入；`FileStream` + `WriteThrough` + `Flush(true)` 后使用 `File.Replace` 原子替换并保留 `.bak`；损坏状态自动改名为 `state.json.corrupt-<时间>`，按固件当前模式继续；状态/日志 I/O 失败不再终止控制。
- 验证：`-SelfTest` 通过策略边界、迟滞、状态写入/替换/损坏恢复测试；2026-12-06 01:45 实机在 80% 写入 `00 05 00 00`，回读 `Mode=4`，随后 `Charging=false`、容量稳定。
