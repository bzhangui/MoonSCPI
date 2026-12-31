# 多仪器电源轨验收

一份工单将电源输出端、万用表测得的板端电压和示波器波形归入同一轮采集。MoonSCPI 从两个端点的电压读数计算压降，从波形计算纹波峰峰值。板卡调试或换线复测时可以用同一份计划复核结果。

## 本机仿真

```sh
moonscpi demo-bench bench-demo
moonscpi bench-check bench-demo/plan.json bench-demo/normal-layout.json
moonscpi bench-verify bench-demo/relocated/retest.zip --previous bench-demo/relocated/disconnect.zip
```

用新目录运行示例。CLI 在本机启动三类 TCP 仿真器，保存每个场景的证据 ZIP、配置门禁结果、`summary.json` 和 JUnit。正常结果为约 20 mV 压降和 30 mV 纹波。13 个场景覆盖正常、身份错误、配置不符、配置变化、共享端点、超时、断连、采集超窗、压降超限、纹波超限、复测、证据搬移和篡改识别。所有场景符合预期时，`demo-bench` 返回 0。

## 台架计划与设备清单

`demo-bench` 生成的 `plan.json` 可用作模板。计划由 2 至 8 个命名角色组成，每个角色内嵌一个 MoonSCPI 测量计划，要求有身份匹配条件。电源轨示例的角色为 `supply`、`meter` 和 `scope`。配置检查、每条查询超时和单设备总时限沿用 v0.12.0 的计划字段。

布局文件采用以下结构，填写本机或本实验室内已配置仪器的地址。仿真输出的动态端口用于复核布局和证据。

```json
{
  "format": "moonscpi-bench-layout-v1",
  "roles": {
    "supply": {"host": "192.0.2.10", "port": 5025},
    "meter": {"host": "192.0.2.11", "port": 5025},
    "scope": {"host": "192.0.2.12", "port": 5025}
  }
}
```

首版支持原始 SCPI TCP。每个角色使用独立端点，所有角色在同一连接内完成身份与配置核验后，才并行执行测量。共享仪器的多个工单使用相同的 `host:port` 写法，同一台计算机、同一锁目录下的 CLI 会串行占用该端点。锁目录默认位于当前用户的 `LOCALAPPDATA` 或 `HOME`，也可用 `MOONSCPI_BENCH_LOCK_DIR` 指定。

`voltage-drop` 接受两个角色的标量或缓冲电压步骤，取两者在 V 中的平均值之差的绝对值。`peak-to-peak` 接受一个波形步骤，取最大值减最小值。两者可读取 V 或 mV，统一输出 mV。每项指标设定 `max_mv` 和 `tolerance_mv`。计划的 `max_window_ms` 限制宿主机记录的采集跨度，超窗或缺少数据的指标记为不可判定。

## 采集、复测与门禁

```sh
moonscpi bench-check plan.json layout.json
moonscpi bench-run plan.json layout.json attempt-1.zip --timeout-ms 800
moonscpi bench-retest attempt-1.zip layout.json attempt-2.zip --timeout-ms 800
moonscpi bench-verify attempt-2.zip --previous attempt-1.zip
moonscpi bench-gate baseline.zip attempt-2.zip --baseline-sha256 APPROVED_SHA256 --junit gate.xml
```

采集故障保留其他仪器已完成的读数。复测重新执行整组并归档新证据，记录前次证据 SHA-256，跨仪器指标从新一轮的原始响应计算。移动 ZIP 后仍可离线校验并重算。配合 `--previous` 可验证两次尝试的关联。

`bench-run`、`bench-retest` 和 `bench-gate` 的退出码为 0（通过）、1（证据不足、配置变化或错误）、2（测量回归）。`bench-verify` 验证 ZIP 和派生报告，成功时返回 0，采集判定保存在 JSON 的 `report.status`。门禁检查批准基线的完整 ZIP 哈希、同一计划、各角色身份与已记录的配置，再比较测量指标。CI 的 `moonscpi-review-*` 产物保留 `demo/multi-bench/` 及门禁 JUnit。

v0.29.4 会先按原版本验证历史 ZIP 的报告字节。联动门禁统一用原始采集重新计算压降和纹波，避免历史浮点显示值造成端点误报。例如旧基线 20 mV 和新采集 30 mV 在 10 mV 容差内，31 mV 会触发回归。归档原件与批准指纹保持不变。
