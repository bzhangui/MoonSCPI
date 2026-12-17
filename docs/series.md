# 同一块板的重复测量与漂移核验

## 先用仿真复现

在仓库根目录按 [README](../README.md) 完成构建和安装。运行 `python scripts/integration.py`，在 `_build/demo/series/` 查看 `summary.json`。其中 `pins` 按场景列出报告的 SHA-256。模拟电源和示波器走 TCP，万用表走虚拟串口，电子负载走 VISA 模拟桥。没有连接真实仪器。

| 目录 | 输入或事件 | 预期结果 |
| --- | --- | --- |
| stable | 压降连续 5 次为 20 mV | 均值 20，样本标准差 0，通过 |
| drift | 20、21、22、23、24 mV | 每轮均合格，均值 22，首尾漂移 +4 mV，超过 3 mV，返回 2 |
| downward | 24、23、22、21、20 mV | 漂移 −4 mV，按绝对值判定，返回 2 |
| spike | 第 3 轮升至 27 mV，随后恢复 | 首尾相同，极差和样本标准差超限 |
| limit | 第 3 轮达到 60 mV | 保留第 3 轮失败，放宽统计阈值也返回 2 |
| range-swap | 第 2 轮量程从 10 变 11 | 阻止该轮测量，停止后续采集，返回 1 |

完整仿真还检查纹波、断连、换机、错误摘要、错误策略、证据搬移、轮次替换、篡改和防覆盖。独立 Python 应答器用 `statistics.stdev` 等核对 MoonBit 的统计输出。

## 采集与交接

按[预检指南](readiness.md)准备可信的计划及端点，逐一核对实际身份、量程、测量模式和通道。确认板号与接线，同一组测量期间不得换板或改变工况。板号由操作员填写，工具无法自动确认物理板卡。请按实际需求调整[示例规则](../examples/series.json)，示例阈值仅供仿真使用。

~~~sh
moonscpi bench-ready plan.json layout.json approved.json
moonscpi series-run approved.json READY_PIN examples/series.json run-A --timeout-ms 3000
moonscpi series-verify run-A REPORT_PIN
moonscpi series-rejudge run-A REPORT_PIN alternative.json
~~~

`READY_PIN` 是核准后独立保管的预检摘要。`REPORT_PIN` 是 `series-run` 输出的 `sha256`，对应 `report.json` 的原始文件字节。建议在受控工单中分别保存这些摘要。摘要用于内容校验，无法证明审批人身份。

每轮重新连接、加锁并核对身份和配置，沿用计划中的稳定性检查，再测量压降和纹波。轮间释放资源，`interval_ms` 表示上一轮完成后到下一轮开始前的额外等待，范围 0–60000 ms。`--timeout-ms` 是默认通信超时，计划可另设查询和会话时限。仅使用新目录，保存 `ready.json`、`rules.json`、`round-1.zip` 等原始证据以及 `report.json`。每轮归档包含上轮摘要，报告记录各轮摘要、状态、数值及通信错误。v0.19.0 的工作区支持在进程中断后[核查检查点并继续采集](handover.md)。v0.18.0 的已完成档案可以离线复核，旧版未完成目录需要重新建组。

## 判定与复算

规则必须逐一覆盖台架计划的所有指标，单位均为 mV。三条阈值均须为非负有限数。标准差分母为 n−1，漂移为末轮减首轮，极差为最大值减最小值。极值序号从 1 开始，重复时记录首次出现。比较时保留 1e−9 mV 浮点容差。漂移表示整组首尾差，不代表每小时变化率。

* `0` 表示采集完整、单轮与统计规则全部通过。
* `1` 表示预检不通过、通信失败、数据不完整或证据不符。采集被阻断时不计算整组统计，`metrics` 为 null。可查看 `rounds` 中的错误及对应 ZIP。
* `3` 表示已暂停，尚无完整判定，仅适用于 v0.19.0 及之后的采集命令。
* `2` 表示单轮越限或整组指标超限。`failed_rounds` 仅记录单轮失败，统计异常列在 `metrics[].failed`。

把整目录搬到另一台电脑后，`series-verify` 先核对独立摘要，再从每轮归档重算并核对原报告。`series-rejudge` 只接受新的统计阈值，不能更换板号、轮数、间隔或指标。它校验原报告后向标准输出给出新结论，保留原文件与单轮越限，拒绝对不完整数据重新判定。这两个命令均无需连接仪器。
