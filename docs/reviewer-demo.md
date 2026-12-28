# 原生仿真验收

在 [GitHub Actions](https://github.com/bzhangui/MoonSCPI/actions/workflows/verify.yml) 打开目标提交的运行，下载与系统对应的 `moonscpi-cli-Windows` 或 `moonscpi-cli-Linux`。外层归档包含原生 CLI ZIP 和对应的 `.sha256`。用 PowerShell 的 `Get-FileHash` 或 Linux 的 `sha256sum` 校验 ZIP，解压后从该目录运行以下命令。Windows 在 PowerShell 中使用 `./moonscpi.exe`。

```sh
./moonscpi --version
./moonscpi demo review-output
./moonscpi demo-verify review-output
```

在本地浏览器中打开 `review-output/index.html`。报告不需要联网，表格的每一行可打开 CSV 和原始响应。波形横轴为毫秒，纵轴为伏特。七项符合预期表示仿真结果与预设一致，其中包括刻意触发的异常。

[查看示例截图](demo-report.png) · [接续与换板](confirmation-trail.md) · [回到快速体验](../README.md)

`demo` 使用本机 TCP 回环和临时端口。原生可执行文件包含仿真和测试计划，运行只需一个可写的现有父目录。第二次运行请指定新的输出目录。

| 场景 | 预期判定 |
| --- | --- |
| `power` | 4.98 V、0.25 A，状态 0 |
| `dmm` | 5.001、4.999、5.000 V，状态 0 |
| `scope` | 解析并还原 5 个波形样本，状态 0 |
| `power-drift` | 电压升至 5.23 V，越限，状态 2 |
| `wrong-instrument` | 身份校验停止测量，状态 1 |
| `timeout` | 查询超时并保留身份响应，状态 1 |
| `scope-truncated` | 拒绝截断块并保留已收响应，状态 1 |

七个场景的结果均与预期相符时，`demo` 返回 0，写出 `summary.json` 和 `junit.xml`。每个场景子目录保存计划、原始响应、JSON／CSV 报告和会话记录。可以将完整目录移到其他位置，用`demo-verify` 校验清单中的 SHA-256、从原始响应离线重算报告，并核对预期结果。

v0.29.0 起，`moonscpi-review-demo-v2` 把 HTML 纳入清单。验证器从原始会话重算结果并重新生成页面，即便只修改 HTML 及其清单摘要，仍会拒绝不一致的报告。旧 v1 目录不要求 HTML，仍可复核原有文件。从 v0.29.1 起，演示会话的身份、故障信息和记录数还须与原始响应重算结果一致。起止时间须为非负整数毫秒，且结束不早于开始。时间顺序检查无法确认机器时钟准确。清单用于检查一致性，不能证明数据来源，正式留档时请另存可信摘要。请先验证再打开来自其他人的报告。

两个平台的 CI 同时提供 `moonscpi-review-*` 产物，其中 `reviewer-demo/` 可直接离线复核，`source-delivery.json` 记录源码包的 Git 提交、SHA-256、空缓存消费者测试目标及仿真覆盖数。这里的仪器数据由本地仿真生成。
