# 补采时再次停测，下一班从哪里接手

一批中同一块板可能多次出现。原位置 1、3、6 即使都印着 DUT-A，也要分别判断。只有读数完整、前后样板均有效且判定为 PASS 的位置才可保留。每次按原顺序补采其余位置，每个被测位置后插测一次样板。

## 无仪器复现

在源码目录执行以下命令。Windows 请给最后一行的可执行文件名加上 `.exe`。

~~~sh
moon update
moon build --release --target native cmd/moonscpi
python scripts/chain_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

单项测试使用临时目录。运行 `python scripts/integration.py` 可保留完整结果。打开 `_build/demo/lot-chain/moved/third-stop/handover.html` 查看交接单，对照同目录的 `next.csv`。这份[六位置计划](../examples/recovery-lot.json)每个位置采两轮。

| 批次 | 实际归档轮数 | 停测或完成原因 | 已通过的原位置 | 下一批计划轮数 |
| --- | ---: | --- | --- | ---: |
| original | 14 | 第四个位置后的样板越限 | 1 | 22 |
| retry1 | 10 | 第二次插测样板在第 2 轮采集失败 | 1、2 | 18 |
| retry2 | 11 | 本批第 3 个被测位置采集失败 | 1 至 4 | 10 |
| clear | 10 | 剩余两个位置及样板通过 | 全部 | 0 |

表内 45 轮包括失败轮。第三次停测后只剩原位置 5 和 6。按 `REF-01 → DUT-D → REF-01 → DUT-A → REF-01` 的顺序再采 10 轮。若此时从原批停测处重开，计划为 22 轮。仿真另有独立的 suspect 分支和连续开工样板异常分支，全部分支共归档 67 轮。

## 交接与继续采集

每次在台账中另存 CLI 返回的 checkpoint。下方的 P0、P1、P2、P3 和 READY_PIN 均须换成对应摘要。每个批次按时间顺序提供一对目录和摘要，原批放第一位。示例从原批和第一次补采都已经 STOP 的时刻开始。

~~~sh
moonscpi lot-chain handoff original P0 retry1 P1
moonscpi lot-chain-verify handoff original P0 retry1 P1
~~~

先看返回的 JSON。停测报告正常生成时返回 1 且有 JSON。若没有 JSON，请查看标准错误并处理校验失败。只有 action 为 RECHECK_BENCH 时才可以继续。检查接线、样板、量程及仪器状态，重新做[台架预检](readiness.md)，再创建全新的补采目录。

~~~sh
moonscpi bench-ready bench.json layout.json fresh.json
moonscpi lot-continue fresh.json READY_PIN retry2 original P0 retry1 P1
moonscpi lot-step retry2 START_PIN --confirm before REF-01
~~~

START_PIN 取自 lot-continue。之后每次使用最新检查点和 next 给出的 slot、board，按[换板说明](lot.md)确认实物并采集。暂停或进程中止时，先用 lot-status 检查当前工作区，仍可继续的批次按原流程恢复。只有 STOP 才能追加补采。

如果 retry2 又停测，重新生成清单，重新预检并创建第三次补采。最后一步在 clear 完成后执行。

~~~sh
moonscpi lot-chain next-handoff original P0 retry1 P1 retry2 P2
moonscpi bench-ready bench.json layout.json renewed.json
moonscpi lot-continue renewed.json NEW_READY_PIN clear original P0 retry1 P1 retry2 P2
moonscpi lot-chain final-report original P0 retry1 P1 retry2 P2 clear P3
moonscpi lot-chain-verify final-report original P0 retry1 P1 retry2 P2 clear P3
~~~

## 判读与复核

| 返回码 | action | 操作 |
| --- | --- | --- |
| 0 | PASS | 原计划所有位置通过，交现场人员复核 |
| 2 | REVIEW | 采集已完成，按 pending_slots 复核，不再追加补采 |
| 1 | RECHECK_BENCH | 排障、重新预检、按 next.csv 换板 |
| 1 | LIMIT | 已达八次补采上限，保留未完成项并转人工处理 |
| 1 | 无 JSON | 检查输入、文件、检查点、工作区锁或输出目录 |

- 交接目录含 report.json、positions.csv、next.csv 和独立可打印的 handover.html。所有输出都由原始工作区重算。历史中的批号从 1 开始，位置编号不含样板。next.csv 在不能续采时仅有表头。
- 搬移时保留全部工作区和交接目录。离线复核会检查每批原始归档、会话、模板、父批摘要、时间顺序、台架设置和四个输出。lot-chain、lot-chain-verify、lot-continue 均不向仪器发查询。
- 每次追加都校验最初和上一批的预检记录。操作者仍需保证预检是当前现场的新结果，独立保管最新摘要和全部尝试记录。工具核验给定序列，无法发现未提供的其他分支，也无法鉴别实物、校准或替代人工放行。
- 原有 [lot-recover 和 lot-merge](lot-recovery.md) 继续支持原批和一次补采。需要多次接续时，使用本文命令并始终从原批提供完整序列。
