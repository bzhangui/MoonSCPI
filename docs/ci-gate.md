# CI 台架回归门禁

`bundle-gate` 从候选 ZIP 重新核验文件、复算对比，再按批准的基线决定流水线结果。通过核验的证据也可能包含测量回归或缺失读数，门禁将这些结果映射到不同退出码和逐板 JUnit 项。

多人共用流水线或台架有多套配置时，可按板卡型号、硬件修订和实测仪器身份选择批准记录。[基线目录使用指南](baseline-catalog.md)

## 固定基线

审核一批全部通过的历史归档及其容差表。用同一份归档作为两侧生成基准证据，记录核验输出中的 `baseline_sha256`，将其写入受版本管理的批准记录或 CI 配置。

```sh
moonscpi bundle approved-batch approved-batch approved.zip --tolerances tolerances.json
moonscpi bundle-verify approved.zip
```

指纹覆盖 ZIP 内 `baseline/` 的所有文件与 `comparison/tolerances.json`。计算时按相对路径的 ASCII 字典序排列记录，在 `moonscpi-baseline-v1` 开头的 UTF-8 LF 文本中，每行写入文件 SHA-256、十进制字节数和相对路径，三项以一个空格分隔。对整份文本再计算 SHA-256。基线归档、容差或其原始字节变动后，需按团队流程重新批准。当前批次使用与基线完全一致的计划文件。

## 核验候选证据

```powershell
$approved = (Get-Content -Raw examples/approved-baseline.sha256).Trim()
moonscpi bundle-gate _build/demo/gate/pass.zip --baseline-sha256 $approved --junit _build/demo/gate/checked.xml
exit $LASTEXITCODE
```

上述候选由 `python scripts/integration.py` 生成，使用[固定仿真基线](../examples/gate-baseline.json)。接入实测流水线时使用其自身批准的指纹、计划与容差。JUnit 路径须尚未存在，父目录须已存在。

| 退出码 | 条件 | JUnit |
| --- | --- | --- |
| `0` | 证据有效，基线和计划匹配，逐板对比通过 | 板卡用例通过 |
| `2` | 发现读数越差或判定翻转 | 对应板卡包含 `failure` 和 ZIP 内对比报告路径 |
| `1` | 证据缺失或损坏、指纹或计划不符、基线失败或数据不可比 | `error` 指明校验、策略或板卡问题 |

同批同时存在执行错误和读数回归时，错误优先，返回 `1`。流水线保留命令的退出码，并在结束时上传 JUnit 与候选证据，供后续复核。[GitHub Actions 产物说明](https://docs.github.com/en/actions/tutorials/store-and-share-data)

当前仓库的 Windows／Linux CI 使用固定仿真基线和两套目录配置，执行真实的门禁命令。联调测试验证正常、越差、超时、证据缺失和损坏，也验证更换容差、计划与批准指纹会收到策略错误。
