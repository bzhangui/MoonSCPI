# 缓冲读数与计划预检

仪器能以 ASCII 文本返回已缓冲的读数时，可用 `kind: "scalar-list"` 一次读取多个数值。以下步骤在 MoonSCPI 的本机万用表仿真器上得到 5.001、4.999、5.000 V。接入实际仪器前，请按具体型号手册设置采样数量和 ASCII 输出，并确认所用查询只返回同一量纲的读数。[Keysight ASCII 数据格式说明](https://helpfiles.keysight.com/csg/e4982a/programming/remote_control/retrieving_measurement_results/data_transfer_format.htm)

## 复现

先用 `check` 校验计划并查看实际发送顺序。它输出协议模式、查询序号和身份条件，可在没有仪器的环境中运行。

```sh
moonscpi check examples/dmm-buffered.json --json
moonscpi simulate examples/simulator-dmm.json
```

仿真器输出本机监听地址和动态端口。另开终端，替换下列命令中的 `PORT`。仿真器处理一次会话后退出。输出目录使用新名称，其父目录应已存在。

```sh
moonscpi run examples/dmm-buffered.json 127.0.0.1 PORT --output-dir buffered-session
moonscpi replay buffered-session/plan.json buffered-session/trace.json --csv
```

查询顺序为 `*IDN?`、`FETC?`。原始响应中后者只有一条记录，报告中包含三行读数。CI 在 `moonscpi-review-*` 的 `demo/buffered-readings/` 中保存预检、原始响应、失败报告和可用 `bundle-verify` 离线验证的基线对比。

## 计划与判定

- `scalar-list` 要求在 `samples` 填入 1 至 100。数值可使用科学计数法，响应由 LF 或 CRLF 结束。每个点使用该步骤的单位和上下限，索引从 0 开始。
- 错误样本数、非数值或不完整帧使本步失败并返回 1。单个缓冲响应整组解析，先前步骤已完成的读数会保留。完整响应内有数值越限时仍输出本步全部读数，并返回 2。
- `expected_idn` 和 `expected_idn_prefix` 可任选其一。前者比较去除首尾空白的完整字符串，身份不符时只发送第一条 `*IDN?`。已有前缀计划可继续使用。
- `scalar` 的 `samples` 仍表示发送多次查询。基线和候选若切换这两种采集方式，或改了缓冲样本数量，比较将标记 `acquisition_changed`。
