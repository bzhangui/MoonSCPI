# 可恢复的批量验收

v0.9.0 在工单目录之外保存可续测工作区。每次采集向对应板卡的编号目录写入检查点，先完成原始响应和时间记录，再原子发布 `checkpoint.json`。已有完整检查点的板卡会在续测时跳过。复测需要明确指定分组和板卡，使用新的尝试编号。

## 仿真复现

在源码目录完成 Native release 构建后，执行 `python scripts/integration.py`。仿真会实际终止一次采集进程，再续测和复测。 `_build/demo/recovery/` 包含单文件工单证据、复测前后的 JUnit，以及跨工单对比 JSON。

```sh
moonscpi job-verify-zip _build/demo/recovery/proof.zip --catalog examples/baseline-catalog.json
```

Windows 和 Linux 原生包也可复现。解压后使用 [工单指南](bench-job.md) 的命令，示例证据会生成到 `demo/recovery/`。

## 从工单建立工作区

```sh
moonscpi job-start work-order.json --catalog catalog.json --workspace work --parallel 4
moonscpi job-resume work --catalog catalog.json --parallel 4
moonscpi job-snapshot work --catalog catalog.json --output-dir accepted-initial
moonscpi job-retest work regular Bench-B --catalog catalog.json
moonscpi job-snapshot work --catalog catalog.json --output-dir accepted-retest
```

首次启动会核验并复制基线 ZIP。工作区出现完整的 `job.json` 后，可凭工作区和可信目录续测。若基线复制阶段中断，用新目录重新建立工作区。操作系统文件锁防止多个进程同时修改同一工作区，进程结束后锁释放。空尝试目录表示该次采集没有完成，之后的续测或复测会保留这个编号。

配置中的地址按小写主机名和端口分组。同一仪器请统一填写一个地址，使用 DNS 别名时先统一地址。组内配置相同端点的板卡按工单顺序串行，独立端点并发数由 `--parallel` 控制，范围为 1 至 16，默认 1。单仪器通讯错误会作为一次测量结果保存，可用 `job-retest` 显式复测。

采集命令正常写完检查点时返回 `0`，stdout 的 `captured` 和 `reused` 记录本次采集及复用数量。快照选择每块板最新的完整尝试，保留其他尝试、原始响应及时间，生成 `attempts.json`、`junit.xml` 和原有 JSON、CSV、HTML 报告。快照汇总格式为 `moonscpi-job-result-v2`，包含尝试历史的 SHA-256。每个板卡最多保留 128 次尝试。快照和复验使用工单结果退出码 `0`、`2`、`1`。

## 整包交接与对比

```sh
moonscpi job-pack accepted-retest --catalog catalog.json --output accepted-retest.zip
moonscpi job-verify-zip accepted-retest.zip --catalog catalog.json
moonscpi job-compare accepted-initial accepted-retest.zip --catalog catalog.json
```

交接 ZIP 以清单记录每项的字节数与 SHA-256，最大为 128 MiB。核验直接从 ZIP 复算分组证据、各类报告和最新尝试对应的原始响应。接收方另行提供可信基线目录即可。也可手动解压后打开报告。

对比支持目录和 ZIP。通过率是通过板数除以总板数。读数按分组、板卡与样本对齐，比较前核对待测件序列号、待测件固件、批准基线和采集结果。缺失板卡、不同固件和测量错误在输出中注明原因。超出容差的变化可能是改善，也可能是退化，需结合前后读数判断。

CI 可保存快照中的 `junit.xml`、`summary.json` 及工单 ZIP。每块板只对应一个 JUnit 用例，完整尝试历史保存在证据中。
