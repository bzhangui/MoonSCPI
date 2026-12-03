# MoonSCPI

MoonSCPI 是用 MoonBit 编写的台架仪器采集工具。把 SCPI 查询、采样次数和允许范围写进 JSON 计划，就能在调试、实验教学和回归测试中复用同一套测量步骤。实机接入使用原生 TCP。记录保存每次请求及其响应原始字节，离线回放使用同一套解析与判定逻辑，并可导出 JSON 或 CSV。

## 构建和复现

需要 [MoonBit 工具链](https://www.moonbitlang.com/download/)，基准版本为 `moonc v1.0.0-rc1+3c0520448`。原生构建在 Windows 使用 MSVC 或 clang-cl，在 Linux 使用 GCC 或 Clang。模拟联调脚本使用 Python 3 标准库。

```sh
moonc -v
moon update
moon build --release --target native cmd/moonscpi
python scripts/integration.py
```

联调脚本启动本机 TCP 模拟仪器，不需要接设备。运行成功后，`_build/demo` 内有三个场景各自的 `.trace.json`、`.report.json` 和 `.csv`。

| 示例计划 | 运行结果 |
| --- | --- |
| [示波器](examples/scope.json) | 读取波形前导和二进制样本，按采样间隔、参考点及幅值系数还原 5 个时间／电压点 |
| [数字万用表](examples/dmm.json) | 连续 3 次 `READ?`，得到 5.001、4.999、5.000 V，逐次对上下限判定 |
| [直流电源](examples/power.json) | 读回 4.98 V 和 0.25 A。异常测试把电流改成 0.80 A，CSV 保留两项读数，进程返回 2 |

## 安装和使用

在项目目录执行 `moon install ./cmd/moonscpi --bin ./_build/bin`。将 `_build/bin` 加入当前终端的 PATH 后执行以下命令。也可使用 `moon run --target native cmd/moonscpi --` 后接相同参数。

```sh
moonscpi check examples/scope.json
moonscpi replay examples/scope.json _build/demo/scope.trace.json --csv
```

连接实机前，按仪器手册设置通道、触发、测量模式及波形传输格式。复制示例计划，将 `expected_idn_prefix` 改为实机返回的品牌和型号前缀，并调整查询、单位和上下限。以下命令中的 IP 和端口须替换为仪器的原始 SCPI TCP 端点。

```sh
moonscpi run bench.json 192.0.2.10 5025 --timeout-ms 3000 --csv
moonscpi capture bench.json 192.0.2.10 5025 > bench.trace.json
moonscpi replay bench.json bench.trace.json
```

计划支持 `scalar`（单个数值，可重复采样）和 `waveform`（Keysight InfiniiVision 风格十字段前导加定长二进制块）。每条查询为一个无参数命令，连接后先发 `*IDN?`。文本支持 LF／CRLF，波形支持 8／16 位有符号或无符号、双字节大小端及三种结束符。默认对连接及每条请求分别设 3 秒超时。计划最多 64 步、256 次查询，响应上限为 16 KiB 文本或 1 MiB 二进制载荷，完整记录上限为 4 MiB，单份报告最多 20 万条数据点。

退出码 `0` 表示成功，`1` 表示计划、连接、协议或解析错误，`2` 表示有数据越限。错误报告保留已经解析的读数。`capture` 只判断采集是否成功，`replay` 才执行测量值判定。回放检查查询顺序和帧类型，相同查询可以用调整过的上下限重新判定。记录存的是完整响应，连接失败与截断通过失败原因记录。

## 测试与实现范围

```sh
moon fmt --check
moon check --target all --deny-warn
moon test --target all --deny-warn
moon build --target all --deny-warn
python scripts/package_smoke.py
```

根包实现协议成帧、计划校验、回放与报告，覆盖 Wasm、Wasm GC、JavaScript 和 Native。`native/` 实现 TCP，`cmd/moonscpi/` 提供命令行。当前实测依据为本机 TCP 模拟。已实现的是原始 SCPI TCP、常用数值响应及 IEEE 488.2 定长块。VXI-11、HiSLIP、USB／GPIB 和任意厂商的波形前导属于后续适配范围。

项目代码按 [MIT](LICENSE) 发布。协议和波形缩放为 MoonBit 独立实现，参考 [Keysight 原始 LAN 连接](https://www.keysight.com/in/en/lib/resources/user-manuals/direct-instrument-connection-using-lan-572739.html)、[IEEE 488.2 响应示例](https://helpfiles.keysight.com/csg/m9485a/programming/learning_about_gpib/getting_data_from_the_analyzer.htm) 与 [InfiniiVision 编程指南](https://www.keysight.com/us/en/assets/9023-40025/miscellaneous/4k_X-Series_prog_guide.pdf#page=1166)。原生 I/O 依赖 [moonbitlang/async 0.22.10（Apache-2.0）](https://mooncakes.io/docs/moonbitlang/async)。模拟仪器和测试数据随项目编写。
