# 台架停测后怎样保留有效读数、完成补采

适用于[引导式批次](lot.md)返回 STOP 的场景。先保留原目录和独立记录的检查点，再排查接线、样板和仪器配置。不要删除故障轮、手改清单或跳过样板。操作中只有 `bench-ready` 和 `lot-step` 会向仪器发送查询。

## 无仪器复现

在源码根目录执行以下命令。Windows 可在可执行文件名后加 `.exe`。

~~~sh
moon update
moon build --release --target native cmd/moonscpi
python scripts/recovery_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

单项脚本使用本机 TCP、虚拟串口与 VISA 模拟桥，在临时目录完成检查。需要保留输出时运行 `python scripts/integration.py`，查看 `_build/demo/lot-recovery`。其中 `summary.json` 的 checkpoints 记录各批次摘要，archives 给出已提交轮数（包括失败轮）。

[仿真计划](../examples/recovery-lot.json)中，样板目标压降为 20 mV，每测两个位置插测样板。第 4 次测量后样板读数为 22 mV，与前值相差 2 mV，超过允许的 1 mV，程序停测。原批已提交 14 轮，6 个被测位置的处理如下。

| 原位置 | 板号 | 首次判定 | 操作 | 补采位置 |
| --- | --- | --- | --- | --- |
| sample-1 | DUT-A | PASS | 保留 | 无 |
| sample-2 | DUT-B | REVIEW | 重新核查 | sample-1 |
| sample-3 | DUT-A | HOLD | 样板异常，重新采集 | sample-2 |
| sample-4 | DUT-C | HOLD | 同一段受影响，重新采集 | sample-3 |
| sample-5 | DUT-D | UNTESTED | 首次采集 | sample-4 |
| sample-6 | DUT-A | UNTESTED | 首次采集 | sample-5 |

DUT-A 三次出现，三条记录分别保留。补采批次每个被测位置之后插测一次样板，共 5 个被测位置和 6 次样板测量，每组 2 轮，总计 22 轮。插测频率提高后，总轮数可能增加。

进入 `_build/demo/lot-recovery/moved`，将 STOP_PIN 和 REVIEW_PIN 分别替换为 summary.json 中的 checkpoints.source 和 checkpoints.review，再执行以下离线复核。

~~~sh
moonscpi lot-triage-verify source STOP_PIN source-list
moonscpi lot-merge-verify source STOP_PIN review REVIEW_PIN review-merge
~~~

首条返回 0。第二条返回 2，查看 `review-merge/positions.csv`，补采 sample-2 的异常应回到原 sample-3。相同原批还配有 clear、stop 和 blocked 三种独立实验，分别演示全部恢复、补采样板再次异常、补采中仪器配置异常。

## 一、交接停测现场

~~~sh
moonscpi lot-status old STOP_PIN
moonscpi lot-triage old STOP_PIN handoff
moonscpi lot-triage-verify old STOP_PIN handoff
~~~

STOP_PIN 是原工作区停测时返回的 checkpoint。第一条输出 STOP 并返回 1。后两条成功时返回 0，表示停测清单已生成或验证，报告的 status 仍为 1。若尚处于 RESUME 或 FINALIZE，先按[暂停与恢复操作](lot.md)处理。完整通过或仅有板卡偏差的已完成批次仍使用[定点复测](followup.md)。

交接时保留 handoff 下的 report.json 和 positions.csv，以及整个原始工作区。JSON 中 source.stopped_at、source.progress.reason、source.sections 和 source.progress.active 可定位停测位置、已闭合段和失败轮。只有通过有效样板核验的 PASS 位置可原样沿用。

- REVIEW 表示有效读数需复核。HOLD 表示所在段的样板未通过核查。
- PENDING 表示读数已存档，但尚未获得有效的收尾样板。FAILED 表示该被测位置的采集失败。若故障发生在样板位置，停测点记录在 stopped_at，前面未闭合的样本保持 PENDING。
- UNTESTED 表示尚未到达的位置。清单中的 COLLECT 要求首次采集，RECHECK 要求重新测量。

## 二、排障后重新预检并采集

~~~sh
moonscpi bench-ready bench.json layout.json fresh.json
moonscpi lot-recover old STOP_PIN fresh.json READY_PIN recovery
moonscpi lot-status recovery CHECKPOINT_0
moonscpi lot-step recovery CHECKPOINT_0 --confirm before REF-01
moonscpi lot-step recovery CHECKPOINT_1 --confirm sample-1 DUT-B
~~~

用本次[预检](readiness.md)得到的 SHA-256 替换 READY_PIN。程序重放原始证据，核对预检文件摘要、仪器计划、通信布局、身份和设置。读取项中数值相同的 10 与 1.0E1 等价。布局或测量方法变化时另开独立工单。预检内容相同时摘要可以相同，仍需操作员保证预检在排障后执行。

新计划的 recovery_of 绑定原停测检查点。每次只推进当前确认的位置，自动沿用原轮数、间隔、指标和限值。必须按最新 checkpoint、next.slot 和实际标签逐次确认，不能照抄示例板号。可使用 `--rounds 1` 暂停并交接。未经核实的工作区不要续跑。

## 三、合并与复核

~~~sh
moonscpi lot-merge old STOP_PIN recovery LAST_PIN combined
moonscpi lot-merge-verify old STOP_PIN recovery LAST_PIN combined
~~~

LAST_PIN 为补采完成或再次停测时的检查点。输出目录须为新目录。程序依据两批原始 ZIP、会话记录及外部检查点重算，验证来源、时间先后、计划和模板。两批的报告分别保存在 source 和 recovery 中，逐位置保留 original、latest 和 decision。pending_slots 始终指向原工单中的位置。

| 返回码 | 判定 |
| --- | --- |
| 0 | 每个原位置均有有效通过结果 |
| 2 | 仍有需复核的板，按原位置查看异常 |
| 1 | 再次停测时输出 JSON，未有效完成的位置为 HOLD。输入、证据或输出校验出错时仅输出诊断 |

补采再次停测时保留双方证据，从原停测批次重新预检并创建另一个补采目录。当前只合并原批和一次补采，不能串接多层补采或拼接多次尝试中的最优读数。搬移后需保留两个完整工作区、结果目录和独立保管的检查点。设备时间、实物身份、校准与最终放行仍由现场人员负责。
