# 批量台架回归

批量运行将同一份测量计划应用到最多 64 块板卡。清单顺序决定采集顺序，每块板新建一次 SCPI TCP 会话。台架端的接线、通道和仪器预设按各设备的接入说明准备。

## 准备清单与计划

[三板清单](../examples/batch-three-boards.json)中的 IP 为示例地址。将每条 `boards` 记录里的 `host` 和 `port` 换成对应台架仪器。每个 `id` 为 1～48 字符，以 ASCII 字母或数字起头，后续可使用 ASCII 字母、数字、短横线或下划线。编号按大小写无关的方式去重。工具先检查整个清单和计划，再创建输出目录并连接仪器。

在一批实际板卡上使用同一个 `bench.json`。通用仪器可以从[通用电源计划](../examples/power.json)调整身份与上下限。Keysight E36300 可以直接参考[型号模板](e36300.md)。

```sh
moonscpi check bench.json
moonscpi batch bench.json boards.json _build/lot-001 --timeout-ms 3000
```

输出目录须为新目录，父目录要先存在。批次中每条连接与每次查询分别使用指定超时。各板的通信或测量错误会记录到该板的报告，后续板卡继续执行。归档文件遇到写入错误时，批次以错误退出。完整批次以最后写出的 `summary.json` 为准。

## 查看结果

| 文件 | 用途 |
| --- | --- |
| `batch.json`、`plan.json` | 本次的板卡清单与共用测量计划 |
| `board-<id>/` | 单板的计划、原始响应、JSON／CSV 报告和 `session.json` |
| `summary.json` | 按执行顺序列出板卡编号、状态、读数计数及归档路径，同时在标准输出给出 |
| `junit.xml` | 每块板对应一条测试用例，越限用 `failure`，通信或解析错误用 `error`。 [JUnit 报告格式参考](https://docs.gitlab.com/ci/testing/unit_test_reports/) |

批次退出码 `0` 表示所有板通过，`2` 表示至少一块板越限且没有执行错误，`1` 表示存在执行错误、输入错误或归档失败。单板回放沿用单次测量的退出码。

```sh
moonscpi replay _build/lot-001/board-001/plan.json _build/lot-001/board-001/trace.json --csv
```

## 复现三板仿真

构建 CLI 后运行 `python scripts/integration.py`。脚本按清单顺序让 001 超时、002 越限、003 通过，检查三个归档的重放结果、批次退出码和 JUnit 状态。运行证据位于 `_build/demo/batch`。实机对照可使用同一个批量命令和单板回放流程。
