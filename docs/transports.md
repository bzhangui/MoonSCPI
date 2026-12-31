# v0.16.0 混合通信台架

## 先离线运行

在仓库根目录按 [README](../README.md) 构建安装后，用 `moonscpi instrument-list` 查看制造商和精确型号。`instrument-check` 只校验计划与端点并展开查询。`instrument-probe` 仅向指定端点发送 `*IDN?`，不会扫描系统。

~~~sh
moonscpi instrument-check examples/meter-2000.json examples/mock-meter.json
moonscpi instrument-run examples/meter-2000.json examples/mock-meter.json
~~~

三条缓冲电压依次为 4.98、4.99、5 V。将 `mock` 改为 `replay` 可重放相同 trace。二者均校验顺序、查询和模式，`replay` 在运行前还要解码每个响应。`mock` 可注入残缺帧。单机输出的 `trace` 可嵌入端点作为回放输入。台架布局拒绝这两种离线端点。单机端点 JSON 上限 64 KiB，大文件用原有 `replay` 命令。

## 模型与约束

| 计划 profile | 型号 | 测量步骤和前提 |
|---|---|---|
| `keysight-e36300` | E36311A、E36312A、E36313A | `MEAS:VOLT?` / `MEAS:CURR?`，通道 1–3，参见[电源模板](e36300.md) |
| `keithley-2000` | MODEL 2000 | `READ?`、`FETC?` 按预设直流电压纯数值模式读取，后者支持 `scalar-list`。另有 `MEAS:VOLT:DC?`、`MEAS:CURR:DC?`、`MEAS:RES?`。这些查询可能改变测量状态，不自动重试 |
| `rigol-ds1000z` | DS1054Z、DS1074Z、DS1104Z | 预设 BYTE 数据源，`:WAV:PRE?` 和 `:WAV:DATA?`，编码 `u8`，单位 `V`，换算 `(raw - yorigin - yreference) × yincrement` |
| `bk-8600` | 8600、8601、8602 | `MEAS:VOLT?`、`MEAS:CURR?`、`MEAS:POW?`，可用 `configuration_checks` 对 `FUNC?` 作模式检查 |

以 [Keithley 2000 手册](https://download.tek.com/manual/2000-900_J-Aug2010_User.pdf)、[RIGOL DS1000Z 编程指南](https://www.rigol.com/dam/global/downloads/brochures/en/program-guide/oscilloscopes/DS1000Z_ProgrammingGuide_EN.pdf)和 [B&K 8600 产品资料](https://www.bkprecision.com/products/discontinued/8600) 为参考。身份按厂商、型号、非空序列号和固件四段核对。现场应先核对实际标识、测量模式、通道、单位、终止符和配置查询，替换示例中的模拟序列号。仿真中的配置回复是测试约定，不能据此推断每款固件的指令兼容性。

自定义数值模板可直接填入计划的 `profile` 字段，例如 `{"format":"moonscpi-profile-v1","manufacturer":"Example","model":"Lab1","queries":[{"query":"TEMP?","unit":"C"}]}`。仅允许单条无参数查询和匹配的单位，最多 64 种。配置查询单独按计划校验。仅加载可信计划。

## 接入台架

[台架布局](multi-instrument-bench.md) 的每个角色使用一个端点对象，单机命令则以 JSON 文件传入同一对象。

* TCP 使用 `{"host":"127.0.0.1","port":5025}`，默认 LF。
* 串口见 [serial.json](../examples/serial.json)。设备支持 `COM12`、`/dev/ttyUSB0`、`/dev/ttyACM0`、`/dev/ttyS0`、`/dev/pts/1` 等。波特率可选 1200、2400、4800、9600、19200、38400、57600、115200。数据位 7 或 8，停止位 1 或 2，校验 `none/odd/even`，流控 `none/software/hardware`。Windows 独占打开，Linux 使用协作式文件锁。二进制波形请使用 8 位并关闭软件流控。
* TCP 和串口的 `terminator` 支持 `lf/crlf/cr`。文本响应兼容 LF、CRLF，CR 模式将末尾 CR 规范为 LF 写入 trace。二进制数据按长度读取，尾符由波形步骤指定，不替换负载中的 CR 或 LF。
* VISA 使用 `{"transport":"visa","host":"127.0.0.1","port":5151,"resource":"GPIB0::12::INSTR"}` 或 `USB0::0x1234::0x5678::SIM::INSTR`。客户端发送 `OPEN <resource>` 并等待 `OK` 后再发 LF 查询。桥仅监听本机。使用实际设备需另装 PyVISA 和兼容驱动，按资源和查询逐项授权，例如 `python scripts/visa_bridge.py GPIB0::12::INSTR --allow "*IDN?" --allow "FETC?"`。桥透传原始回复，要求文本含 LF。没有直接实现 USBTMC、GPIB 驱动、VXI-11 或 HiSLIP。

`moonscpi instrument-probe examples/serial.json` 会打开指定端口，仅在确认端点后使用。`instrument-run PLAN ENDPOINT --timeout-ms 3000 --retries 1` 仅对有完整 `expected_idn` 且所有查询均在可重试列表中的计划生效。默认不重试，最多重试两次，仅在连接或读取失败时重开会话，重新核验身份与配置。`attempts` 包含每次耗时、已完成查询的毫秒数和错误阶段。身份、配置、解码错误与会话总时限不自动复测。批次失败仍需按工单定点复测。

`endurance-endpoint PLAN ENDPOINT NEW_DIR CYCLES INTERVAL_MS` 支持按段保存、续跑和离线验证。`--virtual` 跳过等待间隔，限仿真使用。回环地址仍可能连接真实桥，操作员须核对目标。台架使用 `bench-check` 和 `matrix-init` 预检，按资源加锁并等待全部角色通过身份、配置和稳定性检查。

## 仿真验收

`python scripts/integration.py` 用独立 Python 应答器，对 10 个型号分别执行 TCP、VISA 和三种串口结束符检查，并比较离线回放与测量值。每套台架 3 块板 × 3 档电压 × 5 轮。电源、万用表、示波器、电子负载联合采集，验证压降和纹波。每站独立打包复算。`_build/demo/transport/` 下的 `transcripts.json`、`faults.json`、`proof0.zip` 至 `proof2.zip`、`tcp`、`visa`、`serial` 三个循环目录可单独复核。

Windows 用命名管道模拟串口分片，Linux 使用 PTY 经过 termios。三种链路各 1,000 次独立连接，实际交换身份和读数，仅跳过轮间等待。仿真未验证物理波特率、控制线、电气干扰、真实 COM 驱动、厂商固件、实际 VISA 后端或长时间运行稳定性。

## 分片和诊断

在 cr 模式下，文本帧末尾的 CR 已结束响应。如果 LF 在下一次读取才到达，连接会先消耗这个可选的 LF。后续响应及二进制负载内的 CR、LF 不变。配置不匹配仍停止测量，超长错误在 trace.failure 中保留阶段和字节数。完整的配置回读仍保存在对应 exchange 的 wire_hex 中。历史长配置诊断可回放。
