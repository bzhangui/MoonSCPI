# 工单验收

需要断点续测、并发调度、选择性复测或单文件交接时，见[可恢复的批量验收](recoverable-jobs.md)。

一份工单可以同时管理多个台架配置。MoonSCPI 核对每组批准基线的指纹、仪器版本与板卡编号，使用该基线自带的测量计划和容差。每块板的 TCP 会话先发 `*IDN?`，身份匹配后才发测量查询。单块板超时或读数越差时，其余板卡继续执行。

## 解压后用本机仿真验收

从 [GitHub Actions](https://github.com/bzhangui/MoonSCPI/actions/workflows/verify.yml) 的成功记录下载适合本机的 `moonscpi-cli-Windows` 或 `moonscpi-cli-Linux` 产物。解开其中的原生 CLI ZIP，内含许可证、[第三方声明](third-party.md)、说明、测试计划及仿真。ZIP 旁的 `.sha256` 文件可用来核对完整性。CI 验证平台为 Windows Server 2025 和 Ubuntu 24.04 的 x86-64。运行 CLI 使用本机系统运行库，仿真另外使用 Python 3.10 或更高版本。

Windows PowerShell

```powershell
.\moonscpi.exe --version
python scripts/integration.py --binary .\moonscpi.exe --artifacts demo
.\moonscpi.exe job-verify demo/work-order --catalog examples/baseline-catalog.json
Start-Process -FilePath (Resolve-Path demo/work-order/report.html).Path
```

Linux

```sh
./moonscpi --version
python3 scripts/integration.py --binary ./moonscpi --artifacts demo
./moonscpi job-verify demo/work-order --catalog examples/baseline-catalog.json
```

仿真启动本机随机 TCP 端口，验证只读预检及两组五块模拟板的完整工单。混合示例含 2 块通过、1 块越差、1 块测量超时和 1 块固件不符，因此最后的离线命令预期返回 `1` 并输出已核验的汇总 JSON。浏览器打开 `demo/work-order/report.html` 即可离线查看报告。

## 配置台架

复制[工单示例](../examples/work-order.json)。每组填写批准目录中已有的 `baseline_id`、可核验的基线 ZIP 和该组的实际仪器端点。 `baseline_zip` 可以是绝对路径或相对于当前终端目录的路径。板卡 `id` 与该组基线中的板卡编号对应，组内唯一。`serial` 和 `dut_firmware` 由工单填写，作为待测件身份留档。仪器固件从 `*IDN?` 读取，属于另一项记录。

```sh
moonscpi probe 192.0.2.10 5025 --timeout-ms 500
moonscpi job-run work-order.json --catalog examples/baseline-catalog.json --output-dir result
moonscpi job-verify result --catalog examples/baseline-catalog.json
```

将示例端点换成自己的仪器地址。独立 `probe` 只读一次身份。 `job-run` 在每次采集的同一连接上再次核验该组批准的仪器身份。开始时所有基线 ZIP 都需匹配目录，输出目录须为新增路径。

## 归档与离线核验

- `job.json` 是原始工单，`summary.json` 是整批完成标记，记录工单指纹、批准基线、每组 ZIP 指纹和逐板结论。
- `summary.csv` 按板列出工单、待测件、仪器信息、判定和证据坐标。`report.html` 展示相同的分组结果，能打开对应 ZIP，内含原始响应和复算对比。
- 可将这四个文件及每组的 `group-*/evidence.zip` 一起搬移，并在新目录提供可信基线目录运行离线核验。核验从 ZIP 复算结果，逐字节比较 JSON、CSV 和 HTML。采集时保留的各组 `batch/` 是便于现场调试的副本。

退出码 `0` 表示全部通过，`2` 表示存在测量回归，`1` 表示存在不可测或身份不符，或者核验及配置错误。混合失败时 `1` 优先。离线核验成功时输出 JSON，校验失败时在 stderr 指明原因。
