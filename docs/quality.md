# 多工位调度与质量分析

## 无仪器复现

在源码根目录使用 MoonBit 1.0.0-rc1 和 Python 3.10 以上版本执行以下命令。脚本使用本机 TCP 动态端口，独立安装的 CLI 也可用 `--binary` 指定。

~~~sh
moon build --release --target native --deny-warn cmd/moonscpi
python scripts/integration.py
~~~

查看 `_build/demo/quality/summary.json`、`trend/report.html` 与 `recovery-gate/report.json`。第一轮用两套工位各测三块板，每板三个工况各五轮。趋势测试取第一工位的 45 点为批准样本，再测两组新序列号，各 45 点。压降中位数依次为 20、25、36 mV。故障注入和可靠性采集独立计数。

## 工位和仪器配置

[六板示例](../examples/quality-lot.json)使用模拟命令。每个工位有独立工作区和[端点布局](multi-instrument-bench.md)，计划只列分配给该工位的板号。配置角色时填写仪器身份、模式回读、量程及各步查询、类型和单位。示例使用以下角色和步骤名。

| 角色 | 采集能力 |
| --- | --- |
| supply | 电压 voltage（V）、电流 current（A）及输出和设定回读 |
| meter | 三个缓冲电压读数（mV） |
| scope | 波形前导信息与二进制点列，用于计算纹波 |
| load | 电子负载模式、voltage（V）、current（A）、power（W） |

每点效率为负载功率除以电源端输入功率。每板每工况在不同负载电流下取轻载和重载端点，输入电压差不超过 1 mV 时，负载调整率为轻重载电压差除以重载电压。两项均以百分比表示。缺少相应角色或单位时省略调整率，效率显示 null。

工况中的 stability 指定探测角色、只读查询、允许区间、极差上限、连续样本数、间隔和总时限。示例连续五次在目标 ±20 mV 内且极差不超过 10 mV 才放行。模拟间隔 1 ms，时限 500 ms。探测沿用该角色已通过身份和配置检查的连接。联合采集等待全部角色到齐。超时或异常值阻止采集。每次最多 1,024 个探测值，随轮次 ZIP 保存并在离线重算时检查。

## 执行与恢复

~~~sh
moonscpi matrix-init station-a.json layout-a.json station-a
moonscpi matrix-init station-b.json layout-b.json station-b
moonscpi matrix-run --parallel 2 --simulated station-a station-b
moonscpi matrix-resume --parallel 2 --simulated station-a station-b
moonscpi matrix-retest-failed --parallel 2 --simulated station-a station-b
moonscpi matrix-pack station-a lot-a.zip
~~~

自动换板仅适用于回环仿真。接入台架时，先由操作员或外部设备切换接线和工况，再执行 `moonscpi matrix-run --parallel 1 --confirm A1 low station-a`。此命令连续执行已确认点的全部未完成轮次，返回整个工作区的状态。未完成为 1，越限为 2，全部合格为 0。最多 128 点，每点含首次在内最多四次。相同主机名与端口使用同一把锁。不同工位分别汇总故障，按并行度分组执行。

在工作区创建 PAUSE 文件可在轮次边界暂停，移除后用 matrix-resume 续跑。默认遇到测量故障后继续，在工作区路径前加 --stop-on-error 可停止该工位。复测只追加到已完成的失败点。保留 [v0.14 批次流程](matrix-work-order.md) 和逐点门禁。

## 跨批次质量报告

~~~sh
moonscpi matrix-trend report --baseline-sha256 APPROVED_SHA256 --strict lot-a.zip lot-b.zip lot-c.zip
~~~

按时间顺序传入 2 至 32 个完整批次包。首包使用独立批准的 SHA-256，须全部通过。各批应有相同的板型、硬件修订、轮数和工况定义，允许板号和数量变化。配置或身份变化判为不可比。压降、纹波按工况汇总，中位数高于基线或首次通过率降低给出提示。绝对限值和不可比结论决定退出码。逐点容差比较使用 matrix-gate。

首次和最终通过率按计划点数计算。恢复率为首次越限点中最终合格的比例。有效测量状态发生至少两次通过与越限之间的切换，标记间歇故障。严格模式保留历史越限判定。打开离线 HTML 查看趋势、异常板卡和逐点尝试记录。JSON 包含统计与证据索引，CSV 按点导出，JUnit 按批记录。

## 可靠性循环

~~~sh
moonscpi endurance examples/dmm.json 127.0.0.1 5025 soak 1000 86400 --virtual
moonscpi endurance-resume soak
moonscpi endurance-verify soak
~~~

使用单仪器采集计划和专用端点。最后两个位置参数为次数和间隔毫秒，次数也可写作 86400s，按时长除以间隔向上取整。真实模式在相邻采集之间等待，通信耗时另计。--virtual 仅允许回环端点，跳过间隔等待并记录计划时间。每周期重新连接，保存原始响应。每 50 周期原子提交一个分段，单段限 16 MiB，程序中止后重新采集尚未提交的分段。报告统计首项读数漂移、越限次数、连续越限、通信失败和分段大小。离线验证重放全部分段并核对摘要，退出码沿用测量结果。集成示例故意注入连续三次越限和一次断连，因此其重算预期退出 1。
