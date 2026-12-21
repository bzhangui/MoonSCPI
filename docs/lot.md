# 引导式批次采集和复测

同一块板可能在工单中出现两次，同一块样板也要多次插测。每次换板前，操作员核对实物标签和工单位置。程序核对批次摘要、已存证据、位置和板号，选取对应规则并写入固定目录。每条 `lot-step` 最多推进一个位置，换板后再发下一条命令。

## 没有仪器时复现

在仓库根目录使用 [README](../README.md) 的工具链。Windows 下可为可执行文件加上 `.exe` 后缀。

~~~sh
moon update
moon build --release --target native cmd/moonscpi
python scripts/lot_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

脚本在临时目录启动本机 TCP、虚拟串口和 VISA 模拟桥，完成后清理目录。需要留存证据时运行 `python scripts/integration.py`，查看 `_build/demo/lot`。仿真不连接外部仪器。

[示例计划](../examples/lot.json) 每两次采集插入一次样板，按下表操作。脚本使用两轮采集规则，共 12 轮。DUT-A 第一次压降为 16 mV，样板为 20 mV。示例允许均值偏差 2 mV。

| 位置 | 实物标签 | 操作提示 |
| --- | --- | --- |
| before | REF-01 | 核查开工样板 |
| sample-1 | DUT-A | 保留第一次异常读数 |
| sample-2 | DUT-B | 两块板均等待样板确认 |
| check-2 | REF-01 | 第一段闭合，DUT-A 列入复核 |
| sample-3 | DUT-A | 再次采集，即使通过也保留第一次异常 |
| after | REF-01 | 完成末段，整批返回 2 |

将 summary.json 中 checkpoints.main 和 checkpoints.repeat 分别代入下方 MAIN_PIN 和 REPEAT_PIN。在 `_build/demo/lot/moved` 内执行。首条返回 2，第二条返回 0。原始记录保留在 main-results/result/samples.csv，复测只安排 DUT-A，前后各测一次样板，共 6 轮。comparison/outcomes.csv 保留 PASS_AFTER_REVIEW。

~~~sh
moonscpi lot-verify main MAIN_PIN main-results
moonscpi lot-verify repeat REPEAT_PIN repeat-results
~~~

## 建立独立工单

1. 按[台架预检指南](readiness.md)生成 approved.json，核对型号、序列号、端点和回读配置，独立留存 READY_PIN。示例仪器身份和阈值用于仿真，实际使用需按台架重新配置。
2. 依据[分段指南](interval.md)填写 v2 计划并运行 `moonscpi screen-order examples/lot.json`，核对顺序，记录 plan_sha256 作为 PLAN_PIN。1 至 32 次被测板采集，最多 65 个位置。
3. 复制[连续测量规则](../examples/series.json)为 rules.json，设置轮数、间隔及各指标限值。模板中的 board 由程序逐位置替换，其他规则固定。独立记录原文件的 SHA-256 作为 RULES_PIN。PowerShell 可用 `(Get-FileHash rules.json -Algorithm SHA256).Hash.ToLowerInvariant()`，Linux 可用 `sha256sum rules.json`。
4. 使用本机可信的新目录。以下大写摘要占位符均替换为实际小写十六进制值。任何内容或换行变化都可能改变文件摘要。

~~~sh
moonscpi lot-init approved.json READY_PIN examples/lot.json PLAN_PIN rules.json RULES_PIN lot-A
moonscpi lot-status lot-A CHECKPOINT_0
moonscpi lot-step lot-A CHECKPOINT_0 --confirm before REF-01 --rounds 1
moonscpi lot-step lot-A CHECKPOINT_1 --confirm before REF-01
moonscpi lot-step lot-A CHECKPOINT_2 --confirm sample-1 DUT-A
~~~

初始化及每次操作输出 JSON。把本次 checkpoint 独立保存，作为下一步的 CHECKPOINT。不要直接把程序输出的板号当实物输入。核对位置后手动输入或用扫码枪输入当前板号，大小写和符号必须一致。按 next 继续操作，直到 FINISH 或 STOP。可在命令末尾加入 `--timeout-ms 3000`。只有 lot-step 可向台架发查询，其他五条 lot 命令只处理本地文件。

## 读懂状态并交接

| action | 处理方式 |
| --- | --- |
| COLLECT | 确认 next.slot 和 next.board，开始该位置 |
| RESUME | 确认接线和板号未变，按 next_round 续跑。若 active.paused 为真，先核实并移除对应位置的 PAUSE 文件 |
| FINALIZE | 轮次已全部归档或故障轮已提交，报告尚未写完。再次确认同一位置，只补报告，不发查询 |
| STOP | 开工样板异常、闭合段样板异常或采集故障。检查 reason、hold_boards 和 active，停止换板 |
| FINISH | 所有位置齐全，按 screen_status 查看判定并导出 |

- pending_samples 列出尚未取得收尾样板的采集位置。整批未完成时 screen_status 为空，已闭合段的 review_boards 仍可查看。archived_rounds 含已归档的失败轮次，remaining_rounds 表示原计划尚未归档的数量。
- lot-step 返回 3 表示暂停，0 表示本次推进成功或整批通过，2 表示整批存在需复核的板。STOP 返回 1 并输出 JSON。参数、文件或摘要错误返回 1 并输出错误信息。lot-status 成功读取时返回 0，STOP 时返回 1。
- 停电或进程被终止时，先执行 `moonscpi lot-status lot-A`。核对外部记录、工作区、板号和已提交的轮次后，才可使用重算的检查点。中断轮次可能已发出查询，未提交的轮次会重采。移动证据时保留整个目录，包括锁和中断记录。详见[交接指南](handover.md)。
- 首次样板不合格或中途 STOP 后不能跳过该位置继续，保留原批次排查，再按[停测与补采指南](lot-recovery.md)建立补采工单。只有收尾样板异常且所有位置完整时仍可导出 HOLD 结果。通信失败的归档可按[连续测量指南](series.md)单独复核。

## 导出、复测和离线重算

~~~sh
moonscpi lot-finish lot-A FINAL_PIN result-A
moonscpi lot-verify lot-A FINAL_PIN result-A
moonscpi lot-retest lot-A result-A/index.json INDEX_PIN new-ready.json NEW_READY_PIN lot-B
~~~

前两条用最终检查点核验。导出目录必须是新目录，内含 index.json 和 result 下的 report.json、samples.csv、retest.csv。输出的 index_sha256 作为 INDEX_PIN 独立留存。两条命令均按整批判定返回 0、2 或 1。校验失败时查看标准错误，不要将其当成有效判定。

复测前重新预检。lot-retest 从可信索引和原始 ZIP 重算异常，继承轮数、间隔、阈值和仪器要求，同一板号合并一次，每块板后插测样板。原批无异常时拒绝创建复测批次。用 lot-step 逐次确认采集，再执行以下命令。B_PIN 是复测的最终检查点，B_INDEX 是复测导出索引的摘要。

~~~sh
moonscpi lot-finish lot-B B_PIN result-B
moonscpi retest-compare lot-A result-A/index.json INDEX_PIN lot-B result-B/index.json B_INDEX comparison
moonscpi retest-verify lot-A result-A/index.json INDEX_PIN lot-B result-B/index.json B_INDEX comparison
~~~

[两批对照说明](followup.md)列出了每种结果的含义。原批工单、索引和复测批次需一起留存。各命令按原始证据重算，大批次耗时会随已有轮次增加。

工作区锁只保护同一目录。避免同时使用副本、底层 series 命令或其他程序操作同一台架。主机时间需可信。检查点用于发现变化，不能证明没有整体回滚，无法替代外部审批、实物识别、仪器校准和现场接线检查。
