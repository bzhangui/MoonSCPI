# 复测中断后如何接班

适用于[按原位置复测](confirmation.md)已经停测的工单。例子中，操作员在样板漂移、采集失败之后交班。接班人需要知道换哪块板、还要测多少轮，以及此前已有的越限是否仍需处理。

## 先区分暂停和停测

- 进程中止或只采了部分轮次时，先用 `lot-status` 核对工作区和独立保存的检查点。尚未进入 STOP 的批次在原目录用 `lot-step` 继续，见[逐次换板](lot.md)。
- 首测中断时先按[补采指南](lot-chain.md)处理。首测和补采的目录及检查点属于来源序列。
- 复测进入 STOP 时，用本页的 `lot-confirm-resume`。合格样板之间已经确认的 PASS、WATCH 和 REVIEW 都保留。只重新测量未确认的位置。通用 `lot-continue` 的计划规则不同，不能接到这份复测记录里。

## 无仪器复现

在仓库根目录运行。Windows 请给单项测试最后的程序名加上 `.exe`。单项测试使用临时目录。完整联调会保留工单和报告。

~~~sh
moon update
moon build --release --target native cmd/moonscpi
python scripts/confirmation_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
python scripts/integration.py
~~~

进入 `_build/demo/confirmation/moved`。先看 `trail-third/handover.html` 和 `trail-third/next.csv`，再看 `trail-finish/handover.html`。板号 A 对应三个原位置，不能合并。

| 目录 | 新增归档轮数 | 本批发生的事 | 剩余原位置 | 下一批轮数 |
| --- | ---: | --- | --- | ---: |
| interrupted | 14 | 位置 3 越限，4 通过，5 后面的样板异常 | 5、1、2 | 14 |
| resume1 | 7 | 5 临界，1 采集失败 | 1、2 | 10 |
| resume2 | 5 | 1 已采集，紧随的样板采集失败，读数尚未确认 | 1、2 | 10 |
| finish | 10 | 1、2 均通过 | 无 | 0 |

共归档 36 轮，包含失败轮。第三次停测后只需按 REF-01、A、REF-01、B、REF-01 换板，每次两轮。从头执行全部五个复测位置需 22 轮。最后一批虽通过，整体仍返回 2，原位置 3 的越限和 5 的临界提示都保留。

### 用保留的仿真证据重算

以下 Python 示例在仓库根目录运行，需先将 moonscpi 加入 PATH。示例从 summary.json 取检查点方便复现。现场应使用独立保存的检查点。

~~~python
import json
from pathlib import Path
import subprocess

root = Path("_build/demo/confirmation")
pins = json.loads((root / "summary.json").read_bytes())["checkpoints"]
def pair(name):
    return [str(root / "moved" / name), pins[name]]

args = [*pair("source"), "--runs", *pair("interrupted"), *pair("resume1"), *pair("resume2")]
stop = subprocess.run(["moonscpi", "lot-confirm-status", "alerts", *args], capture_output=True)
assert stop.returncode == 1 and json.loads(stop.stdout)["next_rounds"] == 10
result = subprocess.run(["moonscpi", "lot-confirm-close-verify", "alerts",
                         str(root / "moved/trail-finish"), *args, *pair("finish")], capture_output=True)
assert result.returncode == 2 and json.loads(result.stdout)["review_slots"] == ["sample-3"]
~~~

## 台架操作

沿用第一次复测时的模式 `review` 或 `alerts`。在 `--runs` 左边按时间给出原批和所有补采批次，右边给出第一次复测和每次续测。每组都由目录及其最终检查点组成，不能跳过中间批次。示例中的大写占位符需换成对应摘要。

~~~sh
moonscpi lot-confirm-status alerts source SRC_PIN --runs attempt1 PIN1
moonscpi lot-confirm-close alerts handover source SRC_PIN --runs attempt1 PIN1
moonscpi bench-ready bench.json layout.json ready.json
moonscpi lot-confirm-resume alerts ready.json READY_PIN attempt2 source SRC_PIN --runs attempt1 PIN1
moonscpi lot-step attempt2 CURRENT_PIN --confirm before REF-01
~~~

先查看停测原因，排查接线、样板和仪器，再按[预检指南](readiness.md)核对新预检。READY_PIN 取自这次预检。建单后按 next.slot 和 next.board 逐次换板，使用最新检查点。只有 bench-ready 和 lot-step 会发起仪器通信。续测命令从原始证据重建计划，核对所有前序配置、规则模板、时间边界和位置顺序，不读取编辑过的换板表。

~~~sh
moonscpi lot-confirm-close alerts results source SRC_PIN --runs attempt1 PIN1 attempt2 PIN2
moonscpi lot-confirm-close-verify alerts results source SRC_PIN --runs attempt1 PIN1 attempt2 PIN2
~~~

`close` 可以在每次 STOP 或完成时导出到新目录，不改变工单。迁移时带齐两个序列的工作目录和以下四个文件。

- `handover.html` 显示换班摘要、历次位置、异常及检查点。
- `history.csv` 每个位置每次尝试一行，保留未确认和已确认的记录。
- `next.csv` 给出下一批样板和被测板顺序。已完成或达到上限时仅含表头。
- `report.json` 保留首测详情、各次样板和采集异常、峰值归档引用与接续计划。planned_rounds 指第一次复测计划，archived_rounds 包括全部复测及续测的已归档轮次，next_rounds 为下一批计划。

状态、导出和复验返回 0 表示选中位置均合格，可能仍有 WATCH。2 表示完成且有 REVIEW。1 并输出完整 JSON 表示尚有未确认的位置，RECHECK_BENCH 表示须重新检查台架，LIMIT 表示已经续测八次，须人工处置。校验失败同样返回 1，但只在标准错误输出原因。续测建单成功返回 0。

同一序列的摘要只能验证本次提供的记录。操作员仍需确认实体板号、预检时效及交班记录是否完整，保留所有分支。软件不会自动批准放行。
