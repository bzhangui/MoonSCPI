# 按原位置复测临界与越限读数

板号 A 在一次测试中可能装在三个不同位置。若其中两个位置越限，一个位置刚好进入预警区，按板号合并会漏掉接触位置的差异。这里按原位置建单，保留首测和复测的独立证据。需要每个板号只复测一次时可继续用[原有复测流程](lot.md)。

## 无仪器复现

在源码目录执行。Windows 给单项脚本最后的可执行文件加上 `.exe`。单项测试使用临时目录，完整联调保留全部证据。

~~~sh
moon update
moon build --release --target native cmd/moonscpi
python scripts/confirmation_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
python scripts/integration.py
~~~

打开 `_build/demo/confirmation/moved/report-mixed/confirmation.html`。原批按 A、B、A、C、A、B 顺序采集，每个位置测两轮，每次换板都穿插样板。第一块样板也要测两轮。全批 26 轮，按以下两种方式安排复测。

| 模式 | 原位置顺序 | 样板次数 | 总轮数 |
| --- | --- | ---: | ---: |
| `review` | 3、4、5 | 4 | 14 |
| `alerts` | 3、4、5、1、2 | 6 | 22 |

先安排 REVIEW，再按需加入通过且触发 WATCH 的位置，每一组保留原顺序。位置 6 正常，两个模式都跳过。查看 `report-mixed/outcomes.csv`，留意板号 A 的三个独立结果。

| 原位置 | 板号 | 首测 → 复测 | 结果 |
| --- | --- | --- | --- |
| 3 | A | REVIEW → PASS | 本轮通过，保留首测异常 |
| 4 | C | REVIEW → REVIEW | 仍需复查 |
| 5 | A | REVIEW → WATCH | 回到合格范围，仍临界 |
| 1 | A | WATCH → REVIEW | 新增越限 |
| 2 | B | WATCH → PASS | 预警解除 |

## 从已有归档预览及重算

把已安装的 CLI 加入 PATH。以下示例使用 Bash，在仓库根目录运行。Windows 可从同一个 summary.json 取 checkpoints 下的 source 和 mixed，替换命令中的变量。

~~~sh
cd _build/demo/confirmation
src=$(python -c "import json; print(json.load(open('summary.json'))['checkpoints']['source'])")
dst=$(python -c "import json; print(json.load(open('summary.json'))['checkpoints']['mixed'])")
moonscpi lot-confirm-plan alerts moved/source "$src"
moonscpi lot-confirm-verify alerts moved/report-mixed moved/mixed "$dst" moved/source "$src"
~~~

预览返回 0，检查 order 中的 original_slot、board 和 trigger。无匹配位置时 required 为 false，计划轮数为 0，拒绝创建空工单。第二条返回 2，和预设的两处 REVIEW 一致。另有 clean、watch、hold、failed、chain 五组结果。chain 演示原位置 3 映射到补采位置 2，再映射到复测位置 1。

## 现场操作顺序

1. 从独立保管的交班记录取得原批目录及最终检查点。若发生过停测，应先[完成补采](lot-chain.md)。在以下命令的原批参数之后逐对追加补采目录和检查点，最多八次。预览时确认位置和板号，原批仍在停测时禁止建单。
2. 按[预检指南](readiness.md)重新执行 bench-ready 并人工核对仪器与配置。将返回的 sha256 作为 READY_PIN。预检记录不证明接线正确或时效有效。
3. 执行建单命令。工具会从原始归档独立重算 [WATCH 与 REVIEW](diagnosis.md)，核对台架、模板、模式和批次顺序。按每次返回的 next.slot 和 next.board 换板，使用最新 checkpoint 继续 lot-step。以下以示例样板 REF-01 演示第一次换板。

~~~sh
moonscpi lot-confirm-plan review original OLD_PIN
moonscpi bench-ready bench.json layout.json ready.json
moonscpi lot-confirm-start review ready.json READY_PIN new-lot original OLD_PIN
moonscpi lot-step new-lot CURRENT_PIN --confirm before REF-01
~~~

4. 记录复测批最终检查点 NEW_PIN。输出目录必须尚不存在。导出或迁移后复验时保持模式、来源及顺序。只有 bench-ready 和 lot-step 发起仪器通信。

~~~sh
moonscpi lot-confirm-report review results new-lot NEW_PIN original OLD_PIN
moonscpi lot-confirm-verify review results new-lot NEW_PIN original OLD_PIN
~~~

`confirmation.html` 可打印，`outcomes.csv` 用于逐位置核对，`report.json` 保存来源摘要、采集顺序、复测事件、前后余量与峰值归档引用。before.lot 从 1 开始，指向来源序列，after 对应独立的复测目录。移动时保留全部原始目录与三个输出文件。复验会逐字节检查输出。

报告返回 0 表示本次选中的位置均合格，可能仍有 WATCH。2 表示有 REVIEW。1 且有完整 JSON 表示本次停测，未闭合、失败、未测的位置列为 UNRESOLVED，不推算余量。先查台架及样板，保留停测报告。需要继续采集时，见[复测接续指南](confirmation-trail.md)。校验错误同样返回 1，仅向标准错误输出原因。复测批不能直接作为下一次确认的来源。原批与每次复测均应留存，确认报告不能作为自动放行依据。

MoonBit 库调用 `confirmation_queue(boards, findings, include_watch=true)` 可得到每个复测任务的原位置、新位置和触发原因，`ConfirmationTask::outcome` 给出前后变化。调用方负责先核验原始数据和来源。
