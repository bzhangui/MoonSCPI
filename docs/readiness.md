# 开测前核验与台架交接

接班时，仪器仍能响应也可能已换量程。以[四仪器示例](../examples/readiness.json)为例，万用表计划允许量程 9 至 11。首次批准值为 10，第二次读到 11 时两次预检都合格，但差异检查会报告 `meter / range` 变化。正式采集只在复核回读值与批准值一致后进入测量。数值 10 与 1.0E1 等价。

## 不接仪器复现

按 [README](../README.md) 构建后运行 `python scripts/integration.py`，查看 `_build/demo/readiness/summary.json`。脚本启动独立仿真，对四个角色共发出 9 条身份和配置查询，检查预检期间没有测量、触发或稳定性轮询。19 种场景还覆盖换机、格式不符、断连、超时、无效数值、摘要错误、截断、重复输出路径及搬移后离线复核。Windows 用命名管道，Linux 用 PTY。无需 PyVISA 或实机。

## 实际交接流程

1. 准备可信的台架计划和[通信布局](transports.md)。每个角色都须填写完整 `expected_idn`，替换示例标识，并按手册核对指令和配置。预检只检查显式列出的配置，未列出的参数不会被发现。先用 `bench-check` 离线查看计划。
2. 执行 `moonscpi bench-ready plan.json layout.json first.json --timeout-ms 3000`。读取每个角色的 `identity`、`configuration` 和 `failure`。失败时会保存已收到的响应，其他角色仍独立完成诊断。已有输出文件不会被覆盖。
3. 操作员核对计划、设备地址及结果后，把输出的 `sha256` 单独保存在受控工单中。以下命令中的 `PIN1`、`PIN2` 分别替换成两次记录的完整摘要。摘要用于校验内容，不能证明签发人身份。禁止直接信任随未知文件提供的摘要。
4. 再次预检生成 `second.json`。使用以下命令离线复核，确认后方可采集。

~~~sh
moonscpi ready-verify first.json PIN1
moonscpi ready-diff first.json PIN1 second.json PIN2
moonscpi ready-run first.json PIN1 sample.zip --timeout-ms 3000
moonscpi ready-confirm first.json PIN1 sample.zip
~~~

`ready-run` 会访问记录中嵌入的端点，重新加锁、连接并检查身份及配置，同一连接继续执行计划。所有角色通过后才发送测量步骤。若计划有稳定性规则，对应角色可在等待其他角色时轮询稳定性。预检本身不会执行此轮询。单次预检不保证后续仪器不会变化。

`ready-confirm` 无需连接仪器，复核采集 ZIP 和角色响应前缀是否与指定基线一致。它证明观测值一致，不能证明操作员当时执行过特定命令。请同时保存原始预检 JSON、独立摘要和采集 ZIP。比较要求计划与布局文本相同，重新排版或更换端点应重新批准。

## 退出码与边界

- 0 表示核验通过。差异检查为 0 表示无变化。
- 1 表示输入不合法、预检失败、设备或配置不一致、证据校验失败或采集错误。检查角色和失败查询后重新预检。
- 2 在差异检查中表示两次均合格但配置变化，在采集与采集复核中表示测量越限。

身份查询为 `*IDN?`，配置查询仅允许 `CONF?`、`RANG?`、`FUNC?`、`OUTP?`、`VOLT?`、`CURR?`、`WAV:FORM?`、`WAV:SOUR?`、`SENS:VOLT:DC:RANG?`、`SENS:CURR:DC:RANG?`、`SENS:FUNC?`、`SAMP:COUN?`、`TRIG:SOUR?`。单角色最多 16 个配置检查，台架 2–8 个角色。计划、布局和预检记录上限分别为 256 KiB、64 KiB 和 8 MiB。设备身份、地址与原始回复可能含内部信息，请控制记录的访问权限。
