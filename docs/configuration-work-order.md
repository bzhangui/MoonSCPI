# 配置核验与仿真工单

MoonSCPI 先核验 `*IDN?`，再按计划顺序回读仪器配置，所有检查通过后才开始测量。配置检查使用计划填写的型号专用查询。接入仪器时，应依据型号手册选择只回读设置的命令，并在仪器端准备量程、触发与采样模式。

## 计划与证据

`configuration_checks` 最多有 16 项。每项填写唯一 `name` 和 `query`，并填写 `equals` 文本或同时填写 `min`、`max` 数值闭区间。回复首尾空白会被忽略，文本内容区分大小写，数值支持科学计数法。将上下界填成同一个数可以检查精确数值。`check PLAN --json` 展示实际发送顺序、期望配置及计划指定的超时。

配置检查与测量步骤可用 `timeout_ms` 覆盖默认查询超时，范围为 1 至 60,000 毫秒。波形步骤的两条查询分别使用该超时。`session_timeout_ms` 可为连接和整次采集设 1 至 3,600,000 毫秒的总时限。超时、断连和帧错误记录查询序号、故障阶段和已收到的字节数。回放保留故障前完整的响应和已完成的读数。

配置回读原始字节保存在 `trace.json`，回放重新核对。配置值与计划不符时，工单记为 `configuration_mismatch`。基线与当前回读都符合计划、但实际配置发生变化时记为 `configuration_changed`。批次报告列出受影响的配置字段，两种情况都按不可比处理，退出码为 1。配置一致的读数越限或超过基线容差时按回归处理，退出码为 2。

## 本机复现

~~~sh
moonscpi demo-config configured-demo
moonscpi check configured-demo/plan.json --json
moonscpi job-verify configured-demo/work-order --catalog configured-demo/catalog.json
~~~

`demo-config` 自行建立本机 TCP 仿真，生成基线、工单、HTML/JSON 报告和 JUnit。输出目录使用新名称。`demo-config` 在八个实测结果符合预期时返回 0；工单包含预期故障，`job-verify` 会复现工单状态 1。

| 工单场景 | 预期结果 |
| --- | --- |
| 正常和延迟缓冲响应 | 两块均通过，延迟查询使用单独的超时。两种等价数值文本被识别为同一量程 |
| 配置拒绝 | 量程超出计划允许范围，只完成身份与前两项配置查询 |
| 配置变化 | 量程从 10 改为 11，虽然符合计划，仍与批准基线不可比 |
| 测量回归 | 量程一致，某条缓冲读数从 4.999 V 变为 5.25 V |
| 单次查询超时和采集总超时 | 两种截止原因可区分，报告保留缓冲查询前的完整读数 |
| 半帧断连 | 缓冲查询仅收到 4 字节，报告保留先前完整读数 |

整份输出可以搬移后离线复验。CI 的 `moonscpi-review-*` 产物保留 `demo/configuration-work-order/`、基线对比门禁的 `gate.xml` 和源码包校验值。
