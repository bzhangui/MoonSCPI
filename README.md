# MoonSCPI

MoonSCPI 是用 MoonBit 编写的台架仪器采集工具。把 SCPI 查询、采样次数和允许范围写进 JSON 计划，就能在调试、实验教学和回归测试中复用同一套测量步骤。原生 TCP、串口与 VISA 桥接采集可归档计划、原始响应与 JSON／CSV 报告。CI 门禁可按板卡型号、硬件修订和仪器固件匹配已批准基线。混合工单可跨台架采集，保留可离线复验的原始证据与 HTML 报告。

## 无仪器快速体验

安装 [MoonBit 工具链](https://www.moonbitlang.com/download/) 和本机 C 编译器后，在仓库根目录执行。每轮演示请使用新的输出目录。

```sh
moon run --release --target native cmd/moonscpi -- demo review-output
moon run --release --target native cmd/moonscpi -- demo-verify review-output
```

打开 **`review-output/index.html`** 看波形与逐项判定。两次输出均应含 `"passed":7`。其中三项采集正常，另外四项按预期识别出越限、错仪器、超时和截断。移动整个目录后，将第二条命令里的路径换成新位置即可重算。无需编译时可下载[原生工具包](docs/reviewer-demo.md)。

![MoonSCPI 本机仿真报告，含五点波形、七项判定与原始证据链接](docs/demo-report.png)

## 复验导航

| 想验证什么 | 从哪里开始 | 重点看什么 |
| --- | --- | --- |
| 没有仪器能否复现 | [七项演示](docs/reviewer-demo.md) | 5.23 V 超过 5.1 V 上限，退出码 2，原始响应保留 |
| 一次读取多条数据 | [缓冲读数](docs/buffered-readings.md) | 身份核验和三次电压读数 |
| 多台仪器一起采集 | [多仪器工单](docs/multi-instrument-bench.md) | 对照电源、万用表与示波器，复核压降和纹波 |
| 复测中断后如何接班 | [接续示例](docs/confirmation-trail.md) | 三次停测后只补 10 轮，保留原位置 3 的越限 |
| 检查可复现性 | [双平台 CI](https://github.com/bzhangui/MoonSCPI/actions/workflows/verify.yml) · [Mooncakes](https://mooncakes.io/docs/bzhangui/moonscpi) | Debug 与 Release 四后端、原生仿真和独立消费项目 |

以上结果来自软件仿真。接入实机前请按仪器手册核对模板、接线、量程和通道。

**v0.29.0 升级说明**　使用 rc3 编译。通过构造函数及方法使用 `Plan`、`Decoder` 和 `Tolerances`。内部类型 `ConfigurationCheck`、`Profile` 和 `PlannedStep` 不再可从包外引用。新版演示目录使用 v2 格式，保留 v1 的离线验证入口。

**v0.29.1 修正**　复核演示与批次时，逐条检查会话身份、故障信息、查询计数和时间顺序。非零数值下溢为零会报错。读数对比在容差边界按 Double 的最短往返十进制表示计算，5.000 V 与 5.001 V 在 0.001 V 容差内，零容差仍要求数值相等。改变波形编码或缩放约定会报告 `acquisition_changed`。使用旧版生成的对比包如果涉及这些边界，需保留原件并从原始会话重新生成对比结果。

**v0.29.2 波形判定**　波形上下限均包含端点。例如原始码 120、参考码 100、增量 0.01 V、原点 4.9 V 时，结果为 5.1 V，恰好达到上限仍合格。临界点使用系数和限值的最短往返十进制表示，以整数精确比较，不放宽限值。支持通用和 Rigol 两种换算公式。[回归测试](waveform_limits_test.mbt)逐项验证 10 组参数的 2,560 个采样点，另覆盖负刻度、有符号波形和零边界。若旧归档包含受影响的临界点，请保留原始记录，用 `moonscpi replay plan.json trace.json` 重新判定并单独保存报告。旧版生成的判定和摘要可能与新结果不同。

**v0.29.3 联动读数与容差**　压降按 V、mV 统一单位后比较两组均值，保留各自的样本数。纹波由原始码跨度和增量计算，直流偏置不影响峰峰值。按输入 Double 的最短往返十进制值进行整数运算，显示值才转换为 Double。例如 5.001 V 和 4,951 mV 的压降为 50 mV，上限 50 mV 时通过；从 20 mV 变到 30 mV，在 10 mV 容差内。仅修改合格限值不会改变波形电压。单机、联动和矩阵计划均拒绝下溢为零的非零限值。旧版演示和联动归档按记录的版本复核，重新测量请使用新版。运行 `moon test --target all` 可复现上述边界测试。

**v0.29.4 时间轴与证据校验**　波形按十进制首点与步长逐点比较，等价的触发参数可对齐。即使大时间原点下显示的秒数相同，采样间隔或触发位置的真实变化也会报告 `time_changed`。历史证据先按原版本核对，再按当前规则从原始数据重算门禁。连续采集和筛查拒绝非零下溢。批次汇总、会话与原始响应不一致时拒绝回放、对比和打包。

**库调用迁移**　`Report.readings` 现为 `Array[Sample]`，保留原有字段，通常可直接使用类型推断。显式标注数组类型时请改为 `Array[@scpi.Sample]`。手工构造的 `Reading` 仍可传给 `compare_readings`。只需显示字段时可调用 `sample.to_reading()`，波形对比请保留原始 `Sample`。`moon test --target all` 覆盖独立边界用例和 480 组跨版本比较。

**v0.29.5 批次归属和通信修复**　批次采集时将板号、顺序、批次开始时间、清单、计划和原始响应绑定到会话，完成标记记录每份会话的摘要。错放的会话或响应会在打包前被拒绝。旧版多板记录仍可离线复算，独立候选缺少采集时的关联记录时不能据此判定通过。CR 模式支持分片 CRLF，过长的配置错误保留原始响应并缩短诊断。使用旧证据前请阅读上文的复验导航和 docs/replay-and-compare.md。

在仓库根目录构建 release 原生 CLI 后，执行 `python scripts/review_checks.py`。脚本复验 34 项独立检查、现场生成的模拟批次及 9,800 个波形点。测试仅连接本机回环地址。

## 构建和复现

需要 [MoonBit 工具链](https://www.moonbitlang.com/download/)，基准版本为 `moonc v1.0.0-rc3+59b6157b9`。原生构建在 Windows 使用 MSVC 或 clang-cl，在 Linux 使用 GCC 或 Clang。模拟联调脚本使用 Python 3.10 或更新版本的标准库。

```sh
moonc -v
moon update
moon build --release --target native cmd/moonscpi
python scripts/integration.py
```

联调脚本启动本机模拟仪器、虚拟串口和 VISA 模拟桥。运行成功后，`_build/demo` 包含四个仪器场景的证据、基线门禁的 JUnit 示例和 `work-order/` 下的混合工单报告。

| 示例计划 | 运行结果 |
| --- | --- |
| [示波器](examples/scope.json) | 读取波形前导和二进制样本，按采样间隔、参考点及幅值系数还原 5 个时间／电压点 |
| [数字万用表](examples/dmm.json) | 连续 3 次 `READ?`，得到 5.001、4.999、5.000 V，逐次对上下限判定 |
| [数字万用表缓冲读数](examples/dmm-buffered.json) | 一次 `FETC?` 接收三条电压，核验仪器完整身份，并逐值判定 |
| [直流电源](examples/power.json) | 读回 4.98 V 和 0.25 A。异常测试把电流改成 0.80 A，CSV 保留两项读数，进程返回 2 |
| [Keysight E36300 通道读回](examples/keysight-e36300.json) | 按型号核验身份，查询指定通道的电压和电流，归档同一次运行的计划、读数、判定和原始响应 |

## 在 MoonBit 项目中使用库

在独立项目根目录运行 `moon add bzhangui/moonscpi`，在示例包的 `moon.pkg` 中添加测试导入 `import { "bzhangui/moonscpi" @scpi, } for "test"`。用于正式代码时去掉 `for "test"`。下面的 `meter_test.mbt` 直接用原始响应验证电压读数，无需网络和仪器。

```moonbit
///|
test "replay one voltage" {
  let text =
    #|{"name":"meter","steps":[{"kind":"scalar","name":"V","query":"READ?","min":4.9,"max":5.1}]}
  let plan = @scpi.Plan::parse(text)
  let requests = plan.requests()
  let trace : @scpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"ACME,Meter,1,1.0\n", },
      { request: requests[1], bytes: b"5.001\n", },
    ],
    failure: None,
  }
  let report = plan.evaluate(trace)
  assert_eq(report.status(), 0)
  assert_eq(report.readings[0].value, 5.001)
}
```

运行 `moon test --target all` 验证库。将响应和读数断言中的 5.001 都改成 5.23 时，应将预期状态改成 `2`，读数仍会保留。若只使用命令行，在空目录执行 `moon install bzhangui/moonscpi/cmd/moonscpi --bin ./bin` 安装注册表最新版，运行 `./bin/moonscpi --version` 确认版本。

## 安装和使用

在源码目录执行 `moon install ./cmd/moonscpi --bin ./_build/bin` 可安装 CLI。将安装目录加入当前终端的 PATH 后执行下方命令。源码目录也支持使用 `moon run --target native cmd/moonscpi --` 后接相同参数。Windows 和 Linux 原生包由 CI 构建，可直接解压运行。已发布的版本以 [Mooncakes 版本页](https://mooncakes.io/docs/bzhangui/moonscpi)为准。

安装或解压本版本后，可以直接运行七个内置仿真用例。Windows 在 PowerShell 中将命令名替换为 `./moonscpi.exe`，Linux 在解压目录使用 `./moonscpi`。

```sh
moonscpi demo review-output
moonscpi demo-verify review-output
```

仿真在本机运行，覆盖三类仪器的正常读数以及越限、身份不匹配、超时和波形截断。操作步骤和证据字段见[原生仿真验收指南](docs/reviewer-demo.md)。

```sh
moonscpi check examples/scope.json
moonscpi check examples/dmm-buffered.json --json
moonscpi replay examples/scope.json _build/demo/scope.trace.json --csv
moonscpi replay _build/demo/keysight-e36300/plan.json _build/demo/keysight-e36300/trace.json
```

连接实机前，按仪器手册设置通道、触发、测量模式及波形传输格式。复制示例计划，将 `expected_idn_prefix` 改为实机返回的品牌和型号前缀，并调整查询、单位和上下限。以下命令中的 IP 和端口须替换为仪器的原始 SCPI TCP 端点。

```sh
moonscpi run bench.json 192.0.2.10 5025 --timeout-ms 3000 --output-dir _build/bench-001
moonscpi capture bench.json 192.0.2.10 5025 > bench.trace.json
moonscpi replay bench.json bench.trace.json
```

通用计划支持 `scalar`（单个数值，可重复采样）、`scalar-list`（一次查询读取定量的逗号分隔数值）和 `waveform`（Keysight InfiniiVision 风格十字段前导加定长二进制块）。连接后首先发送 `*IDN?`。可用 `expected_idn` 锁定完整身份，并用 `check --json` 离线核对发送顺序和预期响应类型。缓冲采集与本机仿真的步骤见[缓冲读数指南](docs/buffered-readings.md)。

通用计划使用单条无参数查询。E36300 模板额外接受结构化的 `channel`，由 MoonBit 生成指定通道查询，详见 [E36300 使用指南](docs/e36300.md)。

文本支持 LF／CRLF，波形支持 8／16 位有符号或无符号、双字节大小端及三种结束符。默认对连接及每条请求分别设 3 秒超时。计划最多 64 步、256 次查询，响应上限为 16 KiB 文本或 1 MiB 二进制载荷，完整记录上限为 4 MiB，单份报告最多 20 万条数据点。

`run --output-dir` 接受父目录已存在的新目录。它写入 `plan.json`、`trace.json`、`report.json` 和 `report.csv`，最后写出 `session.json`。会话文件记录版本、起止时间、已核验的仪器身份、计划查询数、已记录响应数与结果。越限和通信失败都可以归档，记录保留已经收到的完整响应。目录已有文件或目录已存在时，运行会在连接仪器前失败。验收时以完整的 `session.json` 判断归档是否写完。

退出码 `0` 表示成功，`1` 表示计划、归档、连接、协议或解析错误，`2` 表示有数据越限。错误报告保留已经解析的读数。`capture` 判断采集是否成功，`run` 和 `replay` 还会执行测量值判定。回放检查查询顺序和帧类型，支持读取 v0.1.0 的原始记录，并用调整过的上下限重新判定。

## 批量台架回归

复制[三板清单](examples/batch-three-boards.json)为 `boards.json`，填入每块板的编号及其台架仪器端点。准备一份同批次共用的 `bench.json` 测量计划，在新目录中执行批次。

```sh
moonscpi batch bench.json boards.json _build/lot-001 --timeout-ms 3000
moonscpi replay _build/lot-001/board-001/plan.json _build/lot-001/board-001/trace.json --csv
```

每块板独立归档。板卡超时或越限后，批次继续执行后续板卡。完整批次会生成 `junit.xml` 和 `summary.json`。完整配置、退出码优先级与报告示例见[批量使用指南](docs/batch.md)。

## 整批回放与基线对比

运行联调脚本后可使用以下命令。输出目录使用新名称。

```sh
moonscpi batch-replay _build/demo/batch _build/replayed-batch
moonscpi batch-diff _build/demo/diff-baseline _build/demo/diff-current _build/compared-batch --tolerances examples/tolerances.json
```

整批回放重新生成每块板的报告和批次 JUnit。基线对比按板卡、测量步骤与样本索引对齐，输出读数差、判定变化和不可比原因。仿真示例包含超时，因此这两条命令都预期返回 `1`，并保留完成的报告。[离线回放与对比指南](docs/replay-and-compare.md)

## 交接验收证据

从两批完整采集归档创建 ZIP。接收方只需把 ZIP 及 MoonSCPI CLI 放到自己的工作目录，即可校验、复算并可选解包。

```sh
moonscpi bundle _build/demo/diff-baseline _build/demo/diff-current _build/lot-evidence.zip --tolerances examples/tolerances.json
moonscpi bundle-verify _build/lot-evidence.zip --extract _build/verified-evidence
```

每个文件在清单中记录相对路径、字节数和 SHA-256。校验同时用两批原始响应重算对比报告。成功时退出码为 `0`，原批次判定另在 `diff_status` 中给出。[证据包使用指南](docs/evidence-bundle.md)

## CI 回归门禁

联调脚本生成候选证据后，可按板卡与硬件修订使用仓库的基线目录。门禁从候选原始响应复算仪器厂商、型号和固件，与板卡信息一同匹配批准记录。报告文件使用新名称。

```sh
moonscpi bundle-gate _build/demo/gate/catalog-regular.zip --catalog examples/baseline-catalog.json --board-model RailBoard --hardware-revision A --junit _build/catalog-checked.xml
```

门禁退出码 `0` 表示通过，`2` 表示回归，`1` 表示证据、配置或可比性问题。JSON 和 JUnit 记录通过策略核验的目录项与基线指纹。两套可复现配置、批准步骤和接入边界见[基线目录使用指南](docs/baseline-catalog.md)。

已有固定指纹的流水线也可在 PowerShell 中使用原命令。

```powershell
$approved = (Get-Content -Raw examples/approved-baseline.sha256).Trim()
moonscpi bundle-gate _build/demo/gate/pass.zip --baseline-sha256 $approved --junit _build/demo/gate/checked.xml
```

固定指纹的计算和 JUnit 判定规则见[基线批准与 CI 接入指南](docs/ci-gate.md)。

## 混合工单与离线报告

一份[工单](examples/work-order.json)可为不同台架配置各自的批准基线，并记录待测件序列号与固件版本。假设已运行本机仿真，可直接用下列命令核验混合工单，打开 `_build/demo/work-order/report.html` 查看结果。

```sh
moonscpi job-verify _build/demo/work-order --catalog examples/baseline-catalog.json
```

仿真工单预期有 2 块通过、1 块回归、1 块超时、1 块身份不匹配，离线命令会输出汇总并返回 `1`。接入台架后的只读 `probe`、`job-run` 和证据交接方法见[工单验收指南](docs/bench-job.md)。

## 断点续测与批量验收

持续运行的工单可用 `job-start` 创建工作区，`job-resume` 续测，`job-retest` 定点复测。同一端点串行，不同端点限并发。快照生成 JUnit 和完整尝试历史，支持整包交接和跨工单对比。仿真会在 `_build/demo/recovery/` 写出可复验的样例。[续测与交接指南](docs/recoverable-jobs.md)

## 团队接入

`lab-pack` 和 `lab-check` 用于交接并预检完整台架配置。`simulate` 提供电源、万用表与示波器的本机 TCP 仿真。`baseline-review` 和 `baseline-promote` 核对候选读数、计划与容差，记录审批并保留历史。`job-trend` 汇总已核验的多份工单。完整仿真与原生包复现见[台架团队使用指南](docs/team-workflow.md)。

## 配置核验与超时诊断

计划可以在仪器身份确认后回读量程等配置，核验通过才发送测量查询。批次对比及工单门禁将配置不符或变化列为不可比，并指出相关字段。可为慢查询单独设置超时，为整个连接和采集设置总时限。原生 CLI 的 `demo-config` 可在本机运行八个工单场景，生成原始响应、报告和离线证据。[配置核验与复现指南](docs/configuration-work-order.md)

## 多仪器协同验收

`bench-check` 校验角色和端点，`bench-run` 在全部仪器通过联合预检后采集，用电源、万用表和示波器验收电源轨。工单报告计算板端压降和纹波，可关联复测、搬移后离线复算，并与已批准的基线比较。用 `moonscpi demo-bench bench-demo` 可直接运行 13 个本机仿真场景。[多仪器工单指南](docs/multi-instrument-bench.md)

## 多板多工况批次

v0.14.0 的批次工单按板卡、硬件版本、工况和轮次登记采集点。操作员确认工况后，MoonSCPI 联合核验三类仪器的身份和配置。每轮独立保存，支持中止后续跑与定点复测。整批报告包含压降和纹波的中位数、最大值、极差，以及可离线重算的 ZIP 和 JUnit 门禁。两块板、三档工况、每档三轮共 18 轮的仿真可用 `python scripts/integration.py` 复现。[批次工单指南](docs/matrix-work-order.md)

## 自动调度与批次质量分析

v0.15.0 提供多工位并行调度、稳定窗口、失败点复测、首次通过率和间歇故障分析。离线报告可按型号、硬件修订和测量方法比较不同序列号的批次。可靠性采集单独按段保存原始响应，可恢复和复算。

运行上面的集成测试后，打开 `_build/demo/quality/trend/report.html` 查看三批对比。测试使用两套本机 TCP 台架，每套包含电源、万用表、示波器与电子负载。六块仿真板、三档工况、每档五轮共 90 个采集点。另有 1,000 次独立 TCP 采集，按虚拟时间覆盖一天。[调度、报告与可靠性指南](docs/quality.md)

## 复测中断后接班

v0.28.0 新增 `lot-confirm-status`、`lot-confirm-resume`、`lot-confirm-close` 和 `lot-confirm-close-verify`。复测停机后仅安排未确认的位置，保留已经确认的越限和临界结果。换班表列出下一批的板号、原位置、插测样板和轮数。

运行完整联调后打开 `_build/demo/confirmation/moved/trail-third/handover.html`。三次停测后只需再采 10 轮，若重测全部五个位置则需 22 轮。见[复测接续和离线核验指南](docs/confirmation-trail.md)。

## 按原位置复测临界和越限读数

v0.27.0 增加 `lot-confirm-plan`、`lot-confirm-start`、`lot-confirm-report` 和 `lot-confirm-verify`。同一板号的不同位置分别跟踪。可只复测越限位置，或再加入临界位置。保留首测判定和复测前后读数，发生停测时标出尚未确认的位置。

完整联调后打开 `_build/demo/confirmation/moved/report-mixed/confirmation.html`。六位置示例中，全批 26 轮，只复测三个越限位置用 14 轮，加入两个临界位置共 22 轮。详见[按位置复测指南](docs/confirmation.md)。

## 定位临界板和异常轮次

v0.26.0 支持对已完成或已停测的批次执行 `lot-diagnose`，按原位置标出临界值、越限、采集失败和样板异常。压降或纹波的筛选指标用到正限值的 90% 时提示 WATCH，保持原判定。峰值可追溯至具体轮次的 ZIP 和 SHA-256。证据搬移后用 `lot-diagnose-verify` 离线重算。

运行上面的完整联调后，打开 `_build/demo/diagnosis/moved/report-mixed/diagnosis.html`。六个位置中，两个临界、三个需复查、一个正常。按[诊断指南](docs/diagnosis.md)核对原始响应、CSV 余量和多次补采历史。

## 补采再次中断时交接剩余工作

v0.25.0 支持原批和最多八次连续补采。用 `lot-chain` 生成逐位置历史、下一批换板清单和可打印的 HTML 交接单。重新预检后用 `lot-continue` 只采剩余位置。搬移全部证据后用 `lot-chain-verify` 离线重算。重复板号按原位置区分，已完成的 REVIEW 不允许通过续采改判。

~~~sh
python scripts/chain_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

先按上文构建，Windows 可执行文件加 `.exe`。六位置仿真连续停测三次，最后一次保留四个已通过的位置，剩余工作从重新开批的 22 轮减至 10 轮。完整联调后查看 `_build/demo/lot-chain/moved/third-stop/handover.html` 和同目录的 `next.csv`。[交接步骤、退出码和限制](docs/lot-chain.md)

## 中途停测后保留有效读数

v0.24.0 增加停测交接与补采。用 `lot-triage` 定位异常并列出每个位置的处理方式。排障后重新预检，用 `lot-recover` 创建补采计划，仍用 `lot-step` 核实板号。完成后运行 `lot-merge` 合并两批结果。`lot-triage-verify` 和 `lot-merge-verify` 可以在搬移证据后离线重算。

~~~sh
python scripts/recovery_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

构建后执行上述仿真。示例中 DUT-A 在三个位置出现，首个位置的有效读数可保留，另外两个位置分别补采。完整联调后查看 `_build/demo/lot-recovery/moved/review-merge/positions.csv`。[停测与补采指南](docs/lot-recovery.md) · [仿真计划](examples/recovery-lot.json)

## 按工单逐次确认换板

v0.23.0 把分段筛查、连续采集和复测接到同一套换板流程。用 `lot-init` 固定预检、计划和规则，`lot-status` 查看下一位置。换板后用 `lot-step` 确认位置与实物标签，程序自动选取对应规则和目录。开工样板失准、中间样板漂移或采集故障会停止后续操作。中断后可按已归档的轮次恢复。

~~~sh
python scripts/lot_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

构建后运行该仿真。示例中 DUT-A 在两个位置出现，第一次异常、第二次通过。用 `lot-finish` 导出原批次，用 `lot-retest` 仅安排异常板，搬移后可用 `lot-verify` 重算。完整联调后查看 `_build/demo/lot/moved/comparison/outcomes.csv`。[操作、交接和退出码](docs/lot.md) · [换板计划](examples/lot.json)

## 从异常清单生成复测计划

v0.22.0 增加四条离线命令。用 `retest-plan` 从已核准的原始批次重算异常板号，生成换板顺序和每个位置的采集规则。用 `retest-check` 检查计划和重新预检的台架配置。完成新一批采集后用 `retest-compare` 对照两批结果，再用 `retest-verify` 核验归档。复测通过时仍能看到首次异常和对应采集位置。

~~~sh
python scripts/followup_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

构建后运行上述命令，无需连接仪器即可测试复测流程。完整联调后打开 `_build/demo/followup/comparison-again/outcomes.csv`。DUT-A 两批都需复核，DUT-B 本次通过，DUT-C 在样板恢复后首次获得有效的异常读数。[操作及复现指南](docs/followup.md) · [原批次示例](examples/followup.json)

## 批次中途插测样板与定点复测

v0.21.0 可按指定板数插测标准样板。每段同时核对相邻样板变化和相对首次样板的累计变化。假如开工、中途、收工时压降分别为 20、22、20 mV，单看首尾会漏掉中途偏移。工具可以指出哪些板要先排查台架，哪些板自身需要复核。

~~~sh
python scripts/interval_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
moonscpi screen-order examples/interval.json
~~~

第一条命令在构建后执行，无需安装 CLI 或连接仪器。第二条在安装后打印实际换板顺序与计划摘要。完整联调后查看 `_build/demo/interval/interior/result/retest.csv`。旧版计划与档案仍可用原命令复核。[分段操作与返回码](docs/interval.md) · [每两次插测示例](examples/interval.json)

## 用标准样板核查整批测量

v0.20.0 可在一批测量开始和结束时各测一次标准样板。两次结果都符合目标且变化在允许范围内，才比较各板的均值、最差轮次和噪声。样板异常时整批暂停判定。复测保留首次异常，JSON 与 CSV 都可以从原始归档离线重算。

~~~sh
python scripts/screen_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

单独运行会在临时目录完成 32 项仿真。运行完整联调后可查看 `_build/demo/screen/review/result/samples.csv`。其中 DUT-C 的第 3 轮压降偏离样板 4 mV，DUT-B 的复测通过，首次异常仍列在复核清单中。[操作与判定说明](docs/screen.md) · [示例筛查计划](examples/screen.json)

## 暂停、交接与进程中断恢复

v0.19.0 可先用 `series-init` 建立工作区，按指定轮数分段采集，用 `series-status` 离线核对进度，再用 `series-resume` 确认板号和检查点后继续。每次重连都检查仪器身份和配置。最终报告标明每段实际归档轮数，便于辨认中断前后的样本。

构建后执行以下命令，无需实机即可复现 27 个场景。脚本会终止它自己启动的模拟采集进程，检查并发互斥、资料搬移、续跑与离线复算。

~~~sh
python scripts/handover_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

[交接操作、返回码和恢复边界](docs/handover.md) · [预检计划](examples/readiness.json) · [连续测量规则](examples/series.json)

## 重复测量与漂移判定

v0.18.0 支持对同一块板按批准的预检记录连续采集 2–128 轮。即使每轮压降都在 50 mV 以内，从 20 mV 逐轮升到 24 mV 仍会超过示例的 3 mV 首尾变化限值。报告列出逐轮读数、单轮失败编号、极值位置、均值、样本标准差、极差与有符号漂移。

按上方步骤构建后，无需仪器即可运行 26 项仿真。完整集成测试还会保留每轮 ZIP、离线报告和可复核的摘要。

~~~sh
python scripts/series_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

[连续采集和离线重判指南](docs/series.md) · [示例规则](examples/series.json) · [台架计划](examples/readiness.json)

## 开测前核对整套台架

v0.17.0 可在正式采集前逐台检查仪器身份、量程、输出状态和波形格式。`bench-ready` 只执行身份及允许的配置查询。`ready-diff` 定位两次预检的变化，`ready-run` 重新核对批准值，`ready-verify` 和 `ready-confirm` 支持设备离线后的证据复算。即使新量程仍满足计划范围，偏离批准值也会阻止测量。

构建后可用以下命令运行 19 项独立仿真，包含 TCP、虚拟串口和 VISA 模拟桥。Windows 下可在命令末尾加 `.exe`。

~~~sh
python scripts/readiness_checks.py _build/native/release/build/cmd/moonscpi/moonscpi
~~~

[预检、交接及复核步骤](docs/readiness.md) · [四仪器计划](examples/readiness.json)

## 多品牌与混合通信

v0.16.0 在台架和批次工单中支持每个角色独立选择 TCP、串口或 VISA 桥。四个品牌的 10 款型号按查询子集适配。下面的离线示例无需接线，预期得到 4.98、4.99、5.00 V。

~~~sh
moonscpi instrument-list
moonscpi instrument-check examples/meter-2000.json examples/serial.json
moonscpi instrument-run examples/meter-2000.json examples/mock-meter.json
~~~

[接入与复验指南](docs/transports.md)列出型号、支持的查询、串口参数、桥接服务、复测限制和自定义模板。`python scripts/integration.py` 将混合验收结果写入 `_build/demo/transport/summary.json`，包括三套台架、九块板、135 轮采集和三种通信方式各 1,000 次循环。所有结果来自仿真。

## 测试与实现范围

```sh
moon fmt --check
moon check --target all --deny-warn
moon test --target all --deny-warn
moon test --release --target all --deny-warn
moon build --target all --deny-warn
python scripts/package_smoke.py
python scripts/compatibility.py
python scripts/cli_bundle.py
```

历史回放只在构建冻结的 v0.8.0、v0.9.0 源码时忽略 rc3 新增的 0102 警告，当前项目保留严格检查。

默认的安装测试将源码打包，再从新建的缓存和消费者项目复验库与 CLI。CI 使用 `--evidence _build/source-delivery.json`，逐文件比对源码包和 Git 提交并记录校验值。当前源码版本发布后，可以用 `python scripts/package_smoke.py --registry --evidence _build/registry-delivery.json` 从 Mooncakes 按版本复验。

根包实现协议成帧、计划与批次清单校验、型号模板、回放、读数对比和报告，覆盖 Wasm、Wasm GC、JavaScript 和 Native。`native/` 以 MoonBit 管理 TCP、串口、VISA 桥和离线会话，C 仅负责系统串口字节 I/O。`cmd/moonscpi/` 提供命令行、批量执行、离线报告与证据包。Windows 使用命名管道模拟串口字节流，Linux 使用 PTY。尚未进行实机验证。支持范围包括常用数值响应、IEEE 488.2 定长块与文档中列出的设备模板。

项目代码按 [MIT](LICENSE) 发布。协议和波形缩放为 MoonBit 独立实现，参考 [Keysight 原始 LAN 连接](https://www.keysight.com/in/en/lib/resources/user-manuals/direct-instrument-connection-using-lan-572739.html)、[IEEE 488.2 响应示例](https://helpfiles.keysight.com/csg/m9485a/programming/learning_about_gpib/getting_data_from_the_analyzer.htm) 与 [InfiniiVision 编程指南](https://www.keysight.com/us/en/assets/9023-40025/miscellaneous/4k_X-Series_prog_guide.pdf#page=1166)。原生 I/O 使用 [moonbitlang/async 0.22.10（Apache-2.0）](https://mooncakes.io/docs/moonbitlang/async)。ZIP 使用 MoonBit 标准库，SHA-256 使用 [moonbitlang/x 0.5.6（Apache-2.0）](https://mooncakes.io/docs/moonbitlang/x@0.5.6)。模拟仪器和测试数据随项目编写。
