# 多型号、多固件基线目录

将已批准的批次归档与容差绑定到板卡型号、硬件修订及仪器配置。一个目录可以管理多个台架，也可以保留同一仪器型号的多份固件基线。

## 复现两套配置

先在仓库根目录编译原生 CLI，并运行 `python scripts/integration.py`。仿真会生成两份候选证据。以下命令使用已安装的 `moonscpi`，输出路径须为尚未存在的文件。

```sh
moonscpi bundle-gate _build/demo/gate/catalog-regular.zip --catalog examples/baseline-catalog.json --board-model RailBoard --hardware-revision A --junit _build/railboard-a.xml
moonscpi bundle-gate _build/demo/gate/catalog-pro.zip --catalog examples/baseline-catalog.json --board-model RailBoard-Pro --hardware-revision B --junit _build/railboard-pro-b.xml
```

| 板卡 | 硬件修订 | 仪器与固件 | 容差 | 预期 |
| --- | --- | --- | --- | --- |
| RailBoard | A | SimPSU 1.0 | [容差](../examples/tolerances.json) | 3 块板通过 |
| RailBoard-Pro | B | SimPSU-Pro 2.0 | [容差](../examples/tolerances-pro.json) | 2 块板通过 |

## 批准候选基线

1. 审核一批全部通过的归档，确定测量计划与容差。按[固定基线指南](ci-gate.md)生成基准证据并通过 `bundle-verify` 获取指纹。
2. 在受版本管理的[目录](../examples/baseline-catalog.json)中新增批准记录。顶层 `format` 为 `moonscpi-baseline-catalog-v1`，`entries` 最多 256 项。每项填写 `id`、`board_model`、`hardware_revision`、`manufacturer`、`instrument_model`、`firmware` 和 `baseline_sha256`。记录 ID 和五项选择字段的组合须分别唯一。
3. 用同样的计划和容差将批准归档与新批次打包。在工作流中提供实际板卡型号和硬件修订，运行 `bundle-gate --catalog`，并保存候选 ZIP、JUnit 和 JSON 输出。

目录是流水线信任的外部输入。板卡型号和硬件修订由调用方提供，须来自台架或工单配置。仪器身份来自候选与基线中复算的四段 `*IDN?` 响应。厂商、型号和固件去除首尾空白后按大小写精确匹配，序列号可以不同。目录模式要求一个批次的每块板使用同一仪器配置。遇到多种仪器配置时按配置分别打包。

目录项通过策略核验后，JSON 的 `catalog_entry` 和 JUnit 的 `properties` 记录选中的批准项。固件无匹配、两侧仪器不一致、容差指纹变动或者 IDN 缺失时，返回 `1`，在 JUnit 中列出拒绝原因。只发生读数回归时返回 `2`，仍保留批准项和逐板结果。现有固定指纹的流水线可继续使用 `--baseline-sha256`。
