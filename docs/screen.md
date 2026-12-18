# 标准样板前后核查与多板筛查

同一台架上，板端压降都小于单轮上限，仍可能有一块板持续偏低。开工前和收工后各测一次已知正常的样板，检查目标偏差和两次变化，再逐块比较。示例使用仿真数据，目标与容差需要根据自己的样板和测量方法确定。

## 无仪器复现

在仓库根目录按 [README](../README.md) 构建并运行 `python scripts/integration.py`。打开 `_build/demo/screen/`。每个批次的 `index.json` 列出计划和各组报告摘要，`summary.json` 在 screen 根目录，记录各示例的索引 SHA-256。用 `pins.review` 的值替换下方 INDEX_PIN。下面的复验预期退出码为 2，表示样板正常，有三块板需要复核。

~~~sh
moonscpi screen-verify _build/demo/screen/review _build/demo/screen/review/index.json INDEX_PIN _build/demo/screen/review/result
~~~

| 示例目录 | 结果及排查动作 |
| --- | --- |
| pass | 两块板通过，压降偏差正好等于阈值也通过 |
| review | DUT-B 低 4 mV，DUT-C 第 3 轮高 4 mV 且波动增加，DUT-D 纹波高 10 mV。DUT-B 复测通过，保留两次结果 |
| drift | 样板前后均值从 20 变成 22 mV，超过 1 mV 的变化上限。先检查台架、样板、接线和工况 |
| biased | 两次样板均值均为 24 mV，超过 20 ± 2 mV 的范围。即使读数不变也暂停判定 |
| preserve-round | 第 3 轮原始压降越限。即使放宽相对阈值也保留失败 |

## 组织一批采集

1. 按[台架预检](readiness.md)核准一份 ready.json。固定接线、仪器配置、工况和测量方法。先填写[筛查计划](../examples/screen.json)。板号和指标名限 1–64 个 ASCII 字母、数字、连字符或下划线，首字符为字母或数字。每批 1–32 次被测板采集，按顺序写入 samples。重复板号表示复测。样板号不能同时作为被测板号。
2. 创建空目录 lot，按[连续测量](series.md)用同一份预检和相同轮数、间隔、统计阈值依次测量。每组复制[规则](../examples/series.json)，只改 board。样板首测保存至 lot/before，然后依次保存 lot/sample-1 到 lot/sample-N，最后重新测量同一块样板保存至 lot/after。每次都用新目录。保留每组 CLI 输出的报告摘要。
3. 确认采集结束，在可信环境生成索引。把其中的板号、顺序、阈值和报告摘要与独立工单逐项比对，确认后单独保存输出的 sha256。索引只登记材料，生成成功不代表核验通过。替换以下命令中的 INDEX_PIN。

~~~sh
moonscpi screen-index lot examples/screen.json lot/index.json
moonscpi screen-run lot lot/index.json INDEX_PIN results
moonscpi screen-verify lot lot/index.json INDEX_PIN results
~~~

三个命令均离线运行。后两个命令核对索引摘要、重放每轮 ZIP 并检查会话与报告。screen-run 只写新目录，输出 report.json 和 samples.csv。搬移 lot 和 results 后可用 screen-verify 逐字节复核两份文件。不要用电子表格软件覆盖原 CSV。

## 如何判读

所有数值均为 mV。每个指标都要单独设置六个值。阈值按大于上限加 1e-9 mV 判为越限。

- 样板前后各组均值与 target_mv 的绝对差不得超过 max_bias_mv。两组均值差的绝对值不得超过 max_shift_mv。任一指标失准或任一组原始判定失败，全批 HOLD，不输出被测板相对偏差。
- 对照中心为两组样板均值的平均值。mean_delta_mv 是被测板均值减中心，peak_delta_mv 是绝对偏差最大一轮的带符号偏差，相同绝对偏差取首轮。绝对值分别与 max_mean_delta_mv 和 max_peak_delta_mv 比较。
- noise_increase_mv 是被测板样本标准差减去两组样板标准差中较大者。只有增加量超过 max_noise_increase_mv 才触发 noise。标准差分母为 n−1。
- 退出码 0 表示全部通过。2 表示至少一次 REVIEW，查看 review_boards、series_status、failed_rounds 及指标 failed。复测不会清除既有记录。1 表示 HOLD 或核验错误。HOLD 有完整报告，校验错误输出诊断，不能依赖旧结果。

仅接受有启动记录的完整采集组。跨组启动时间须严格递增，组内时间不可倒退。拒绝缺轮、通信阻断、混用预检记录、规则变化、复用同一报告或摘要不符。主机时钟和板号由现场保障，无法证明物理换板或各组期间工况未变。两次样板核查不能排除中间短时漂移，也不能替代仪器校准。没有独立保存的可信索引摘要时，不能据目录本身证明未被整体替换。
