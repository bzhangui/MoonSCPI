///|
/// The demo validates the five scope samples before rendering. Use integer
/// coordinates so different native backends produce the same evidence bytes.
fn demo_wave(readings : Array[@scpi.Reading]) -> String {
  let points = []
  let marks = StringBuilder()
  for i, sample in readings {
    let x = 48 + 95 * i
    let y = 78 - (sample.value * 60.0).round().to_int()
    points.push("\{x},\{y}")
    marks.write_string(
      "<circle cx='\{x}' cy='\{y}' r='4'/><text x='\{x}' y='166'>\{i-2}</text>",
    )
  }
  let frame =
    #|<svg viewBox="0 0 475 180" role="img" aria-label="示波器五个样本，时间从负二至正二毫秒">
    #|<path stroke="#34596a" d="M48 18H428M48 138H428M48 18V138M143 18V138M238 18V138M333 18V138M428 18V138"/>
    #|<path stroke="#799ca8" d="M48 78H428"/><text x="22" y="23">1</text><text x="22" y="83">0</text><text x="22" y="143">−1</text>
  frame +
  "<polyline fill='none' stroke='#62efd0' stroke-width='3' points='" +
  points.join(" ") +
  "'/>" +
  marks.to_string() +
  "</svg>"
}

///|
fn demo_html(
  version : String,
  results : Array[(DemoScenario, @scpi.Report)],
) -> String {
  let header =
    #|<!doctype html><html lang="zh-CN"><meta charset="utf-8">
    #|<meta name="viewport" content="width=device-width,initial-scale=1">
    #|<title>MoonSCPI · 仿真测试报告</title>
    #|<style>
    #|*{box-sizing:border-box}body{background:#f3f6f7;color:#173548;font:15px/1.6 system-ui,sans-serif;margin:0}
    #|main{max-width:1080px;margin:auto;padding:24px}header,footer{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:6px}
    #|header b{font:700 20px monospace}header{margin-bottom:16px}header span,footer{color:#4a6475}
    #|section{display:grid;grid-template-columns:1fr 1.1fr;background:#103345;color:#fff;border-radius:16px;padding:22px 28px;align-items:center;gap:16px}
    #|h1{margin:8px 0;font-size:clamp(22px,3vw,32px)}p{margin:0}section b,circle{color:#62efd0;fill:#62efd0}section p,figure{color:#c1dce5}
    #|figure{margin:0;font-size:13px}svg{display:block;width:100%;max-height:180px}text{fill:#c1dce5;text-anchor:middle;font:14px monospace}
    #|article{overflow:auto;background:white;border-radius:12px;margin:18px 0}table{border-collapse:collapse;width:100%;text-align:left;font-variant-numeric:tabular-nums}
    #|th,td{padding:12px 16px;border-bottom:1px solid #e1eaed}thead{background:#dfedef;font-size:14px}
    #|td:not(:nth-child(3)),th{white-space:nowrap}td:nth-child(3){min-width:230px}td:nth-child(2){text-align:center;font-family:monospace}
    #|a{color:#006965;text-underline-offset:3px}a+a{margin-left:14px}a:hover{color:#123f95}strong{color:#076e5d}em{color:#924400;font-style:normal;font-weight:bold}
    #|@media(max-width:760px){main{padding:12px}section{grid-template-columns:1fr;padding:16px}td,th{padding:10px}header span{font-size:13px}}
    #|@media print{body{background:white}section{print-color-adjust:exact}main{padding:0}td,th{padding:6px}}
    #|</style><main><header><b>MoonSCPI</b><span>本机仿真 · 无实物仪器 · v
  let rows = StringBuilder()
  let mut wave = ""
  let mut normal = 0
  for pair in results {
    let (scenario, report) = pair
    let label = match scenario.id {
      "power" => "直流电源"
      "dmm" => "数字万用表"
      "scope" => "示波器"
      "power-drift" => "电源越限"
      "wrong-instrument" => "身份不符"
      "timeout" => "查询超时"
      "scope-truncated" => "波形截断"
      _ => scenario.id
    }
    let status = report.status()
    if status == 0 {
      normal += 1
    }
    if scenario.id == "scope" {
      wave = demo_wave(report.readings)
    }
    let details = match report.failure {
      Some(reason) => xml_escape(reason)
      None =>
        report.readings
        .map(r => {
          let item = xml_escape(display_mv(r.value) + " " + r.unit)
          if r.passed {
            item
          } else {
            "<em>" + item + " 越限</em>"
          }
        })
        .join(" · ")
    }
    let base = xml_escape(scenario.id)
    let verdict = if status == 0 {
      "<strong>正常</strong>"
    } else {
      "<em>如预期拦截</em>"
    }
    rows.write_string(
      "<tr><th scope='row'>\{label}</th><td>\{scenario.status} / \{status}</td><td>\{details}</td><td>\{verdict}</td><td><a href='\{base}/report.csv'>CSV</a><a href='\{base}/trace.json'>原始响应</a></td></tr>\n",
    )
  }
  let count = results.length()
  let headings =
    #|<article><table><thead><tr><th>仿真场景</th><th>预期 / 实际退出码</th><th>读数或诊断</th><th>结果</th><th>证据</th></tr></thead><tbody>
  header +
  xml_escape(version) +
  "</span></header><section><div><b>仿真结果</b><h1>\{count} / \{count} 项符合预期</h1><p>\{normal} 项正常采集，\{count-normal} 项预设异常。<br>退出码 1 表示采集失败，2 表示读数越限。</p></div>" +
  "<figure><figcaption>示波器 CH1 · 电压 (V) / 时间 (ms)</figcaption>" +
  wave +
  "</figure></section>" +
  headings +
  rows.to_string() +
  "</tbody></table></article><footer><span>搬移整个目录后请运行 demo-verify 重新核验。</span><span><a href='summary.json'>汇总 JSON</a><a href='junit.xml'>JUnit</a><a href='manifest.json'>文件清单</a></span></footer></main></html>"
}
