# 可移交的验收证据包

证据 ZIP 保存两批采集时的清单、计划、会话信息和原始响应，并附带容差和重新计算的对比报告。证据引用使用相对路径，可随 ZIP 在不同工作目录之间传递。

## 创建和核验

以下示例读取 `python scripts/integration.py` 生成的两批模拟记录。输出文件和可选解包目录使用新名称，父目录须已存在。

```sh
moonscpi bundle _build/demo/diff-baseline _build/demo/diff-current _build/lot-evidence.zip --tolerances examples/tolerances.json
moonscpi bundle-verify _build/lot-evidence.zip
moonscpi bundle-verify _build/lot-evidence.zip --extract _build/verified-evidence
```

把 `lot-evidence.zip` 移到空白目录也可直接运行 `moonscpi bundle-verify lot-evidence.zip`。核验通过后若要重新查看某批读数，可对解包后的 `baseline/` 或 `current/` 执行 [整批回放](replay-and-compare.md)。

| 路径 | 内容 |
| --- | --- |
| `manifest.json` | 格式版本、工具版本及每个载荷文件的路径、字节数和 SHA-256 |
| `baseline/`、`current/` | 两批的完成标记、清单、计划和逐板原始响应 |
| `comparison/` | 容差快照、对比汇总及每块板的差值与判定 |

核验按 ZIP 完整性、清单校验和报告复算执行。缺失文件、文件内容不符和复算差异都会报告相对路径。所有文件核验通过后才开始可选解包。解包最后写入 `manifest.json`。打包和核验成功时返回 `0`，失效时返回 `1`。测试结论由输出 JSON 的 `diff_status` 给出，含义沿用基线对比。三板模拟包预期校验通过，`diff_status` 为 `1`。

当前 ZIP 使用 Store 模式。读写的包体和展开数据上限均为 128 MiB，最多 600 个 ZIP 条目。证据包校验用于检查文件内容及计算结果的一致性。

打包及核验输出中的 `baseline_sha256` 可用于固定 CI 回归基线。需要根据读数回归阻断流水线时，使用 [CI 回归门禁](ci-gate.md)。

## 复现损坏检测

联调脚本用 Python 标准库独立核对 ZIP 和 SHA-256，随后搬移 ZIP，验证接收方能重新生成逐板对比。它还测试原始响应字节被修改、清单文件缺失、ZIP 路径非法、文件名碰撞，以及只改报告并重算校验值的情况。此处的原始响应均为本机 TCP 仿真的记录。
