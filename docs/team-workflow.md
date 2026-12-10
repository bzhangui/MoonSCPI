# 台架团队使用指南

MoonSCPI 1.0 提供可搬移的台架配置、基线评审、内置仿真和多工单趋势。Windows 与 Linux 的 CI 原生包可直接解压使用。解压和校验步骤见[工单验收指南](bench-job.md)。

## 从空目录复现

在源码目录构建后运行仿真核验。该流程会建立台架配置包、执行五板批次、评审并晋升候选基线，再对比三份工单。

```sh
moon build --release --target native cmd/moonscpi
python scripts/integration.py
```

输出位于 `_build/demo/team`。原生包解压后使用 `python scripts/integration.py --binary <CLI> --artifacts demo`，则输出位于 `demo/team`。其中 `lab-check.json` 记录配置检查结果，`baseline-history/` 留存审批前后的证据和目录，`trend.json` 含分组趋势，`work-order.zip` 可独立复验。

## 打包与预检

```sh
moonscpi lab-pack work-order.json --catalog catalog.json --output-dir lab
moonscpi lab-check lab
cd lab
moonscpi job-start job.json --catalog catalog.json --workspace work --parallel 2
```

`lab-pack` 使用[工单格式](bench-job.md)，核对台架端点、批准基线、板卡位号、计划和容差。配置包以清单记录大小和 SHA-256，基线路径转换成相对于包目录的路径。搬到其他机器后先运行 `lab-check`，它只检查文件，不连接仪器。工单执行时从配置包目录启动。工单自带的端点按实际环境填写，测试生成的仿真端口只在对应测试期间开放。

## 内置本机仿真

```sh
moonscpi simulate examples/simulator-power.json
```

启动行会打印绑定的主机和端口。在另一个终端用 `moonscpi run examples/power.json 127.0.0.1 PORT` 采集，将 `PORT` 换成打印值。仿真仅绑定 `127.0.0.1`，在指定会话数用完后退出。

| 配置 | 取值 |
| --- | --- |
| `profile` | `power`、`power-pro`、`dmm` 或 `scope` |
| `port` | 0 由系统分配端口，也可填写 1 至 65535 |
| `sessions` | 1 至 256 |
| `fault` | `none`、`identity`、`timeout` 或 `truncated` |
| `drift` | 往电压读数或波形纵向偏移叠加的模拟变化，范围为 −1000 至 1000 |

## 基线评审与晋升

准备旧批准基线和候选基线 ZIP。候选可从全通过的批次使用 `moonscpi bundle BATCH BATCH candidate.zip --tolerances NEW_TOLERANCES` 生成。新旧两侧须使用相同板卡位号和仪器版本。

```sh
moonscpi baseline-review previous.zip candidate.zip --catalog catalog.json --baseline-id OLD_ID
moonscpi baseline-promote previous.zip candidate.zip --catalog catalog.json --baseline-id OLD_ID --review-sha256 REVIEW_HASH --new-id NEW_ID --approved-by REVIEWER --reason "校准后重新验收" --output-dir approval
```

用第一条命令输出的 `review_sha256` 替换 `REVIEW_HASH`。评审报告用旧容差计算读数差，并完整列出两侧计划和容差。晋升会重新计算指纹，写入新的目录和审批记录，并保留旧目录、旧证据和候选证据。复验历史工单时使用该工单采集时批准的目录。

## 多工单趋势及兼容性

```sh
moonscpi job-trend --catalog examples/baseline-catalog.json _build/demo/work-order _build/demo/recovery/proof.zip _build/demo/team/work-order.zip
```

按希望显示的时间顺序输入 2 至 64 份已核验证据。趋势按型号、修订、仪器和待测件固件及基线指纹分组。每组列出各工单通过率和各步骤的最小值、最大值与样本数。测量失败计入通过率分母，读数范围只统计有效采集。不完整读数、无身份或固件变更等情况在对应工单标明。

`job-verify`、`job-verify-zip` 和 `job-compare` 继续支持先前的目录及 ZIP。完整 Git 仓库可运行 `python scripts/compatibility.py`，它会从 v0.8.0 和 v0.9.0 的确切提交重新构建、生成证据，并在独立目录用当前 CLI 复算。
