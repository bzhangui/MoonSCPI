# 批次中途插测样板与定点复测

适用于连续测试多块同型号板时，接触、接线或仪器状态可能在批次中途变化的场景。标准样板的目标、容差和插测间隔由实验人员根据被测对象确定。所有示例数字仅用于仿真。

## 无仪器复现

按 [README](../README.md) 构建并运行 `python scripts/integration.py`，查看 `_build/demo/interval`。其中 summary.json 记录案例和各索引的 SHA-256。用 pins.interior 的值替换下面的 INDEX_PIN。在安装 CLI 后执行以下命令。

~~~sh
moonscpi screen-verify _build/demo/interval/interior _build/demo/interval/interior/index.json INDEX_PIN _build/demo/interval/interior/result
~~~

示例包含 7 次被测板采集、5 次样板采集。首尾样板压降均为 20 mV，check-4 升至 22 mV。变化限值为 1 mV。命令输出完整 JSON 和退出码 1。查看各段的 status、anchor、checks 和 samples。

| 分段 | 样板 | 结论与动作 |
| --- | --- | --- |
| 1 | before 至 check-2 | DUT-A 低 4 mV，列为 REVIEW。DUT-B 通过 |
| 2 | check-2 至 check-4 | DUT-C、DUT-D 暂停判定，先核查台架 |
| 3 | check-4 至 check-6 | 共用的 check-4 异常，DUT-E、DUT-F 暂停判定 |
| 4 | check-6 至 after | DUT-C 第二次采集通过，第一次 HOLD 保留 |

示例为验证算法而完整采集。真实操作中遇到 STOP 应先排查，后续另建批次，不应强行继续。另一个 cumulative 用例中样板为 20、21、22 mV。每次只变 1 mV，第二段相对首测仍超限。

## 换板顺序与操作提示

1. 按[台架预检](readiness.md)固定仪器和计划。在[示例](../examples/interval.json)中填写 reference、samples 和 limits。沿用[首尾对照的六个阈值](screen.md)。格式为 moonscpi-screen-v2。every 为正整数，不能超过采集次数。1–32 次采集中，重复板号算一次新采集。
2. 新建空目录 lot。运行 screen-order 核对完整顺序、板号、阈值及计划文件，独立记录 plan_sha256。示例中每两次插测，最后一段不足两次也必须采集 after。相邻两段共享中间样板。check-4 表示第 4 次被测板测量后的样板。
3. 每次换板前用相同的 PLAN_PIN 运行 screen-next。按 next.board 核实实物，按 next.slot 选择输出位置。依照[连续测量指南](series.md)使用同一个已核准的 ready.json 和相同的规则，仅改变 board，逐组执行 series-run 或[分段续跑](handover.md)。保留每组原始报告摘要。

~~~sh
moonscpi screen-order examples/interval.json
moonscpi screen-next lot examples/interval.json PLAN_PIN
moonscpi series-run approved.json READY_PIN ref-rules.json lot/before
moonscpi screen-next lot examples/interval.json PLAN_PIN
~~~

ref-rules.json 可复制自[连续测量规则](../examples/series.json)，将 board 改为 REF-01。其余位置逐一替换规则中的板号和输出路径。

- COLLECT 表示下一组可采集。pending_samples 表示仍缺收尾样板的记录，尚无结论。已关闭的段会列出应复核的板号。
- STOP 返回 1，不给出下一块板。首次样板不合格或任何已闭合段触发 HOLD 均需检查台架。缺少中间目录、已有目录尚未完成、顺序或摘要错误也返回 1，并输出诊断。未完成的组先运行 series-status。
- INDEX 表示计划中的组都齐全，可以生成索引。COLLECT 和 INDEX 返回 0，只说明操作提示可用。screen-next 不连接仪器，不能阻止操作员直接启动另一个采集命令，也不能代替最终审批。

## 最终复核与复测清单

~~~sh
moonscpi screen-index lot examples/interval.json lot/index.json
moonscpi screen-run lot lot/index.json INDEX_PIN results
moonscpi screen-verify lot lot/index.json INDEX_PIN results
~~~

使用 screen-index 返回的索引摘要作为 INDEX_PIN。签收前逐项核对计划、各报告摘要与原工单。计划摘要和索引摘要不能混用。保留完整目录，搬移后可从每轮 ZIP 离线复算。sample- 和 check- 前缀保留给采集位置。旧版 v1 档案沿用原[筛查命令](screen.md)和两份输出，操作提示仅支持 v2。

- 任一指标的相邻样板均值差，或任一端点相对开工样板的均值差，绝对值超过 max_shift_mv 即暂停该段。两端还必须满足 max_bias_mv 和原始系列判定。开工样板失准时全部段暂停。其余有效段独立计算板卡偏差，采用所在段两次样板均值的平均值。
- report.json 给出分段判定、首测偏差、原始系列状态及去重后的 retest_boards。samples.csv 保留每次测量，暂停段不填相对指标。retest.csv 每次异常一行。CHECK_BENCH_FIRST 要求先核查台架，RECHECK_BOARD 要求复核板卡。同一块板再次通过也不删除旧记录。
- 最终退出码 0 表示全部通过，2 表示只有板卡需要复核，1 表示至少一段 HOLD 或输入校验失败。HOLD 优先于 REVIEW，同时保留两类清单。校验失败时以错误输出为准。复核要求三份结果逐字节一致。

顺序依据受信任主机的会话时间。实际板号、连接和工况仍需人工核实。分段核查不能排除两次样板采集之间的短时变化，也不能替代仪器校准。
