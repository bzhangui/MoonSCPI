# 连续测量的暂停、交接与恢复

## 先在仿真中检查

按 [README](../README.md) 构建并运行 `python scripts/integration.py`，查看 `_build/demo/handover/summary.json`。仿真先采集两轮，再在第 3 轮测量时强制结束 CLI。下一位操作员搬移工作区，恢复一轮并暂停，最后采完两轮。报告中的 `session_rounds` 为 `[2,0,1,2]`，表示第二次启动未提交任何完整轮次。全部 5 轮都参与统计，已归档的前两轮无需重采。

## 在台架上交接

先按[预检指南](readiness.md)核实仪器、端点及身份，按[统计指南](series.md)填写板号和判定阈值。工作目录应位于可信的本地文件系统。将下方占位符替换成真实板号及摘要。

~~~sh
moonscpi series-init approved.json READY_PIN examples/series.json run-A
moonscpi series-resume run-A CHECKPOINT_0 --confirm RailBoard-001 --rounds 2
moonscpi series-status run-A CHECKPOINT_2
moonscpi series-resume run-A CHECKPOINT_2 --confirm RailBoard-001
moonscpi series-verify run-A REPORT_PIN
~~~

1. `series-init` 采用独立保存的预检 SHA-256 校验输入，在新目录写入 `ready.json`、`rules.json` 和工作区锁，不连接仪器。输出 `checkpoint` 作为 CHECKPOINT_0。已有 `series-run` 仍可直接启动整组采集。
2. `--rounds N` 最多再采 N 轮，范围 1–128。可在其后追加 `--timeout-ms N`。到达分段上限而尚未完成时返回 3，并输出新检查点 CHECKPOINT_2。将它与板号、计划摘要单独保存。工作区内创建空文件 `PAUSE` 也可请求暂停，当前轮会先结束。继续前先移除该文件。
3. `series-status DIR [CHECKPOINT]` 在无写入进程时离线重算归档、检查编号、摘要链和启动记录。提供检查点时会拒绝不匹配的状态。命令返回 0 表示状态读取成功，是否完成看 `finalized`，最终判定看 `status`。`completed_archives` 包括故障轮次，不能当作通过次数。
4. 交接时复制整个目录，包括 `workspace.lock`，核对物理板号和接线。检查点与 `--confirm` 都必须匹配。每轮重新连接并核验批准配置。工作区锁防止同一目录并发采集，副本之间没有共享锁。不要同时在两份副本上续跑。
5. 完成后使用 `report.json` 的 SHA-256，即 REPORT_PIN，执行离线复核或[阈值重判](series.md)。退出码 0、1、2 分别对应通过、故障或校验失败、测量或统计越限。已有报告的目录禁止再次采集。

## 进程意外结束时

先用 `series-status run-A` 查看当前板号、预检摘要、规则摘要、已归档轮数、失败轮次及各段起始轮次。与独立保存的工单和原始文件核对，确认可信后使用返回的当前 `checkpoint` 续跑。旧检查点在进度变化后会失效。没有外部记录时，目录自身无法证明未被整体替换或回滚。不要对来源不明的工作区直接执行续跑。

每段启动前写入 `session-N.json`，记录起始轮次、主机时间和上一个检查点，最多 256 段。检查点绑定预检、规则、轮次、ZIP 链尾及全部启动记录。仅完整提交的 ZIP 算作有效轮次。未提交的 `.part` 文件在相应位置重写前会改名保留，不参与统计。中断轮可能已向仪器发出查询，恢复时会从该轮开头重采。若所有 ZIP 均已提交而最终报告缺失，恢复只重建报告。

遇到通信失败、换机或批准配置漂移时，该轮归档后停止。不能通过继续采集覆盖故障。排查后重新预检、另建工作区。单轮测量越限会保留并继续。缺失中间轮、归档被改动、编号错误或会话链不一致时拒绝续跑。

分段样本沿用整组统计规则，启动时间来自主机时钟，不能据此证明无间断运行。如果实验要求连续通电或固定采样周期，应在中断后重新开始。工具无法识别物理板卡或保证仪器状态未在断开期间发生变化。旧版 v0.18.0 已完成档案仍支持 `series-verify`。
