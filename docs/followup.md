# 从分段筛查生成复测计划

当几块板因样板异常暂停判定，另一些板自身偏差超限时，操作员需要确定哪些板要重测、核对台架是否恢复，并保留首测记录。复测命令从独立保存的索引摘要出发，逐轮重放原始 ZIP。即使有人改过导出的 CSV，生成名单时也不会读取它。

## 先用仿真复现

按 [README](../README.md) 构建和安装 CLI，运行 `python scripts/integration.py`。进入 `_build/demo/followup`，从 summary.json 的 pins 中分别取 original-lot 和 again 的值，替换下面的 OLD_PIN 和 NEW_PIN。以下复核不访问设备。

~~~sh
moonscpi retest-verify original-lot original-lot/index.json OLD_PIN again again/index.json NEW_PIN comparison-again
~~~

预期输出 JSON，退出码 2。查看 comparison-again/outcomes.csv，原批次有 5 次被测板测量，复测只需 3 块板。原始板号、阈值和间隔可参见[示例](../examples/followup.json)。

| 板号 | 原始记录 | 新结果 | 含义 |
| --- | --- | --- | --- |
| DUT-A | 第 1 次 REVIEW | REVIEW_AGAIN | 本次仍需复核 |
| DUT-B | 第 2 次 HOLD、第 5 次 REVIEW | PASS_AFTER_REVIEW | 本次通过，保留两次异常 |
| DUT-C | 第 3 次 HOLD | NEW_REVIEW | 原判定受阻，本次有效测量需要复核 |
| DUT-D | 第 4 次 PASS | 不安排复测 | 不占用台架时间 |

其他仿真目录中，comparison-cleared 展示全部复测通过，包括仅有 HOLD 后通过的 PASS_AFTER_HOLD。comparison-held 展示复测时样板再次异常的 BENCH_HOLD。原始手工判断、维修动作以及是否允许出货均由现场负责。

## 在同一台架上复测

### 1. 从原始批次生成文件

按[分段核查指南](interval.md)保留完整的 v2 批次 old、其 index.json 及单独保管的 OLD_PIN。输出目录 kit 必须尚不存在。

~~~sh
moonscpi retest-plan old old/index.json OLD_PIN kit
moonscpi screen-order kit/plan.json
~~~

相同板号只安排一次，按第一次出现 HOLD 或 REVIEW 的顺序排列。只要有过异常，即使后面曾通过，仍列入本次复测。全部合格时返回 required 为 false，不创建目录。kit/plan.json 的 retest_of 绑定原索引摘要，每测一块板插测一次样板。kit/order.json 列出原始异常位置、采集顺序、板号、规则文件名和摘要。每个位置对应一份 rules-位置名.json，继承原批次的轮数、间隔和统计阈值。

### 2. 检查台架与待用文件

先排查 HOLD 涉及的接线、接触及样板问题。在原台架使用同一份仪器计划和通信布局重新[预检](readiness.md)，核对设备及回读参数后独立记录 READY_PIN。下面只有 bench-ready 会启动预检通信。

~~~sh
moonscpi bench-ready bench.json layout.json approved.json
moonscpi retest-check old old/index.json OLD_PIN kit approved.json READY_PIN
~~~

检查命令会重新生成并逐字节核对预期文件。要求仪器计划和通信布局文本与原来一致，身份和已配置的读回值匹配。数值 10 和 1.0E1 等价。更换仪器、地址或测量方法时应另开独立批次。预检内容相同可能得到相同摘要，摘要无法证明检查时间。

### 3. 按生成顺序采集

创建空目录 repeat。PLAN_PIN 为 kit/order.json 的 plan_sha256，先独立核对再使用。先采样板 before，再依次采 sample-1、check-1、sample-2 等位置，最后采 after。短批次也要检查收尾样板。每次换板前使用 screen-next，确认实际板号和对应规则文件。下面给出前两组命令。

~~~sh
moonscpi screen-next repeat kit/plan.json PLAN_PIN
moonscpi series-run approved.json READY_PIN kit/rules-before.json repeat/before
moonscpi screen-next repeat kit/plan.json PLAN_PIN
moonscpi series-run approved.json READY_PIN kit/rules-sample-1.json repeat/sample-1
~~~

根据实际顺序继续。采集中断时按[恢复指南](handover.md)操作。若提示 STOP，先排查台架。不要为取得完整报告而强行继续。完成所有位置后运行 screen-index，将新索引、生成计划及各组摘要与工单核对，单独保管 NEW_PIN。

### 4. 对照与归档

~~~sh
moonscpi screen-index repeat kit/plan.json repeat/index.json
moonscpi retest-compare old old/index.json OLD_PIN repeat repeat/index.json NEW_PIN comparison
moonscpi retest-verify old old/index.json OLD_PIN repeat repeat/index.json NEW_PIN comparison
~~~

两条复测命令都会重算两批证据，检查来源摘要、板号和顺序、样板、阈值、采集条件及会话时间。复测首个会话的主机时间必须晚于原批最后一个会话的启动时间。保留 old、repeat、两份独立摘要和 comparison，搬移后可重新核验。比较只写新目录，核验同时检查 report.json 与 outcomes.csv。

report.json 中 source_status 保留原批结论，status 表示本次复测状态。results 包括各板历史与本次详情，pending 为本次仍需处理的板号。退出码 0 表示本次全部通过，2 表示有板卡需复核，1 表示台架判定受阻或校验错误。校验错误会输出诊断，没有有效的新结论。HOLD 优先于 REVIEW。合格结果不能证明已排除间歇故障。

本工具无法确认物理板卡、主机时间可信度或未纳入预检的参数。四条复测命令只处理本地证据，无法强制其他软件遵守换板提示。仿真采用本机 TCP、虚拟串口及 VISA 模拟桥。
