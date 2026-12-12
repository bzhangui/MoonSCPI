# 多板多工况批次工单

把同一电源轨在多个样板和输入档位上的重复测量拆成独立采集点。每点联合使用电源、万用表和示波器。示例覆盖 A01、A02 两块 R1 板，输入目标 4.75 V、5.00 V、5.25 V，每档三轮。数据和端点均可用本机 TCP 仿真复现。[批次计划](../examples/matrix-5v.json)

## 建立批次并采集

1. 准备 `moonscpi-bench-layout-v1` 端点文件，填写 `supply`、`meter` 和 `scope` 的主机和端口。将计划内的身份、通道与回读条件和台架接线核对。示例电源的 `VOLT?` 回读范围随档位改变，电压采集用 `MEAS:VOLT?`。板号、硬件版本与接线由操作员或调用系统登记。项目会以只读查询核验仪器，工况切换由操作员或外部系统完成。[端点格式](multi-instrument-bench.md)
2. 初始化时复制计划和端点文件，并检查各工况的端点覆盖。用顺序明确的板号、工况 ID 和轮次选择采集点。每个工况至少配置一项预检，实际使用时应为不同档位指定可区分的回读约束。
3. 进程中断后，查看批次状态并重新执行尚未完成的采集点。已经提交的轮次会返回原结果。对已完成点执行定点复测会追加尝试并保留原记录，每点至多四次尝试。工作目录中的计划、端点和证据应随工作区保留。

~~~sh
moonscpi matrix-init examples/matrix-5v.json bench-layout.json lot-r1
moonscpi matrix-record lot-r1 A01 low 1 --confirm low --timeout-ms 3000
moonscpi matrix-status lot-r1
moonscpi matrix-retest lot-r1 A01 low 1 --confirm low
~~~

采集前会校验 `--confirm` 与计划点，并等待全部角色通过仪器身份和配置回读。任何角色在预检中失败都会阻止联合采集。工作区有独占锁，单轮尝试通过同目录原子改名提交。最新已提交的尝试进入统计，历史尝试及其哈希链接留在证据中。有效测量按板号、硬件版本、工况和指标统计样本数、中位数、最大值和极差。单轮越限仍判定该点失败。未完成或预检失败的点使整批结果为 1，全部完成且发生测量越限为 2，全部通过为 0。

## 封包与离线门禁

~~~sh
moonscpi matrix-pack lot-r1 lot-r1.zip
moonscpi matrix-verify lot-r1.zip
moonscpi matrix-gate approved.zip lot-r1.zip --baseline-sha256 APPROVED_SHA256 --junit matrix-gate.xml
~~~

审核人确认每点均通过后，可以批准该 ZIP 的 SHA-256 并在可信配置中记录。后续批次使用相同计划文件，可按台架更换端点布局。分析门禁逐点比较配置、压降和纹波。回归退出 2，缺项、配置不可比或证据错误退出 1，通过退出 0。门禁还会为每个点写出 JUnit 结果。

ZIP 包含完整计划、布局、各轮原始交互、尝试历史、JSON、统计 CSV 和 JUnit。搬移后可用 `matrix-verify` 检查哈希、轮次绑定及尝试链，并从原始响应重算报告。验证成功时退出 0，报告的 `status` 表示实测结论。内部哈希用于完整性验证，批准的外部 SHA-256 用于识别基线版本。保留受信的归档哈希可验证整个 ZIP 的来源副本。

## 本机仿真复现

在源码根目录运行以下命令。测试使用 Python 标准库模拟三个独立的 TCP 端点，计划解析、采集、检查点、统计和证据验证均由 MoonBit 实现。

~~~sh
moon build --release --target native --deny-warn cmd/moonscpi
python scripts/integration.py
~~~

在 `_build/demo/matrix-work-order/` 查看 18 轮结果和故障证据。测试覆盖工况确认错误、仪器回读错档、单轮越限、真实进程中止后续跑、定点复测、搬移后离线重算，以及拒绝篡改和交换轮次的证据。台架联调时可替换端点和查询计划。
