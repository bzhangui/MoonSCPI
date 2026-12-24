# 找到临界板和越限的原始轮次

交班时先看 `diagnosis.html` 顶部的原位置列表。相同板号可能出现多次，按 `original_slot` 追踪。先核对 CHECK_BENCH 的样板或采集异常，再检查 INSPECT_BOARD 的测量结果。WATCH 提醒留意仍然合格的位置。建议只用于安排排查顺序，不能据此断定硬件故障。

## 无仪器试跑

从仓库根目录执行。单项测试会自动创建和清理仿真环境。完整联调会把结果保存到 `_build/demo`。Windows 请给下方原生程序名加上 `.exe`。

~~~sh
moon update
moon build --release --target native cmd/moonscpi
python scripts/diagnosis_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
python scripts/integration.py
~~~

打开 `_build/demo/diagnosis/moved/report-mixed/diagnosis.html`。这个例子轮流使用两个板号，每个位置测两轮。样板压降为 20 mV。均值偏差、峰值偏差和噪声增量上限分别为 2、3、1 mV。

| 原位置 | 两轮压降（mV） | 预期结果与复查线索 |
| --- | --- | --- |
| 1、2 | 21.8 / 21.8 和 18 / 18 | 均值偏差分别用到上限的 90% 和 100%，仍通过，提示 WATCH |
| 3 | 22.4 / 22.4 | 均值高 2.4 mV，超出上限 0.4 mV |
| 4 | 17 / 24 | 均值合格，第 2 轮偏高 4 mV，峰值余量为 −1 mV，噪声也超限 |
| 5 | 19.3 / 20.9 | 均值和峰值合格，噪声增量约 1.131 mV，需复查 |
| 6 | 20 / 20 | 通过，无预警 |

在 `margins.csv` 找到原位置 4、指标 drop、规则 peak。按 lot 序号进入对应批次目录，在本例中是 `moved/mixed`。核对该行 SHA-256 后打开 `sample-4/round-2.zip`。电源读回 5 V，万用表缓冲读数均为 4.976 V，两者相差 24 mV。脚本从原始响应独立计算这组压降。

## 离线导出和复验

将安装的 moonscpi 加入 PATH。在仓库根目录用下列命令重算示例。输出目录必须尚不存在。两次返回 2 表示复查结果符合预期。示例从同一目录读取检查点，正式交接时应从独立保存的交班记录取得可信检查点。

~~~sh
base=_build/demo/diagnosis
pin=$(python -c "import json; print(json.load(open('_build/demo/diagnosis/summary.json'))['checkpoints']['mixed'])")
moonscpi lot-diagnose my-report "$base/moved/mixed" "$pin"
moonscpi lot-diagnose-verify my-report "$base/moved/mixed" "$pin"
~~~

可传入已完成或已停测的原批。多次中断后按[补采顺序](lot-chain.md)追加最多八对目录和检查点，例如下方的原批与一次补采。全部搬移后保持参数顺序。命令只核对已有归档，不向仪器发查询。未完成、遗漏原批、跳过补采、检查点不匹配、替换原始轮次或改写任一输出都会被拒绝。

~~~sh
moonscpi lot-diagnose shift-report original "$original_pin" retry1 "$retry1_pin"
moonscpi lot-diagnose-verify shift-report original "$original_pin" retry1 "$retry1_pin"
~~~

| 文件 | 核对内容 |
| --- | --- |
| diagnosis.html | 可打印的位置表、当前与历史预警、停测点及各批检查点。数值为显示精度 |
| margins.csv | 每条规则的有符号偏差、限值、剩余量、前后样板、峰值轮次路径及摘要 |
| report.json | 完整数值、原位置与补采位置对应关系、连续测量失败项、失败轮次、采集和样板异常 |

只有前后样板有效且闭合的 PASS 或 REVIEW 才计算余量。均值和峰值取相对样板中心的绝对偏差，报告保留正负方向。并列峰值选最早一轮，轮号从 1 开始。噪声只计算样本标准差的正增量。余量等于上限减去实际占用量。正上限用到 90% 触发 WATCH，超过上限加 1e-9 mV 才算 OVER。零上限不做比例预警。连续测量漂移或单轮失败仍可独立触发 REVIEW。

汇总只采用各原位置的最新结果。历史异常保留在 history 中。退出码 0 表示通过，2 表示需要复查，1 且标准输出包含完整 JSON 表示停测。校验错误同样返回 1，但只在标准错误输出原因。自动化脚本须同时检查退出码与输出。

MoonBit 库用户可调用 `ScreenReference::margins`，按 mean、peak、noise 的顺序读取 `ScreenMargin`。用法见源码目录下的 `margin_test.mbt`。
