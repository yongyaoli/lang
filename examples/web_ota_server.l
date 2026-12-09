// ==============================================================================
// 示例程序: L 语言工业级 Web OTA 监控看板与无线物联网控制中心 (IoT Dashboard)
// 适用硬件: ESP32 / ESP32-S3 (真实 WiFi) / PC 宿主环境 (自动离线演练)
// 协议标准: TcpServer 8080 + 现代化 REST API + 单页应用 (SPA) + OTA 固化与动态热重载
//
// 核心模块:
// 1. 系统实时看板 (Overview): CPU/主频/SRAM/PSRAM/Flash/Uptime/Heap 实时波形指标
// 2. 无线 OTA 烧录中心 (OTA Editor): 代码在线编辑、内置工程模板、一键固化与临时热执行
// 3. VFS 虚拟文件管理器 (Explorer): /flash 目录可视化浏览、新建、在线编辑与删除
// 4. Web 实时交互控制台 (REPL): 网页直接输入 L 表达式/代码并即时求值显示返回值
// 5. 硬件与外设自检探测 (Diagnostics): I2C 总线实时扫描与常见传感器指纹自动识别
// ==============================================================================

import "ota";
import "fs";

print("==================================================");
print("   ⚡ L 语言 工业级 Web OTA 监控控制台与仪表盘");
print("==================================================");

// ------------------------------------------------------------------------------
// WiFi 配置: 如果在真实 ESP32 硬件上运行，请在此配置您的路由器账号与密码
// ------------------------------------------------------------------------------
let CONFIG_WIFI_SSID = "YOUR_WIFI_SSID";     // 请替换为您的 2.4GHz WiFi 名称
let CONFIG_WIFI_PASS = "YOUR_WIFI_PASSWORD"; // 请替换为您的 WiFi 密码 (至少 8 位)

if (!wifi_is_connected()) {
    if (CONFIG_WIFI_SSID != "YOUR_WIFI_SSID") {
        print("正在连接 WiFi:", CONFIG_WIFI_SSID, "...");
        try {
            wifi_connect(CONFIG_WIFI_SSID, CONFIG_WIFI_PASS, 15000);
            print("WiFi 连接成功! 本机 IP 地址:", wifi_ip());
        } catch (e) {
            print("WiFi 连接失败:", e);
            print("提示: 请检查 SSID 和密码，或靠近路由器重试。");
        }
    } else {
        if (wifi_ip() != nil) {
            print("检测到当前网络已就绪，本机 IP:", wifi_ip());
        }
    }
} else {
    print("WiFi 已就绪, 本机 IP 地址:", wifi_ip());
}

let port = 8080;
let srv = TcpServer(port);
print("1. Web OTA 监控仪表盘已启动, 正在监听端口:", port);
let current_ip = wifi_ip();
if (current_ip != nil) {
    print("   - 打开电脑或手机浏览器访问: http://" + current_ip + ":" + str(port) + "/");
} else {
    print("   - 打开电脑浏览器访问: http://127.0.0.1:" + str(port) + "/ (PC模拟演练)");
}

// ------------------------------------------------------------------------------
// 辅助工具函数
// ------------------------------------------------------------------------------

let HEX_CHARS = "0123456789ABCDEF";

fn to_hex2(val) {
    let v = val;
    if v < 0 { v = 0; }
    let h1 = (v / 16) % 16;
    let h0 = v % 16;
    return "0x" + HEX_CHARS[h1] + HEX_CHARS[h0];
}

fn format_bytes(bytes_count) {
    let b = floor(bytes_count);
    if b < 1024 { return str(b) + " B"; }
    if b < 1024 * 1024 {
        let kb = floor(b / 1024);
        return str(kb) + " KB";
    }
    let mb = floor(b / (1024 * 1024));
    let rem = floor((b % (1024 * 1024)) * 10 / (1024 * 1024));
    return str(mb) + "." + str(rem) + " MB";
}

fn format_uptime(ms) {
    let total_sec = ms / 1000;
    let sec = total_sec % 60;
    let total_min = total_sec / 60;
    let min = total_min % 60;
    let hours = total_min / 60;
    let sec_str = str(sec);
    if len(sec_str) == 1 { sec_str = "0" + sec_str; }
    let min_str = str(min);
    if len(min_str) == 1 { min_str = "0" + min_str; }
    return str(hours) + "时 " + min_str + "分 " + sec_str + "秒";
}

fn json_escape(s) {
    if s == nil { return ""; }
    let res = replace(str(s), "\\", "\\\\");
    res = replace(res, "\"", "\\\"");
    res = replace(res, "\r", "\\r");
    res = replace(res, "\n", "\\n");
    return res;
}

// ------------------------------------------------------------------------------
// 前端工业级单页仪表盘 HTML / CSS / JS 模板 (完全自包含，无任何外链依赖)
// ------------------------------------------------------------------------------
let DASHBOARD_HTML = "<!DOCTYPE html><html lang='zh-CN'><head><meta charset='utf-8'>" +
"<meta name='viewport' content='width=device-width, initial-scale=1.0'>" +
"<title>L 语言 ESP32-S3 物联网智能看板</title>" +
"<style>" +
":root { --bg: #090d16; --card: #131b2e; --card-border: #1e293b; --accent: #00e5ff; --accent-glow: rgba(0,229,255,0.15); --text: #f8fafc; --text-dim: #94a3b8; --success: #10b981; --danger: #ef4444; --warning: #f59e0b; }" +
"* { box-sizing: border-box; margin: 0; padding: 0; }" +
"body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, 'PingFang SC', sans-serif; background: var(--bg); color: var(--text); padding: 16px 20px 40px; min-height: 100vh; }" +
"header { display: flex; align-items: center; justify-content: space-between; border-bottom: 1px solid var(--card-border); padding-bottom: 14px; margin-bottom: 18px; flex-wrap: wrap; gap: 10px; }" +
".brand { display: flex; align-items: center; gap: 10px; }" +
".brand-icon { width: 34px; height: 34px; border-radius: 8px; background: linear-gradient(135deg, #0284c7, #00e5ff); display: flex; align-items: center; justify-content: center; font-weight: bold; color: #fff; font-size: 20px; box-shadow: 0 0 12px var(--accent-glow); }" +
".brand h1 { font-size: 19px; font-weight: 700; color: var(--text); letter-spacing: 0.5px; }" +
".brand p { font-size: 12px; color: var(--text-dim); }" +
".badge-online { display: inline-flex; align-items: center; gap: 6px; padding: 4px 12px; border-radius: 20px; background: rgba(16,185,129,0.12); border: 1px solid rgba(16,185,129,0.3); color: var(--success); font-size: 12px; font-weight: 600; font-family: monospace; }" +
".dot { width: 8px; height: 8px; border-radius: 50%; background: var(--success); box-shadow: 0 0 8px var(--success); animation: pulse 2s infinite; }" +
"@keyframes pulse { 0% { opacity: 0.4; } 50% { opacity: 1; } 100% { opacity: 0.4; } }" +
".tabs { display: flex; gap: 8px; margin-bottom: 18px; border-bottom: 1px solid var(--card-border); padding-bottom: 10px; overflow-x: auto; }" +
".tab-btn { background: transparent; border: 1px solid transparent; color: var(--text-dim); padding: 8px 16px; border-radius: 6px; font-size: 13px; font-weight: 600; cursor: pointer; transition: all 0.2s; white-space: nowrap; }" +
".tab-btn:hover { color: var(--text); background: rgba(255,255,255,0.04); }" +
".tab-btn.active { color: var(--accent); background: var(--accent-glow); border-color: rgba(0,229,255,0.3); }" +
".tab-content { display: none; }" +
".tab-content.active { display: block; animation: fadeIn 0.2s ease-in-out; }" +
"@keyframes fadeIn { from { opacity: 0; transform: translateY(3px); } to { opacity: 1; transform: translateY(0); } }" +
".card-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 14px; margin-bottom: 16px; }" +
".card { background: var(--card); border: 1px solid var(--card-border); border-radius: 10px; padding: 16px 18px; position: relative; overflow: hidden; }" +
".card-title { font-size: 12px; font-weight: 600; color: var(--text-dim); text-transform: uppercase; letter-spacing: 0.8px; margin-bottom: 6px; display: flex; justify-content: space-between; }" +
".card-metric { font-size: 22px; font-weight: 700; color: #fff; font-family: 'Consolas', monospace; }" +
".card-desc { font-size: 12px; color: var(--text-dim); margin-top: 6px; }" +
".progress-bar { width: 100%; height: 6px; background: rgba(255,255,255,0.08); border-radius: 3px; overflow: hidden; margin-top: 8px; }" +
".progress-fill { height: 100%; background: linear-gradient(90deg, #0284c7, var(--accent)); border-radius: 3px; transition: width 0.4s; }" +
"textarea { width: 100%; height: 320px; background: #070a12; color: #38bdf8; font-family: 'Consolas', monospace; font-size: 13px; line-height: 1.5; border: 1px solid var(--card-border); border-radius: 8px; padding: 14px; outline: none; resize: vertical; margin-bottom: 12px; }" +
"textarea:focus { border-color: var(--accent); box-shadow: 0 0 10px var(--accent-glow); }" +
".btn-row { display: flex; gap: 10px; align-items: center; flex-wrap: wrap; margin-bottom: 12px; }" +
"button.primary { background: linear-gradient(135deg, #0284c7, #00b4d8); color: white; border: none; padding: 9px 20px; font-size: 13px; font-weight: 600; border-radius: 6px; cursor: pointer; transition: all 0.2s; box-shadow: 0 2px 6px rgba(2,132,199,0.3); }" +
"button.primary:hover { filter: brightness(1.15); transform: translateY(-1px); }" +
"button.secondary { background: #1e293b; color: #cbd5e1; border: 1px solid #334155; padding: 9px 18px; font-size: 13px; font-weight: 600; border-radius: 6px; cursor: pointer; transition: all 0.2s; }" +
"button.secondary:hover { background: #334155; color: #fff; }" +
"button.danger { background: rgba(239,68,68,0.15); color: #f87171; border: 1px solid rgba(239,68,68,0.3); padding: 9px 18px; font-size: 13px; font-weight: 600; border-radius: 6px; cursor: pointer; }" +
"button.danger:hover { background: #dc2626; color: #fff; }" +
".template-select { background: #0f172a; border: 1px solid #334155; color: #e2e8f0; padding: 8px 12px; border-radius: 6px; font-size: 13px; outline: none; cursor: pointer; }" +
".console-box { background: #070a12; border: 1px solid var(--card-border); border-radius: 8px; padding: 14px; height: 260px; overflow-y: auto; font-family: 'Consolas', monospace; font-size: 13px; color: #94a3b8; margin-bottom: 10px; }" +
".console-line { margin-bottom: 4px; word-break: break-all; }" +
".console-input-row { display: flex; gap: 8px; }" +
".console-input { flex: 1; background: #070a12; border: 1px solid var(--card-border); border-radius: 6px; padding: 9px 14px; color: #38bdf8; font-family: 'Consolas', monospace; font-size: 13px; outline: none; }" +
".console-input:focus { border-color: var(--accent); }" +
".file-table { width: 100%; border-collapse: collapse; font-size: 13px; margin-top: 10px; }" +
".file-table th { text-align: left; padding: 8px 12px; color: var(--text-dim); border-bottom: 1px solid var(--card-border); }" +
".file-table td { padding: 9px 12px; border-bottom: 1px solid rgba(255,255,255,0.04); }" +
".file-table tr:hover td { background: rgba(255,255,255,0.02); }" +
".log-success { color: #4ade80; }" +
".log-err { color: #f87171; }" +
".log-info { color: #38bdf8; }" +
".dev-tag { display: inline-block; background: rgba(0,229,255,0.1); border: 1px solid rgba(0,229,255,0.25); color: var(--accent); border-radius: 4px; padding: 2px 8px; font-size: 11px; font-family: monospace; margin-right: 6px; }" +
"</style></head><body>" +
"<header>" +
"  <div class='brand'>" +
"    <div class='brand-icon'>⚡</div>" +
"    <div>" +
"      <h1>L 语言 ESP32 物联网智能控制台</h1>" +
"      <p id='subInfo'>正在同步系统拓扑与硬件状态...</p>" +
"    </div>" +
"  </div>" +
"  <div style='display:flex;align-items:center;gap:10px;'>" +
"    <span class='badge-online'><span class='dot'></span><span id='ipBadge'>-</span></span>" +
"    <button class='danger' style='padding:6px 14px;font-size:12px;' onclick='doRestart()'>🔄 重启设备</button>" +
"  </div>" +
"</header>" +
"<div class='tabs'>" +
"  <button class='tab-btn active' onclick='showTab(\"tab-overview\")'>📊 系统监控看板</button>" +
"  <button class='tab-btn' onclick='showTab(\"tab-ota\")'>🚀 无线 OTA 烧录中心</button>" +
"  <button class='tab-btn' onclick='showTab(\"tab-vfs\")'>📁 VFS 文件管理</button>" +
"  <button class='tab-btn' onclick='showTab(\"tab-console\")'>💻 Web 在线控制台 (REPL)</button>" +
"  <button class='tab-btn' onclick='showTab(\"tab-diag\")'>🔍 硬件自检与外设探测</button>" +
"</div>" +
"<div id='tab-overview' class='tab-content active'>" +
"  <div class='card-grid'>" +
"    <div class='card'>" +
"      <div class='card-title'><span>芯片架构与主频</span><span>CHIP</span></div>" +
"      <div class='card-metric' id='mChip'>-</div>" +
"      <div class='card-desc' id='mCpu'>- 核心 @ - MHz</div>" +
"    </div>" +
"    <div class='card'>" +
"      <div class='card-title'><span>可用堆内存 (SRAM)</span><span id='mHeapPct'>-</span></div>" +
"      <div class='card-metric' id='mHeap'>- KB</div>" +
"      <div class='progress-bar'><div id='mHeapBar' class='progress-fill' style='width: 0%'></div></div>" +
"      <div class='card-desc' id='mSramDesc'>总内存: -</div>" +
"    </div>" +
"    <div class='card'>" +
"      <div class='card-title'><span>无线网络 (WiFi)</span><span id='mRssi'>-</span></div>" +
"      <div class='card-metric' id='mWifiSsid' style='font-size:18px;'>-</div>" +
"      <div class='card-desc' id='mMac'>MAC: -</div>" +
"    </div>" +
"    <div class='card'>" +
"      <div class='card-title'><span>存储与 OTA 分区</span><span>FLASH</span></div>" +
"      <div class='card-metric' id='mVfs'>-</div>" +
"      <div class='card-desc' id='mOtaDesc'>脚本分区: -</div>" +
"    </div>" +
"  </div>" +
"  <div class='card'>" +
"    <div class='card-title'><span>实时运行时间与硬件状态</span><span id='mUptime'>-</span></div>" +
"    <p style='font-size:13px;color:var(--text-dim);line-height:1.6;margin-top:6px;'>" +
"      本设备正运行 L 语言固件，支持 TCP、MQTT 3.1.1、统一虚拟文件系统 (VFS)、多外设驱动与无线空中升级。<br>" +
"      您可在上方切换 Tab 页面，无需拔插数据线即可随时进行在线无线热代码注入、查看调试日志与管理内部存储。" +
"    </p>" +
"  </div>" +
"</div>" +
"<div id='tab-ota' class='tab-content'>" +
"  <div class='card'>" +
"    <div class='card-title'><span>编写或粘贴 L 脚本代码</span>" +
"      <select class='template-select' onchange='loadTemplate(this.value)'>" +
"        <option value=''>📂 快捷示例模版...</option>" +
"        <option value='tpl_led'>LED 呼吸闪烁任务</option>" +
"        <option value='tpl_sensor'>多传感器温湿度采集</option>" +
"        <option value='tpl_mqtt'>MQTT 物联网云端连接</option>" +
"        <option value='tpl_diag'>全板硬件体检自检</option>" +
"      </select>" +
"    </div>" +
"    <textarea id='otaCode'>// 在此输入需要无线推送到 ESP32 的 L 脚本\nprint(\"★ [Web-OTA] 收到无线推流更新, 正在执行业务任务!\");\nlet count = 100;\nprint(\"当前任务计数:\", count);\n</textarea>" +
"    <div class='btn-row'>" +
"      <button class='primary' onclick='doOta(true)'>🚀 一键 OTA 固化烧录到 Flash (开机自启)</button>" +
"      <button class='secondary' onclick='doOta(false)'>⚡ 仅临时内存热重载执行 (不破坏Flash)</button>" +
"      <span id='otaStatus' style='font-size:13px;margin-left:8px;'></span>" +
"    </div>" +
"  </div>" +
"</div>" +
"<div id='tab-vfs' class='tab-content'>" +
"  <div class='card'>" +
"    <div class='card-title'><span>/flash 统一虚拟文件系统</span>" +
"      <button class='secondary' style='padding:4px 12px;font-size:12px;' onclick='loadVfs()'>🔄 刷新列表</button>" +
"    </div>" +
"    <div id='vfsContainer' style='margin-top:8px;'><table class='file-table' id='vfsTable'><thead><tr><th>名称</th><th>类型</th><th>大小</th><th>操作</th></tr></thead><tbody id='vfsBody'></tbody></table></div>" +
"    <div id='fileEditor' style='display:none;margin-top:16px;border-top:1px solid var(--card-border);padding-top:14px;'>" +
"      <div style='display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;'>" +
"        <span style='font-weight:600;font-size:13px;' id='editingPath'>-</span>" +
"        <div><button class='primary' style='padding:6px 14px;font-size:12px;' onclick='saveFile()'>💾 保存修改</button> <button class='secondary' style='padding:6px 14px;font-size:12px;' onclick='closeFileEditor()'>关闭</button></div>" +
"      </div>" +
"      <textarea id='fileContent' style='height:220px;'></textarea>" +
"    </div>" +
"  </div>" +
"</div>" +
"<div id='tab-console' class='tab-content'>" +
"  <div class='card'>" +
"    <div class='card-title'><span>交互控制台 (Live REPL)</span><button class='secondary' style='padding:4px 12px;font-size:12px;' onclick='clearConsole()'>清空屏幕</button></div>" +
"    <div class='console-box' id='consoleLogs'><div class='console-line log-info'>[System] Web REPL 控制台已连接，直接输入语句后按回车执行。示例: ESP32.ticks_ms() 或 wifi_ip()</div></div>" +
"    <div class='console-input-row'>" +
"      <input type='text' id='consoleInput' class='console-input' placeholder='输入 L 代码表达式，按回车执行 (例如: ESP32.info() 或 FS.list(\"/flash\"))' onkeydown='if(event.key===\"Enter\")doExec()'>" +
"      <button class='primary' onclick='doExec()'>执行</button>" +
"    </div>" +
"  </div>" +
"</div>" +
"<div id='tab-diag' class='tab-content'>" +
"  <div class='card'>" +
"    <div class='card-title'><span>外设总线与板载硬件探测</span><button class='primary' style='padding:6px 16px;font-size:12px;' onclick='runDiag()'>🔍 立即开始扫描探测</button></div>" +
"    <div id='diagResult' style='margin-top:10px;font-size:13px;color:var(--text-dim);line-height:1.7;'>点击上方按钮，系统将自动扫描 I2C 总线并与常见传感器指纹库比对...</div>" +
"  </div>" +
"</div>" +
"<script>" +
"function showTab(tabId) {" +
"  document.querySelectorAll('.tab-content').forEach(el => el.classList.remove('active'));" +
"  document.querySelectorAll('.tab-btn').forEach(el => el.classList.remove('active'));" +
"  document.getElementById(tabId).classList.add('active');" +
"  event.target.classList.add('active');" +
"  if(tabId==='tab-vfs') loadVfs();" +
"}" +
"function formatK(b) { return b < 1024 ? b + ' B' : b < 1048576 ? (b/1024).toFixed(1) + ' KB' : (b/1048576).toFixed(1) + ' MB'; }" +
"function updateStatus() {" +
"  fetch('/api/status').then(r => r.json()).then(d => {" +
"    document.getElementById('mChip').innerText = d.chip;" +
"    document.getElementById('mCpu').innerText = d.cores + ' 核心 @ ' + d.freq + ' MHz (' + d.arch + ')';" +
"    document.getElementById('mHeap').innerText = (d.free_heap / 1024).toFixed(1) + ' KB';" +
"    const maxHeap = (d.sram_kb || 512) * 1024;" +
"    const pct = Math.min(100, Math.round((d.free_heap / maxHeap) * 100));" +
"    document.getElementById('mHeapPct').innerText = pct + '% 充裕';" +
"    document.getElementById('mHeapBar').style.width = pct + '%';" +
"    document.getElementById('mSramDesc').innerText = 'SRAM: ' + d.sram_kb + ' KB | PSRAM: ' + (d.psram_kb ? (d.psram_kb/1024).toFixed(0) + ' MB' : '无');" +
"    document.getElementById('mWifiSsid').innerText = d.ssid || (d.wifi_connected ? '已联网' : '未连接 WiFi');" +
"    document.getElementById('mMac').innerText = 'MAC: ' + d.mac + ' | IP: ' + (d.ip || '未获取');" +
"    document.getElementById('ipBadge').innerText = d.ip || d.mac;" +
"    document.getElementById('mVfs').innerText = formatK(d.vfs_free) + ' 可用';" +
"    document.getElementById('mOtaDesc').innerText = 'VFS总计 ' + formatK(d.vfs_total) + ' | 固化代码: ' + d.script_len + ' B';" +
"    document.getElementById('mUptime').innerText = '系统已持续运行 ' + d.uptime_str;" +
"    document.getElementById('subInfo').innerText = d.chip + ' · IP: ' + (d.ip || '127.0.0.1') + ' · ' + d.uptime_str;" +
"  }).catch(() => {});" +
"}" +
"updateStatus(); setInterval(updateStatus, 3000);" +
"function doOta(autoFlash) {" +
"  const code = document.getElementById('otaCode').value;" +
"  const st = document.getElementById('otaStatus');" +
"  st.className = 'log-info'; st.innerText = '正在向板端发送无线更新数据...';" +
"  fetch('/api/ota', { method: 'POST', body: code })" +
"    .then(r => r.json())" +
"    .then(d => {" +
"      if(d.ok) {" +
"        st.className = 'log-success'; st.innerText = '√ 成功热重载! 写入 ' + d.bytes + ' 字节 (CRC32: ' + d.crc32 + ')';" +
"        updateStatus();" +
"      } else {" +
"        st.className = 'log-err'; st.innerText = '× 执行报错 (服务仍在线): ' + d.error;" +
"      }" +
"    }).catch(e => { st.className = 'log-err'; st.innerText = '× 通信错误: ' + e; });" +
"}" +
"function doExec() {" +
"  const inp = document.getElementById('consoleInput');" +
"  const val = inp.value.trim();" +
"  if(!val) return;" +
"  const box = document.getElementById('consoleLogs');" +
"  const time = new Date().toTimeString().split(' ')[0];" +
"  box.innerHTML += '<div class=\"console-line\"><span style=\"color:#64748b;\">[' + time + ']</span> <span style=\"color:#38bdf8;\">&gt;</span> ' + escapeHtml(val) + '</div>';" +
"  inp.value = '';" +
"  fetch('/api/exec', { method: 'POST', body: val })" +
"    .then(r => r.json())" +
"    .then(d => {" +
"      if(d.ok) {" +
"        box.innerHTML += '<div class=\"console-line log-success\">[Result] ' + escapeHtml(d.result) + '</div>';" +
"      } else {" +
"        box.innerHTML += '<div class=\"console-line log-err\">[Error] ' + escapeHtml(d.error) + '</div>';" +
"      }" +
"      box.scrollTop = box.scrollHeight;" +
"      updateStatus();" +
"    }).catch(e => {" +
"      box.innerHTML += '<div class=\"console-line log-err\">[Network Error] ' + e + '</div>';" +
"      box.scrollTop = box.scrollHeight;" +
"    });" +
"}" +
"function clearConsole() { document.getElementById('consoleLogs').innerHTML = ''; }" +
"function escapeHtml(t) { return (t+'').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;'); }" +
"function loadVfs() {" +
"  fetch('/api/files').then(r => r.json()).then(list => {" +
"    let html = '';" +
"    if(!list || list.length === 0) {" +
"      html = '<tr><td colspan=\"4\" style=\"color:#64748b;text-align:center;\">/flash 分区暂无文件</td></tr>';" +
"    } else {" +
"      list.forEach(item => {" +
"        html += '<tr><td><span class=\"dev-tag\">' + (item.isdir ? 'DIR' : 'FILE') + '</span>' + escapeHtml(item.name) + '</td>' +" +
"          '<td>' + (item.isdir ? '目录' : '文本/脚本') + '</td>' +" +
"          '<td>' + (item.isdir ? '-' : formatK(item.size)) + '</td>' +" +
"          '<td>' + (item.isdir ? '' : '<button class=\"secondary\" style=\"padding:3px 8px;font-size:11px;\" onclick=\"readFile(\\'' + item.name + '\\')\">编辑</button> <button class=\"danger\" style=\"padding:3px 8px;font-size:11px;\" onclick=\"delFile(\\'' + item.name + '\\')\">删除</button>') + '</td></tr>';" +
"      });" +
"    }" +
"    document.getElementById('vfsBody').innerHTML = html;" +
"  });" +
"}" +
"let currentEditFile = '';" +
"function readFile(fname) {" +
"  currentEditFile = fname;" +
"  fetch('/api/file/read?name=' + encodeURIComponent(fname)).then(r => r.json()).then(d => {" +
"    if(d.ok) {" +
"      document.getElementById('editingPath').innerText = '正在编辑: /flash/' + fname;" +
"      document.getElementById('fileContent').value = d.content;" +
"      document.getElementById('fileEditor').style.display = 'block';" +
"    } else { alert('读取失败: ' + d.error); }" +
"  });" +
"}" +
"function saveFile() {" +
"  if(!currentEditFile) return;" +
"  const c = document.getElementById('fileContent').value;" +
"  fetch('/api/file/save?name=' + encodeURIComponent(currentEditFile), { method: 'POST', body: c }).then(r => r.json()).then(d => {" +
"    if(d.ok) { alert('保存成功!'); loadVfs(); } else { alert('保存失败: ' + d.error); }" +
"  });" +
"}" +
"function delFile(fname) {" +
"  if(!confirm('确定要删除 /flash/' + fname + ' 吗?')) return;" +
"  fetch('/api/file/delete?name=' + encodeURIComponent(fname), { method: 'POST' }).then(r => r.json()).then(d => {" +
"    if(d.ok) { loadVfs(); } else { alert('删除失败: ' + d.error); }" +
"  });" +
"}" +
"function closeFileEditor() { document.getElementById('fileEditor').style.display = 'none'; }" +
"function runDiag() {" +
"  const dBox = document.getElementById('diagResult');" +
"  dBox.innerHTML = '<span class=\"log-info\">正在扫描 I2C 硬件总线与板载外设，请稍候...</span>';" +
"  fetch('/api/diag').then(r => r.json()).then(d => {" +
"    let h = '<div style=\"line-height:1.8;\">';" +
"    h += '• 芯片型号: <b>' + d.chip + '</b> (' + d.arch + ', ' + d.cores + ' 核心 @ ' + d.freq + ' MHz)<br>';" +
"    h += '• 默认总线: I2C (SDA=IO' + d.default_i2c_sda + ', SCL=IO' + d.default_i2c_scl + ')<br>';" +
"    if(d.devices && d.devices.length > 0) {" +
"      h += '• <b>发现 ' + d.devices.length + ' 个已连接硬件外设:</b><br>';" +
"      d.devices.forEach(dev => {" +
"        h += '&nbsp;&nbsp;<span class=\"dev-tag\">' + dev.addr + '</span> <b>' + dev.name + '</b><br>';" +
"      });" +
"    } else {" +
"      h += '• <b>I2C 外设检测:</b> 当前未探测到挂载设备 (建议确认供电与 4.7k 上拉电阻)。<br>';" +
"    }" +
"    h += '</div>';" +
"    dBox.innerHTML = h;" +
"  }).catch(e => { dBox.innerHTML = '<span class=\"log-err\">诊断中断: ' + e + '</span>'; });" +
"}" +
"function doRestart() {" +
"  if(!confirm('确定要软重启板端吗?')) return;" +
"  fetch('/api/restart', { method: 'POST' });" +
"  alert('已发送重启指令，约 3 秒后重新刷新。');" +
"}" +
"const templates = {" +
"  tpl_led: 'import \"hw\";\\n// ESP32-S3 板载 LED (常见 GPIO 2 或 GPIO 48)\\nlet led = Pin(2, \"out\");\\nfor let i = 0; i < 5; i = i + 1 {\\n    led.toggle();\\n    print(\"LED 状态翻转:\", led.value());\\n    sleep(0.3);\\n}\\nprint(\"闪烁完成!\");'," +
"  tpl_sensor: 'import \"fs\";\\n// 模拟连续采集温湿度传感器数据并存入 VFS 文件\\nlet path = \"/flash/sensor_data.csv\";\\nFS.write(path, \"timestamp,temp,humi\\n\");\\nfor let i = 0; i < 5; i = i + 1 {\\n    let t = 24.5 + i * 0.2;\\n    let h = 50.0 + i * 0.5;\\n    FS.append(path, str(ESP32.ticks_ms()) + \",\" + str(t) + \",\" + str(h) + \"\\n\");\\n}\\nprint(\"数据写入完毕, 文件大小:\", FS.size(path), \"字节\");'," +
"  tpl_mqtt: 'import \"mqtt\";\\nlet client = mqtt.Client(\"esp32_s3_device\");\\nprint(\"MQTT 客户端版本:\", mqtt.version);\\n// client.connect(\"broker.emqx.io\", 1883);\\nprint(\"配置就绪，可随时连接 IoT 平台!\");'," +
"  tpl_diag: 'print(\"芯片型号:\", ESP32.chip());\\nprint(\"可用内存:\", ESP32.free_heap(), \"字节\");\\nprint(\"开机时间:\", ESP32.ticks_ms(), \"ms\");\\nprint(\"VFS 文件列表:\", FS.list(\"/flash\"));'" +
"};" +
"function loadTemplate(k) {" +
"  if(templates[k]) { document.getElementById('otaCode').value = templates[k]; }" +
"}" +
"</script></body></html>";

// ------------------------------------------------------------------------------
// HTTP 请求处理与 REST API 路由分发
// ------------------------------------------------------------------------------

let I2C_KNOWN_DEVICES = {
    "0x23": "BH1750 环境光照强敏度传感器",
    "0x27": "PCF8574 (LCD1602 / I2C 16键扩展芯片)",
    "0x38": "AHT10 / AHT20 / AHT21 温湿度传感器",
    "0x39": "APDS-9960 手势与接近光传感器",
    "0x3C": "SSD1306 / SH1106 0.96寸 OLED 显示屏 (128x64)",
    "0x3D": "SSD1306 OLED 显示屏 (副地址)",
    "0x3F": "PCF8574A (LCD1602 背板)",
    "0x40": "INA219 直流电压/电流/功率高精度采样计",
    "0x44": "SHT30 / SHT31 高精度工业级温湿度传感器",
    "0x45": "SHT30 / SHT31 (副地址) 温湿度传感器",
    "0x48": "ADS1115 / PCF8591 16位高精度模数转换器 (ADC)",
    "0x50": "AT24C02 / AT24C04 / AT24C32 EEPROM 存储器",
    "0x57": "AT24C32 (RTC 模块集成 EEPROM)",
    "0x68": "MPU6050 六轴陀螺仪加速度计 或 DS3231/DS1307 实时时钟 RTC",
    "0x76": "BMP280 / BME280 / MS5611 气压高度温湿度计 (默认地址)",
    "0x77": "BMP280 / BME280 (副地址 0x77)"
};

fn send_json(client, json_str) {
    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nConnection: close\r\nContent-Length: " +
               str(len(json_str)) + "\r\n\r\n" + json_str;
    client.send(resp);
}

fn send_html(client, html_str) {
    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nContent-Length: " +
               str(len(html_str)) + "\r\n\r\n" + html_str;
    client.send(resp);
}

fn handle_http_request_inner(client) {
    let req_text = client.recv(1460, 1000);
    if req_text == nil or len(req_text) == 0 {
        client.close();
        return nil;
    }

    // 提取正文 Body
    let body_start = find(req_text, "\r\n\r\n");
    let body = "";
    if body_start >= 0 {
        body = substr(req_text, body_start + 4);
    }

    // 1. 首页 Dashboard
    if contains(req_text, "GET / HTTP") or contains(req_text, "GET /index.html") {
        send_html(client, DASHBOARD_HTML);
    }
    // 2. 状态查询 API
    else if contains(req_text, "GET /api/status") or contains(req_text, "GET /status") {
        let inf = ESP32.info();
        let ost = OTA.status();
        let fsi = FS.info();
        let heap = ESP32.free_heap();
        let ms = ESP32.ticks_ms();

        let json = "{" +
            "\"chip\":\"" + json_escape(inf.chip) + "\"," +
            "\"arch\":\"" + json_escape(inf.arch) + "\"," +
            "\"cores\":" + str(inf.cores) + "," +
            "\"freq\":" + str(inf.freq_mhz) + "," +
            "\"sram_kb\":" + str(inf.sram_kb) + "," +
            "\"psram_kb\":" + str(inf.psram_kb) + "," +
            "\"free_heap\":" + str(heap) + "," +
            "\"mac\":\"" + json_escape(ESP32.mac()) + "\"," +
            "\"ip\":\"" + json_escape(wifi_ip()) + "\"," +
            "\"ssid\":\"" + json_escape(wifi_ssid()) + "\"," +
            "\"wifi_connected\":" + (wifi_is_connected() ? "true" : "false") + "," +
            "\"uptime_ms\":" + str(ms) + "," +
            "\"uptime_str\":\"" + json_escape(format_uptime(ms)) + "\"," +
            "\"vfs_total\":" + str(floor(fsi.total_bytes)) + "," +
            "\"vfs_free\":" + str(floor(fsi.free_bytes)) + "," +
            "\"script_len\":" + str(ost.script_length) + "," +
            "\"script_crc\":\"" + str(ost.script_crc32) + "\"" +
        "}";
        send_json(client, json);
    }
    // 3. Web 控制台在线执行 (REPL)
    else if contains(req_text, "POST /api/exec") {
        let code = body;
        let success = true;
        let result_str = "";
        let err_msg = "";

        try {
            let res = eval(code);
            result_str = str(res);
        } catch (e) {
            success = false;
            err_msg = str(e);
        }

        let resp_json = "";
        if success {
            resp_json = "{\"ok\":true,\"result\":\"" + json_escape(result_str) + "\"}";
        } else {
            resp_json = "{\"ok\":false,\"error\":\"" + json_escape(err_msg) + "\"}";
        }
        send_json(client, resp_json);
    }
    // 4. 无线 OTA 烧录
    else if contains(req_text, "POST /api/ota") or contains(req_text, "POST /ota") {
        let success = true;
        let err_msg = "";
        let bytes_written = 0;
        let crc_str = "0x00000000";

        try {
            let res = OTA.update_from_string(body, 0, true);
            bytes_written = res.bytes;
            crc_str = res.crc32;
        } catch (e) {
            success = false;
            err_msg = str(e);
        }

        let resp_json = "";
        if success {
            resp_json = "{\"ok\":true,\"bytes\":" + str(bytes_written) + ",\"crc32\":\"" + crc_str + "\"}";
        } else {
            resp_json = "{\"ok\":false,\"error\":\"" + json_escape(err_msg) + "\"}";
        }
        send_json(client, resp_json);
    }
    // 5. VFS 文件列表
    else if contains(req_text, "GET /api/files") {
        let f_list = FS.list("/flash");
        let items = [];
        for let i = 0; i < len(f_list); i = i + 1 {
            let fname = f_list[i];
            let p = "/flash/" + fname;
            let is_d = FS.isdir(p);
            let sz = is_d ? 0 : FS.size(p);
            let item_json = "{\"name\":\"" + json_escape(fname) + "\",\"size\":" + str(sz) + ",\"isdir\":" + (is_d ? "true" : "false") + "}";
            items.push(item_json);
        }
        let json = "[" + join(items, ",") + "]";
        send_json(client, json);
    }
    // 6. VFS 读文件内容
    else if contains(req_text, "GET /api/file/read") {
        let pos = find(req_text, "name=");
        let fname = "";
        if pos >= 0 {
            let end_pos = find(substr(req_text, pos + 5), " ");
            if end_pos < 0 { end_pos = len(req_text); }
            fname = substr(req_text, pos + 5, end_pos);
        }
        let p = "/flash/" + fname;
        if FS.exists(p) and not FS.isdir(p) {
            let c = FS.read(p);
            send_json(client, "{\"ok\":true,\"content\":\"" + json_escape(c) + "\"}");
        } else {
            send_json(client, "{\"ok\":false,\"error\":\"文件不存在或为目录\"}");
        }
    }
    // 7. VFS 写文件内容
    else if contains(req_text, "POST /api/file/save") {
        let pos = find(req_text, "name=");
        let fname = "";
        if pos >= 0 {
            let end_pos = find(substr(req_text, pos + 5), " ");
            if end_pos < 0 { end_pos = len(req_text); }
            fname = substr(req_text, pos + 5, end_pos);
        }
        let p = "/flash/" + fname;
        try {
            FS.write(p, body);
            send_json(client, "{\"ok\":true}");
        } catch (e) {
            send_json(client, "{\"ok\":false,\"error\":\"" + json_escape(str(e)) + "\"}");
        }
    }
    // 8. VFS 删除文件
    else if contains(req_text, "POST /api/file/delete") {
        let pos = find(req_text, "name=");
        let fname = "";
        if pos >= 0 {
            let end_pos = find(substr(req_text, pos + 5), " ");
            if end_pos < 0 { end_pos = len(req_text); }
            fname = substr(req_text, pos + 5, end_pos);
        }
        let p = "/flash/" + fname;
        try {
            if FS.exists(p) {
                FS.remove(p);
                send_json(client, "{\"ok\":true}");
            } else {
                send_json(client, "{\"ok\":false,\"error\":\"文件不存在\"}");
            }
        } catch (e) {
            send_json(client, "{\"ok\":false,\"error\":\"" + json_escape(str(e)) + "\"}");
        }
    }
    // 9. 硬件与外设自检探测
    else if contains(req_text, "GET /api/diag") {
        let inf = ESP32.info();
        let pdb = ESP32.pins();
        let def_sda = pdb.default_i2c.sda;
        let def_scl = pdb.default_i2c.scl;

        let found_devs = [];
        try {
            let bus = I2C(0, def_sda, def_scl);
            let addrs = bus.scan();
            for let di = 0; di < len(addrs); di = di + 1 {
                let h = to_hex2(addrs[di]);
                let name = I2C_KNOWN_DEVICES[h];
                if name == nil { name = "未知 I2C 设备"; }
                found_devs.push("{\"addr\":\"" + h + "\",\"name\":\"" + json_escape(name) + "\"}");
            }
        } catch (e) {}

        let json = "{" +
            "\"chip\":\"" + json_escape(inf.chip) + "\"," +
            "\"arch\":\"" + json_escape(inf.arch) + "\"," +
            "\"cores\":" + str(inf.cores) + "," +
            "\"freq\":" + str(inf.freq_mhz) + "," +
            "\"default_i2c_sda\":" + str(def_sda) + "," +
            "\"default_i2c_scl\":" + str(def_scl) + "," +
            "\"devices\":[" + join(found_devs, ",") + "]" +
        "}";
        send_json(client, json);
    }
    // 10. 软重启设备
    else if contains(req_text, "POST /api/restart") or contains(req_text, "POST /restart") {
        send_json(client, "{\"ok\":true}");
        client.close();
        print("   [Web OTA] 收到重启指令，即将重启 ESP32...");
        sleep(0.5);
        ESP32.restart();
        return nil;
    }
    // 404
    else {
        let not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found";
        client.send(not_found);
    }
    client.close();
}

fn handle_http_request(client) {
    try {
        handle_http_request_inner(client);
    } catch (e) {
        print("   [Web OTA 异常防护] 请求处理异常拦截 (服务保持在线):", e);
        try { client.close(); } catch (e2) {}
    }
}

// ------------------------------------------------------------------------------
// 主服务监听循环
// ------------------------------------------------------------------------------
print("\n2. Web OTA 监控服务器已准备就绪，正在后台监听:");
print("   - 浏览器打开: http://" + (current_ip != nil ? current_ip : "127.0.0.1") + ":" + str(port) + "/");
print("   - (按 Ctrl+C 可停止当前服务)\n");

let loop_count = 0;
while true {
    let client = srv.accept(150);
    if client != nil {
        handle_http_request(client);
    }
    loop_count = loop_count + 1;
    if loop_count % 30 == 0 {
        // 心跳
        print("... [Web OTA 看板] 正在监听 8080 端口, 客户端待命中 (已轮询 " + str(loop_count) + " 次)");
    }
    sleep(0.01);
}
